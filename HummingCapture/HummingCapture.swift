import AppKit
import AVFoundation

private struct CapturedNote: Codable {
    let start: Double
    let end: Double
    let pitch: Int
    let confidence: Double
}

private struct CaptureResult: Codable {
    let duration: Double
    let notes: [CapturedNote]
}

final class HummingCaptureDelegate: NSObject, NSApplicationDelegate {
    private let rawURL: URL
    private let resultURL: URL
    private let statusURL: URL
    private let stopURL: URL
    private let audioEngine = AVAudioEngine()
    private let targetRate = 8_000.0
    private var rawHandle: FileHandle?
    private var inputRate = 0.0
    private var sourcePhase = 0.0
    private var stopTimer: Timer?
    private var finishing = false

    // Count-in + metronome.
    // The count-in bar and the metronome are ONE continuous, gapless audio
    // stream (the same one-bar buffer played once, then looped), so they can
    // never drift apart. Everything else (the on-screen countdown, when
    // recording starts, where your notes land) is timed from the moment that
    // stream is actually heard, read back from the audio clock.
    private let beatSeconds: Double
    private let beatsPerBar: Int
    private let metronomeOn: Bool
    private let keyTonic: Int?      // project key from the panel (nil = auto-detect)
    private let keyIsMinor: Bool
    private let beatboxMode: Bool   // true: find drum hits (timing + loudness) instead of pitches
    private let clickEngine = AVAudioEngine()
    private let clickPlayer = AVAudioPlayerNode()
    private var clicksReady = false
    private var clickBeatSeconds: Double            // beat length after rounding to whole samples
    private var outputLatency = 0.0
    private var playRequestedSeconds = 0.0
    private var clickAnchorSeconds: Double?          // host clock: when the first count-in click is heard
    private var recordStartSeconds = Double.infinity // host clock: downbeat after the count-in
    private var lastBeatShown = -1

    init(arguments: [String]) {
        rawURL = URL(fileURLWithPath: arguments[1])
        resultURL = URL(fileURLWithPath: arguments[2])
        statusURL = URL(fileURLWithPath: arguments[3])
        stopURL = URL(fileURLWithPath: arguments[4])
        if arguments.count >= 8 {
            beatSeconds = max(0.15, min(3.0, Double(arguments[5]) ?? 0.5))
            beatsPerBar = max(1, min(16, Int(arguments[6]) ?? 4))
            metronomeOn = arguments[7] == "1"
            if arguments.count >= 10, let tonic = Int(arguments[8]), tonic >= 0, tonic < 12 {
                keyTonic = tonic
            } else {
                keyTonic = nil
            }
            keyIsMinor = arguments.count >= 10 && arguments[9] == "minor"
            beatboxMode = arguments.count >= 11 && arguments[10] == "beatbox"
        } else {
            beatSeconds = 0.5
            beatsPerBar = 0   // old panel: no count-in
            metronomeOn = false
            keyTonic = nil
            keyIsMinor = false
            beatboxMode = false
        }
        clickBeatSeconds = beatSeconds
    }

    private static func nowSeconds() -> Double {
        AVAudioTime.seconds(forHostTime: mach_absolute_time())
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        writeStatus("authorizing")
        stopTimer = Timer.scheduledTimer(withTimeInterval: 0.01, repeats: true) { [weak self] _ in
            self?.tick()
        }
        AVCaptureDevice.requestAccess(for: .audio) { [weak self] granted in
            DispatchQueue.main.async {
                guard let self else { return }
                guard granted else {
                    self.fail("Allow microphone access for REAPER AI Humming Input in System Settings.")
                    return
                }
                self.startRecording()
            }
        }
    }

    // One bar of clicks: accented beat 1, softer other beats, silence between.
    private func makeBar(format: AVAudioFormat) -> AVAudioPCMBuffer? {
        let beatFrames = max(1, Int((beatSeconds * format.sampleRate).rounded()))
        let totalFrames = beatFrames * beatsPerBar
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(totalFrames)),
              let channels = buffer.floatChannelData else { return nil }
        buffer.frameLength = AVAudioFrameCount(totalFrames)
        let clickFrames = min(beatFrames, Int(format.sampleRate * 0.04))
        for channel in 0..<Int(format.channelCount) {
            let data = channels[channel]
            for index in 0..<totalFrames { data[index] = 0 }
            for beat in 0..<beatsPerBar {
                let frequency = beat == 0 ? 1_760.0 : 1_320.0
                let gain: Float = (beat == 0 ? 0.8 : 0.55) * (beatboxMode ? 0.35 : 1)   // quieter click = less leaks into the mic
                for index in 0..<clickFrames {
                    let time = Double(index) / format.sampleRate
                    data[beat * beatFrames + index] = gain * Float(exp(-time * 110) * sin(2 * Double.pi * frequency * time))
                }
            }
        }
        clickBeatSeconds = Double(beatFrames) / format.sampleRate
        return buffer
    }

    private func startClicks() {
        guard beatsPerBar > 0,
              let format = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 2),
              let bar = makeBar(format: format) else { return }
        clickEngine.attach(clickPlayer)
        clickEngine.connect(clickPlayer, to: clickEngine.mainMixerNode, format: format)
        clickEngine.prepare()
        do {
            try clickEngine.start()
        } catch {
            return   // no sound, but the on-screen countdown still works
        }
        clickPlayer.scheduleBuffer(bar, at: nil, options: [], completionHandler: nil)          // count-in
        if metronomeOn {
            clickPlayer.scheduleBuffer(bar, at: nil, options: .loops, completionHandler: nil)  // keeps going
        }
        outputLatency = clickEngine.outputNode.presentationLatency
        playRequestedSeconds = Self.nowSeconds()
        clickPlayer.play()
        clicksReady = true
    }

    private func startRecording() {
        let input = audioEngine.inputNode
        let format = input.outputFormat(forBus: 0)
        guard format.sampleRate > 0 else {
            fail("The selected microphone has no usable sample rate.")
            return
        }

        inputRate = format.sampleRate
        FileManager.default.createFile(atPath: rawURL.path, contents: nil)
        guard let handle = FileHandle(forWritingAtPath: rawURL.path) else {
            fail("Could not create the temporary humming recording.")
            return
        }
        rawHandle = handle
        input.installTap(onBus: 0, bufferSize: 1_024, format: format) { [weak self] buffer, when in
            self?.capture(buffer, at: when)
        }
        audioEngine.prepare()
        do {
            try audioEngine.start()
        } catch {
            fail("Could not start microphone capture: \(error.localizedDescription)")
            return
        }

        startClicks()
        if !clicksReady {
            setAnchor(Self.nowSeconds() + 0.3)   // silent fallback (or old panel)
        }
        tick()
    }

    private func setAnchor(_ seconds: Double) {
        clickAnchorSeconds = seconds
        recordStartSeconds = seconds + Double(beatsPerBar) * clickBeatSeconds
    }

    // Read the audio clock to learn exactly when sample 0 of the click stream is heard.
    private func measureAnchor() {
        guard clicksReady, clickAnchorSeconds == nil else { return }
        if let nodeTime = clickPlayer.lastRenderTime, nodeTime.isHostTimeValid, nodeTime.isSampleTimeValid,
           let playerTime = clickPlayer.playerTime(forNodeTime: nodeTime), playerTime.isSampleTimeValid,
           playerTime.sampleTime >= 0, playerTime.sampleRate > 0 {
            let renderSeconds = AVAudioTime.seconds(forHostTime: nodeTime.hostTime)
            setAnchor(renderSeconds - Double(playerTime.sampleTime) / playerTime.sampleRate + outputLatency)
        } else if Self.nowSeconds() - playRequestedSeconds > 0.5 {
            setAnchor(playRequestedSeconds + outputLatency)   // clock unavailable: best guess
        }
    }

    // Runs every 10 ms: updates the countdown / beat display from the audio clock.
    private func tick() {
        if FileManager.default.fileExists(atPath: stopURL.path), !finishing {
            stopAndAnalyze()
            return
        }
        guard !finishing else { return }
        measureAnchor()
        guard let anchor = clickAnchorSeconds else { return }
        let now = Self.nowSeconds()
        let beat = Int(floor((now - anchor) / clickBeatSeconds))
        guard beat >= 0, beat != lastBeatShown else { return }
        lastBeatShown = beat
        if beat < beatsPerBar {
            writeStatus("countdown\n\(beatsPerBar - beat)")
        } else if metronomeOn {
            writeStatus("listening\n\(beat % beatsPerBar + 1)")   // beat number within the bar
        } else if beat == beatsPerBar {
            writeStatus("listening")
        }
    }

    // Average every input sample that falls into each 8 kHz output sample
    // (a simple low-pass filter), and drop audio from before the count-in ends.
    private var accumulator: Float = 0
    private var accumulatorCount = 0

    private func capture(_ buffer: AVAudioPCMBuffer, at when: AVAudioTime) {
        guard let channels = buffer.floatChannelData, buffer.frameLength > 0, inputRate > 0 else { return }
        let channelCount = Int(buffer.format.channelCount)
        let frameCount = Int(buffer.frameLength)

        var firstIndex = 0
        // Beatbox also records the count-in bar: you are quiet there, so it shows how loud
        // the click leaks into the mic and the analyser can subtract exactly that much.
        let recordStart = (beatboxMode && clicksReady) ? (clickAnchorSeconds ?? Double.infinity) : recordStartSeconds
        guard recordStart.isFinite else { return }
        if when.isHostTimeValid {
            let bufferStart = AVAudioTime.seconds(forHostTime: when.hostTime)
            let skip = (recordStart - bufferStart) * inputRate
            if skip >= Double(frameCount) { return }
            firstIndex = max(0, Int(skip.rounded(.up)))
        } else if Self.nowSeconds() < recordStart {
            return
        }

        let sourceStep = inputRate / targetRate
        var output = Data()
        output.reserveCapacity(Int(Double(frameCount) / sourceStep + 2) * MemoryLayout<Int16>.size)
        for index in firstIndex..<frameCount {
            var sample: Float = 0
            for channel in 0..<channelCount { sample += channels[channel][index] }
            accumulator += sample / Float(channelCount)
            accumulatorCount += 1
            sourcePhase += 1
            if sourcePhase >= sourceStep {
                sourcePhase -= sourceStep
                let averaged = accumulator / Float(max(1, accumulatorCount))
                accumulator = 0
                accumulatorCount = 0
                let clipped = max(-1.0, min(1.0, averaged))
                var pcm = Int16((clipped * 32_767).rounded()).littleEndian
                withUnsafeBytes(of: &pcm) { output.append(contentsOf: $0) }
            }
        }
        rawHandle?.write(output)
    }

    private func stopClicks() {
        clickPlayer.stop()
        clickEngine.stop()
    }

    private func stopAndAnalyze() {
        try? FileManager.default.removeItem(at: stopURL)
        finishing = true
        stopClicks()
        writeStatus("processing")
        audioEngine.inputNode.removeTap(onBus: 0)
        audioEngine.stop()
        try? rawHandle?.close()
        rawHandle = nil

        let rawURL = rawURL
        let resultURL = resultURL
        let statusURL = statusURL
        // The mic can pick up the metronome; tell the analyser where clicks were.
        let clickInterval: Double? = metronomeOn && clicksReady ? clickBeatSeconds : nil
        let isBeatbox = beatboxMode, tonic = keyTonic, minor = keyIsMinor
        let leadIn = (beatboxMode && clicksReady) ? Double(beatsPerBar) * clickBeatSeconds : 0
        let barBeats = max(1, beatsPerBar)
        DispatchQueue.global(qos: .userInitiated).async {
            let result = isBeatbox
                ? Self.analyzeBeats(rawURL: rawURL, clickInterval: clickInterval, leadIn: leadIn, beatsPerBar: barBeats)
                : Self.analyze(rawURL: rawURL, clickInterval: clickInterval,
                               keyTonic: tonic, keyIsMinor: minor)
            do {
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.sortedKeys]
                try encoder.encode(result).write(to: resultURL, options: .atomic)
                try "done\nDetected \(result.notes.count) MIDI notes.".write(to: statusURL, atomically: true, encoding: .utf8)
            } catch {
                try? "error\nCould not save detected notes: \(error.localizedDescription)".write(to: statusURL, atomically: true, encoding: .utf8)
            }
            // eval/record_real.py sets AI_DAW_KEEP_RAW=1 to keep the take for scoring.
            if ProcessInfo.processInfo.environment["AI_DAW_KEEP_RAW"] != "1" {
                try? FileManager.default.removeItem(at: rawURL)
            }
            DispatchQueue.main.async { NSApp.terminate(nil) }
        }
    }

    private static func median(_ values: [Double]) -> Double {
        let sorted = values.sorted()
        let count = sorted.count
        if count == 0 { return 0 }
        return count % 2 == 1 ? sorted[count / 2] : (sorted[count / 2 - 1] + sorted[count / 2]) / 2
    }

    // Beatbox: find the moments you hit a drum sound. Each hit is a sudden jump in
    // loudness; its size becomes the velocity. Which drum it is comes from the button
    // you picked in the panel, so no sound classification is needed here.
    // Evaluation entry point (no microphone): analyse a saved 8 kHz recording and write the notes.
    //   HummingCapture --eval hum     in.raw out.json [round 1|0] [keyTonic|-1] [major|minor]
    //   HummingCapture --eval beatbox in.raw out.json [clickInterval] [leadIn] [beatsPerBar]
    static func evalMain(_ args: [String]) -> Int32 {
        guard args.count >= 5 else { return 2 }
        func extra(_ index: Int) -> String? { args.count > index ? args[index] : nil }
        let raw = URL(fileURLWithPath: args[3])
        let out = URL(fileURLWithPath: args[4])
        let result: CaptureResult
        if args[2] == "beatbox" {
            let interval = Double(extra(5) ?? "") ?? 0
            result = analyzeBeats(rawURL: raw, clickInterval: interval > 0 ? interval : nil,
                                  leadIn: Double(extra(6) ?? "") ?? 0, beatsPerBar: Int(extra(7) ?? "") ?? 4)
        } else {
            let tonic = Int(extra(6) ?? "") ?? -1
            result = analyze(rawURL: raw, clickInterval: nil, keyTonic: tonic >= 0 ? tonic : nil,
                             keyIsMinor: extra(7) == "minor", roundNotes: extra(5) != "0")
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        do { try encoder.encode(result).write(to: out, options: .atomic) } catch { return 1 }
        return 0
    }

    private static func analyzeBeats(rawURL: URL, clickInterval: Double? = nil,
                                     leadIn: Double = 0, beatsPerBar: Int = 4) -> CaptureResult {
        guard let data = try? Data(contentsOf: rawURL), data.count >= 640 else {
            return CaptureResult(duration: 0, notes: [])
        }
        var samples = [Float]()
        samples.reserveCapacity(data.count / 2)
        data.withUnsafeBytes { bytes in
            let values = bytes.bindMemory(to: UInt8.self)
            var index = 0
            while index + 1 < values.count {
                let value = UInt16(values[index]) | UInt16(values[index + 1]) << 8
                samples.append(Float(Int16(bitPattern: value)) / 32_768.0)
                index += 2
            }
        }
        let rate = 8_000.0
        let totalDuration = Double(samples.count) / rate
        let duration = max(0, totalDuration - leadIn)
        let frame = 64, hop = 40                       // 8 ms window, 5 ms step
        let pad = 4 * hop                              // silence in front so a hit at time 0 still "jumps"
        samples.insert(contentsOf: [Float](repeating: 0, count: pad), at: 0)
        let frameCount = (samples.count - frame) / hop
        guard frameCount > 8 else { return CaptureResult(duration: duration, notes: []) }
        func frameTime(_ i: Int) -> Double { (Double(i * hop) + Double(frame) / 2 - Double(pad)) / rate }

        var rms = [Float](repeating: 0, count: frameCount)
        var logE = [Float](repeating: 0, count: frameCount)
        for i in 0..<frameCount {
            var energy: Float = 0
            for k in (i * hop)..<(i * hop + frame) { energy += samples[k] * samples[k] }
            rms[i] = sqrt(energy / Float(frame))
            logE[i] = log(rms[i] + 1e-4)
        }

        // --- Metronome leak: measured in the count-in bar, where you are quiet -------------
        // A click can leak into the mic a few ms after it plays. For each click window
        // [-30 ms, +100 ms] we know how loud the leak is; in the recording, anything in such a
        // window that is not clearly louder than the leak is ignored.
        var inWindow = [Bool](repeating: false, count: frameCount)
        var windowLeak = [Float](repeating: 0, count: frameCount)
        if let interval = clickInterval, interval > 0, leadIn > 0 {
            func peak(in click: Double) -> Float {
                var best: Float = 0
                for i in 0..<frameCount where frameTime(i) >= click - 0.03 && frameTime(i) <= click + 0.10 {
                    best = max(best, rms[i])
                }
                return best
            }
            let bar = max(1, beatsPerBar)
            let accentLeak = peak(in: 0)
            var otherPeaks: [Float] = []
            for b in 1..<max(2, bar) { otherPeaks.append(peak(in: Double(b) * interval)) }
            otherPeaks.sort()
            let otherLeak = otherPeaks.isEmpty ? accentLeak : otherPeaks[otherPeaks.count / 3]
            var k = 0
            while Double(k) * interval < totalDuration {
                let click = Double(k) * interval
                let leak = (k % bar == 0) ? accentLeak : otherLeak
                for i in 0..<frameCount where frameTime(i) >= click - 0.03 && frameTime(i) <= click + 0.10 {
                    inWindow[i] = true
                    windowLeak[i] = leak
                }
                k += 1
            }
        }

        // Quiet reference: frames outside the count-in and outside click windows.
        var quiet: [Float] = []
        for i in 0..<frameCount where frameTime(i) >= leadIn && !inWindow[i] { quiet.append(rms[i]) }
        quiet.sort()
        let floorLevel = quiet.isEmpty ? 0.004 : quiet[Int(Double(quiet.count) * 0.2)]
        let gate = max(0.004, floorLevel * 3)

        // People often come in a little early on the first beat. A hit up to 80 ms before the
        // downbeat counts (and lands on beat 1); less at very fast tempos, so the last
        // count-in click can never be mistaken for a hit.
        let earlyGrace = leadIn > 0 ? min(0.08, 0.4 * (clickInterval ?? 0.2)) : 0
        var flux = [Float](repeating: 0, count: frameCount)
        for i in 3..<frameCount { flux[i] = logE[i] - min(logE[i - 3], logE[i - 2], logE[i - 1]) }
        for i in 0..<frameCount {
            if frameTime(i) < leadIn - earlyGrace { flux[i] = 0 }                // count-in is not music
            else if inWindow[i] && rms[i] < 2.0 * windowLeak[i] { flux[i] = 0 } // just the click
        }

        let refractory = Int(0.055 * rate / Double(hop))   // 55 ms: allows 32nd-note hi-hats at ~110 BPM
        var hits: [(time: Double, peak: Double)] = []
        var lastFrame = -1000
        var i = 3
        while i < frameCount {
            if flux[i] > 0.9 && rms[i] >= gate {
                var j = i
                for k in i..<min(frameCount, i + 5) where flux[k] > flux[j] { j = k }
                var peak: Float = 0
                for k in j..<min(frameCount, j + 8) { peak = max(peak, rms[k]) }
                if j - lastFrame >= refractory {
                    let time = frameTime(j) - 0.004 - leadIn
                    hits.append((max(0, time), Double(peak)))
                    lastFrame = j
                }
                i = j + refractory
            } else {
                i += 1
            }
        }
        guard !hits.isEmpty else { return CaptureResult(duration: duration, notes: []) }
        let loud = hits.map { $0.peak }.sorted()
        let reference = max(0.001, loud[min(loud.count - 1, Int(Double(loud.count) * 0.9))])
        let notes = hits.map { hit in
            CapturedNote(start: hit.time, end: hit.time + 0.1, pitch: 0,
                         confidence: min(1, max(0.2, hit.peak / reference)))
        }
        return CaptureResult(duration: duration, notes: notes)
    }

    private static func analyze(rawURL: URL, clickInterval: Double? = nil,
                                keyTonic: Int? = nil, keyIsMinor: Bool = false,
                                roundNotes: Bool = true) -> CaptureResult {
        guard let data = try? Data(contentsOf: rawURL), data.count >= 640 else {
            return CaptureResult(duration: 0, notes: [])
        }
        var samples = [Float]()
        samples.reserveCapacity(data.count / 2)
        data.withUnsafeBytes { bytes in
            let values = bytes.bindMemory(to: UInt8.self)
            var index = 0
            while index + 1 < values.count {
                let value = UInt16(values[index]) | UInt16(values[index + 1]) << 8
                samples.append(Float(Int16(bitPattern: value)) / 32_768.0)
                index += 2
            }
        }

        let rate = 8_000.0
        let frame = 320                 // 40 ms analysis window
        let hop = 80                    // 10 ms between frames
        let maxLag = Int(rate / 70)     // lowest pitch ~70 Hz
        let minLag = Int(rate / 700)    // highest pitch ~700 Hz
        let duration = Double(samples.count) / rate
        let frameCount = (samples.count - frame - maxLag) / hop
        guard frameCount > 0 else { return CaptureResult(duration: duration, notes: []) }

        // --- Loudness gate -------------------------------------------------
        var rms = [Float](repeating: 0, count: frameCount)
        for i in 0..<frameCount {
            let start = i * hop
            var energy: Float = 0
            for k in start..<(start + frame) { energy += samples[k] * samples[k] }
            rms[i] = sqrt(energy / Float(frame))
        }
        let sortedRms = rms.sorted()
        let loud = sortedRms[min(sortedRms.count - 1, Int(Double(sortedRms.count) * 0.9))]
        let threshold = max(0.008, loud * 0.12)

        // --- YIN pitch detection per frame -----------------------------------
        // YIN is much less prone to octave errors than plain autocorrelation.
        var pitch = [Double?](repeating: nil, count: frameCount)
        var confidence = [Double](repeating: 0, count: frameCount)
        var cmnd = [Float](repeating: 1, count: maxLag + 1)
        for i in 0..<frameCount where rms[i] >= threshold {
            let start = i * hop
            var running: Float = 0
            cmnd[0] = 1
            for tau in 1...maxLag {
                var difference: Float = 0
                for k in 0..<frame {
                    let delta = samples[start + k] - samples[start + k + tau]
                    difference += delta * delta
                }
                running += difference
                cmnd[tau] = running > 1e-12 ? difference * Float(tau) / running : 1
            }
            var chosen = -1
            var tau = minLag
            while tau < maxLag {
                if cmnd[tau] < 0.15 {
                    while tau + 1 < maxLag && cmnd[tau + 1] < cmnd[tau] { tau += 1 }
                    chosen = tau
                    break
                }
                tau += 1
            }
            if chosen < 0 {
                var best = minLag
                for candidate in minLag..<maxLag where cmnd[candidate] < cmnd[best] { best = candidate }
                if cmnd[best] > 0.35 { continue }   // too noisy/breathy to trust
                chosen = best
            }
            let a = Double(cmnd[chosen - 1]), b = Double(cmnd[chosen]), c = Double(cmnd[min(chosen + 1, maxLag)])
            let denominator = a - 2 * b + c
            let offset = abs(denominator) > 1e-12 ? max(-1, min(1, 0.5 * (a - c) / denominator)) : 0
            let frequency = rate / (Double(chosen) + offset)
            pitch[i] = 69 + 12 * log2(frequency / 440)   // fractional MIDI number
            confidence[i] = 1 - b
        }

        // --- Ignore frames where the metronome click leaked into the mic -----
        var masked = [Bool](repeating: false, count: frameCount)
        if let interval = clickInterval, interval > 0 {
            let span = Double(frame + maxLag) / rate        // audio each frame looks at
            var click = 0.0
            while click < duration {
                let first = max(0, Int(ceil((click - span) * rate / Double(hop))))
                let last = min(frameCount - 1, Int(floor((click + 0.045) * rate / Double(hop))))
                if first <= last { for k in first...last { masked[k] = true; pitch[k] = nil } }
                click += interval
            }
        }

        // --- Smooth the pitch line and fix octave slips ----------------------
        var smooth = pitch
        for i in 0..<frameCount {
            guard var value = pitch[i] else { continue }
            let window = pitch[max(0, i - 3)...min(frameCount - 1, i + 3)].compactMap { $0 }
            guard window.count >= 3 else { continue }
            let center = median(window)
            while value - center > 6 { value -= 12 }
            while center - value > 6 { value += 12 }
            smooth[i] = median(window.filter { abs($0 - center) <= 6 } + [value])
        }

        // --- Tuning correction ---------------------------------------------
        // Most people hum slightly sharp or flat of the piano's tuning. If every
        // note sits ~40 cents off, rounding flips back and forth between two
        // notes. Measure the singer's offset over long (~200 ms) windows so
        // vibrato averages out, then remove it before rounding.
        var longMedians: [Double] = []
        for i in 0..<frameCount where smooth[i] != nil {
            let window = smooth[max(0, i - 10)...min(frameCount - 1, i + 10)].compactMap { $0 }
            if window.count >= 11 { longMedians.append(median(window)) }
        }
        var tuning = 0.0
        if longMedians.count >= 10 {
            var real = 0.0, imaginary = 0.0
            for value in longMedians {
                let fraction = value - value.rounded()
                real += cos(2 * Double.pi * fraction)
                imaginary += sin(2 * Double.pi * fraction)
            }
            real /= Double(longMedians.count)
            imaginary /= Double(longMedians.count)
            if (real * real + imaginary * imaginary).squareRoot() > 0.5 {
                tuning = atan2(imaginary, real) / (2 * Double.pi)
            }
        }
        let values: [Double?] = smooth.map { entry -> Double? in
            guard let entry else { return nil }
            return entry - tuning
        }

        // --- Round to the intended notes ---------------------------------------
        // People scoop into notes and glide between them, and drift sharp/flat.
        // A beginner's "C, D, E" would otherwise show up as B, B-flat, C, C#, D...
        // So: (1) keep only frames where the pitch is steady, ignoring the slides;
        // (2) group steady frames into notes; (3) round each note to the nearest
        // semitone; (4) pull stray out-of-key notes into the key that fits best.
        let roundToKey = roundNotes     // false keeps every semitone you hummed (used by the evaluation)
        let minimumSteadyFrames = 7     // a note must hold steady for ~70 ms
        let groupingTolerance = 0.65    // semitones; larger = fewer, "looser" notes

        var steady = [Bool](repeating: false, count: frameCount)
        for index in 2..<max(2, frameCount - 2) {
            guard !masked[index], values[index] != nil,
                  let before = values[index - 2], let after = values[index + 2] else { continue }
            if abs(after - before) < 0.5 { steady[index] = true }   // < 0.5 semitone change in 40 ms
        }

        struct Run { var first: Int; var last: Int; var pitches: [Double] }
        var runs: [Run] = []
        var openRun: Run?
        for index in 0..<frameCount where steady[index] {
            guard let value = values[index] else { continue }
            if var run = openRun, index - run.last <= 3, abs(value - median(run.pitches)) < groupingTolerance {
                run.last = index
                run.pitches.append(value)
                openRun = run
            } else {
                if let run = openRun { runs.append(run) }
                openRun = Run(first: index, last: index, pitches: [value])
            }
        }
        if let run = openRun { runs.append(run) }
        runs = runs.filter { $0.pitches.count >= minimumSteadyFrames }

        struct RoundedNote { var start: Int; var end: Int; var exact: Double; var pitch: Int; var confidence: Double }
        var roundedNotes: [RoundedNote] = runs.map { run in
            let exact = median(run.pitches)
            let averageConfidence = (run.first...run.last).map { confidence[$0] }.reduce(0, +) / Double(run.last - run.first + 1)
            return RoundedNote(start: run.first, end: run.last + 1, exact: exact,
                               pitch: min(127, max(0, Int(exact.rounded()))), confidence: averageConfidence)
        }

        // Stretch notes over the slides between them (split at the halfway point).
        for index in 0..<max(0, roundedNotes.count - 1) {
            let gap = roundedNotes[index + 1].start - roundedNotes[index].end
            if gap > 0 && gap <= 12 {
                let middle = roundedNotes[index].end + gap / 2
                roundedNotes[index].end = middle
                roundedNotes[index + 1].start = middle
            } else if gap > 0 {
                roundedNotes[index].end = min(roundedNotes[index].end + 3, roundedNotes[index + 1].start)
            }
        }

        func mergeNeighbours(_ notes: [RoundedNote], maxGap: Int) -> [RoundedNote] {
            var result: [RoundedNote] = []
            for note in notes {
                if var previous = result.last, previous.pitch == note.pitch, note.start - previous.end <= maxGap {
                    previous.end = note.end
                    previous.exact = (previous.exact + note.exact) / 2
                    previous.confidence = max(previous.confidence, note.confidence)
                    result[result.count - 1] = previous
                } else {
                    result.append(note)
                }
            }
            return result
        }
        roundedNotes = mergeNeighbours(roundedNotes, maxGap: 12)

        let forcedTonic: Int? = keyTonic.map { keyIsMinor ? ($0 + 3) % 12 : $0 }  // minor uses its relative major's notes
        // (Needs at least one note: with a project key set and nothing hummed, the list is empty.)
        if roundToKey && !roundedNotes.isEmpty && (roundedNotes.count >= 4 || forcedTonic != nil) {
            let majorScale: Set<Int> = [0, 2, 4, 5, 7, 9, 11]   // minor keys share notes with their relative major
            var bestTonic = 0
            var bestScore = -Double.infinity
            for tonic in (forcedTonic.map { [$0] } ?? Array(0..<12)) {
                var score = 0.0
                for note in roundedNotes {
                    let length = Double(note.end - note.start)
                    score += majorScale.contains(((note.pitch - tonic) % 12 + 12) % 12) ? length : -1.5 * length
                }
                if roundedNotes.first!.pitch % 12 == tonic { score += 3 }
                if roundedNotes.last!.pitch % 12 == tonic { score += 3 }
                if score > bestScore { bestScore = score; bestTonic = tonic }
            }
            for index in roundedNotes.indices {
                let pitch = roundedNotes[index].pitch
                if majorScale.contains(((pitch - bestTonic) % 12 + 12) % 12) { continue }
                let options = [pitch - 1, pitch + 1].filter { majorScale.contains((($0 - bestTonic) % 12 + 12) % 12) }
                if let nearest = options.min(by: { abs(Double($0) - roundedNotes[index].exact) < abs(Double($1) - roundedNotes[index].exact) }) {
                    roundedNotes[index].pitch = min(127, max(0, nearest))
                }
            }
            roundedNotes = mergeNeighbours(roundedNotes, maxGap: 1)
        }

        let halfFrame = Double(frame) / 2 / rate
        let merged: [CapturedNote] = roundedNotes.map { note in
            CapturedNote(start: Double(note.start * hop) / rate + halfFrame,
                         end: Double(note.end * hop) / rate + halfFrame,
                         pitch: note.pitch, confidence: note.confidence)
        }
        return CaptureResult(duration: duration, notes: merged)
    }

    private func fail(_ message: String) {
        finishing = true
        stopClicks()
        audioEngine.inputNode.removeTap(onBus: 0)
        audioEngine.stop()
        try? rawHandle?.close()
        writeStatus("error\n\(message)")
        NSApp.terminate(nil)
    }

    private func writeStatus(_ text: String) {
        try? text.write(to: statusURL, atomically: true, encoding: .utf8)
    }
}

if CommandLine.arguments.count >= 5 && CommandLine.arguments[1] == "--eval" {
    exit(HummingCaptureDelegate.evalMain(CommandLine.arguments))
}
guard CommandLine.arguments.count == 5 || CommandLine.arguments.count == 8 || CommandLine.arguments.count == 10 || CommandLine.arguments.count == 11 else { exit(2) }
let application = NSApplication.shared
application.setActivationPolicy(.accessory)
let delegate = HummingCaptureDelegate(arguments: CommandLine.arguments)
application.delegate = delegate
application.run()
