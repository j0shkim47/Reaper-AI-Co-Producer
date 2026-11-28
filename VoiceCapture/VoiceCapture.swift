import AppKit
import AVFoundation
import Speech

final class VoiceCaptureDelegate: NSObject, NSApplicationDelegate {
    private let transcriptURL: URL
    private let statusURL: URL
    private let stopURL: URL
    private let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "en-US"))
    private let audioEngine = AVAudioEngine()
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var stopTimer: Timer?
    private var finishing = false
    private var terminated = false

    // Auto-stop: once the user has said something, stop listening after this
    // much silence (no new words). The panel then sends the request by itself.
    private let silenceAfterSpeech: TimeInterval = 1.4
    // Give up if nothing at all is said for this long.
    private let silenceBeforeSpeech: TimeInterval = 8
    private let maximumDuration: TimeInterval = 30
    private var listeningStarted = Date()
    private var lastChange = Date()
    private var lastTranscript = ""

    // Words Apple's recognizer should favour. Without these, "chord" often
    // comes out as "cord"/"quote" and the note "C" as "sea"/"see".
    private static let musicVocabulary: [String] = [
        "chord", "chords", "C chord", "C major", "C minor", "D major", "D minor",
        "E major", "E minor", "F major", "F minor", "G major", "G minor",
        "A major", "A minor", "B major", "B minor", "B flat", "E flat", "A flat",
        "F sharp", "C sharp", "G sharp", "major", "minor", "seventh", "major seventh",
        "minor seventh", "diminished", "augmented", "sus2", "sus4", "sharp", "flat",
        "octave", "octave up", "octave down", "track", "track 1", "track 2", "beats",
        "4 beats", "bar", "bars", "BPM", "tempo", "faster", "slower", "reverb", "delay",
        "MIDI", "melody", "bass", "bassline", "hi-hat", "snare", "kick", "arpeggio",
        "middle C", "note", "notes", "reset",
    ]

    init(arguments: [String]) {
        transcriptURL = URL(fileURLWithPath: arguments[1])
        statusURL = URL(fileURLWithPath: arguments[2])
        stopURL = URL(fileURLWithPath: arguments[3])
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        writeStatus("authorizing")
        stopTimer = Timer.scheduledTimer(withTimeInterval: 0.2, repeats: true) { [weak self] _ in
            self?.tick()
        }
        SFSpeechRecognizer.requestAuthorization { [weak self] status in
            guard let self else { return }
            guard status == .authorized else {
                DispatchQueue.main.async { self.fail("Allow Speech Recognition for REAPER AI Voice Input in System Settings.") }
                return
            }
            AVCaptureDevice.requestAccess(for: .audio) { granted in
                DispatchQueue.main.async {
                    guard granted else {
                        self.fail("Allow microphone access for REAPER AI Voice Input in System Settings.")
                        return
                    }
                    self.startRecognition()
                }
            }
        }
    }

    private func startRecognition() {
        guard let recognizer, recognizer.isAvailable else {
            fail("Apple speech recognition is currently unavailable.")
            return
        }

        let audioRequest = SFSpeechAudioBufferRecognitionRequest()
        audioRequest.shouldReportPartialResults = true
        audioRequest.contextualStrings = Self.musicVocabulary
        audioRequest.taskHint = .dictation
        if #available(macOS 13.0, *) {
            audioRequest.addsPunctuation = false
        }
        // Prefer private on-device recognition; fall back to Apple's server
        // recognizer only if this Mac can't do it locally.
        if recognizer.supportsOnDeviceRecognition {
            audioRequest.requiresOnDeviceRecognition = true
        }
        request = audioRequest

        let input = audioEngine.inputNode
        let format = input.outputFormat(forBus: 0)
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { [weak audioRequest] buffer, _ in
            audioRequest?.append(buffer)
        }
        audioEngine.prepare()
        do {
            try audioEngine.start()
        } catch {
            fail("Could not start microphone capture: \(error.localizedDescription)")
            return
        }

        listeningStarted = Date()
        lastChange = Date()
        writeStatus("listening")
        task = recognizer.recognitionTask(with: audioRequest) { [weak self] result, error in
            DispatchQueue.main.async {
                guard let self else { return }
                if let result {
                    let text = result.bestTranscription.formattedString
                    // Ignore the empty "final" result Apple can send after endAudio.
                    let hasWords = !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    if hasWords && text != self.lastTranscript {
                        self.lastTranscript = text
                        self.lastChange = Date()
                        self.writeTranscript(text)
                    }
                    if result.isFinal { self.finish() }
                }
                if let error, !self.finishing {
                    self.fail("Speech recognition stopped: \(error.localizedDescription)")
                }
            }
        }
    }

    private func tick() {
        guard !finishing else { return }
        if FileManager.default.fileExists(atPath: stopURL.path) {
            try? FileManager.default.removeItem(at: stopURL)
            stopListening()
            return
        }
        guard task != nil else { return }
        let now = Date()
        let spoke = !lastTranscript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        if spoke && now.timeIntervalSince(lastChange) >= silenceAfterSpeech {
            stopListening()
        } else if !spoke && now.timeIntervalSince(listeningStarted) >= silenceBeforeSpeech {
            stopListening()
        } else if now.timeIntervalSince(listeningStarted) >= maximumDuration {
            stopListening()
        }
    }

    private func stopListening() {
        guard !finishing else { return }
        finishing = true
        writeStatus("processing")
        audioEngine.inputNode.removeTap(onBus: 0)
        audioEngine.stop()
        request?.endAudio()
        // The final transcript normally arrives within a fraction of a second.
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.5) { [weak self] in
            self?.finish()
        }
    }

    private func finish() {
        guard !terminated else { return }
        terminated = true
        finishing = true
        audioEngine.stop()
        if audioEngine.inputNode.numberOfInputs > 0 {
            audioEngine.inputNode.removeTap(onBus: 0)
        }
        writeTranscript(lastTranscript)
        writeStatus("done")
        task?.cancel()
        NSApp.terminate(nil)
    }

    private func fail(_ message: String) {
        guard !terminated else { return }
        terminated = true
        finishing = true
        audioEngine.stop()
        if audioEngine.inputNode.numberOfInputs > 0 {
            audioEngine.inputNode.removeTap(onBus: 0)
        }
        writeStatus("error\n\(message)")
        NSApp.terminate(nil)
    }

    private func writeTranscript(_ text: String) {
        try? text.write(to: transcriptURL, atomically: true, encoding: .utf8)
    }

    private func writeStatus(_ text: String) {
        try? text.write(to: statusURL, atomically: true, encoding: .utf8)
    }
}

guard CommandLine.arguments.count == 4 else { exit(2) }
let application = NSApplication.shared
application.setActivationPolicy(.accessory)
let delegate = VoiceCaptureDelegate(arguments: CommandLine.arguments)
application.delegate = delegate
application.run()
