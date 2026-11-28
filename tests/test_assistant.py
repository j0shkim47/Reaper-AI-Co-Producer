"""Offline tests for assistant.py (no Claude, no REAPER needed).

Run from the project folder:   python3 -m unittest discover -s tests -v
"""
import json
import os
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parent.parent))
import assistant  # noqa: E402


def check(command):
    return json.loads(assistant.validate_command(command))


class ValidateCommandTests(unittest.TestCase):
    def test_chord_ok_and_null_fields_removed(self):
        result = check({"action": "draw_chord", "track": 1, "notes": "60,64,67", "beats": 4, "bar": None, "bpm": None})
        self.assertEqual(result, {"action": "draw_chord", "track": 1, "notes": "60,64,67", "beats": 4})

    def test_unknown_action_rejected(self):
        with self.assertRaises(ValueError):
            check({"action": "delete_everything"})

    def test_track_is_required_and_bounded(self):
        for track in (None, 0, -1, 129, True, "1"):
            with self.assertRaises(ValueError, msg=repr(track)):
                check({"action": "draw_chord", "track": track, "notes": "60"})

    def test_chord_notes_must_be_midi(self):
        for notes in ("", "abc", "60,200", "-1"):
            with self.assertRaises(ValueError, msg=notes):
                check({"action": "draw_chord", "track": 1, "notes": notes})

    def test_tempo_rules(self):
        self.assertEqual(check({"action": "set_tempo", "bpm": 120})["bpm"], 120)
        with self.assertRaises(ValueError):
            check({"action": "set_tempo", "bpm": 0})
        with self.assertRaises(ValueError):
            check({"action": "adjust_tempo", "tempo_delta": 15})
        self.assertEqual(check({"action": "adjust_tempo", "tempo_delta": -20})["tempo_delta"], -20)

    def test_drums(self):
        self.assertEqual(check({"action": "draw_drums", "track": 3, "pattern": "trap", "bars": 4})["pattern"], "trap")
        with self.assertRaises(ValueError):
            check({"action": "draw_drums", "track": 3, "pattern": "polka", "bars": 4})
        with self.assertRaises(ValueError):
            check({"action": "draw_drums", "track": 3, "pattern": "rock", "bars": 65})

    def test_keys(self):
        self.assertEqual(check({"action": "set_key", "pitch_class": 9, "key_mode": "minor"})["pitch_class"], 9)
        with self.assertRaises(ValueError):
            check({"action": "set_key", "pitch_class": 12, "key_mode": "minor"})
        with self.assertRaises(ValueError):
            check({"action": "set_key", "pitch_class": 0, "key_mode": "dorian"})
        check({"action": "clear_key"})

    def test_edit_note_needs_a_change_and_an_index(self):
        with self.assertRaises(ValueError):
            check({"action": "edit_note", "track": 1, "note_index": 2})
        with self.assertRaises(ValueError):
            check({"action": "edit_note", "track": 1, "note_index": 0, "pitch_class": 11})
        good = check({"action": "edit_note", "track": 1, "note_index": 2, "measure": 1, "pitch_class": 11})
        self.assertEqual(good["pitch_class"], 11)
        with self.assertRaises(ValueError):
            check({"action": "edit_note", "track": 1, "note_index": 1, "beat_shift": 100})

    def test_bar_numbers_start_at_one(self):
        with self.assertRaises(ValueError):
            check({"action": "draw_chord", "track": 1, "notes": "60", "bar": 0})


class SchemaTests(unittest.TestCase):
    def test_every_property_is_required_and_nullable(self):
        # The Claude CLI's structured output needs every field listed as required.
        props = assistant.SCHEMA["properties"]
        self.assertEqual(set(props), set(assistant.SCHEMA["required"]))
        for name, spec in props.items():
            if name != "action":
                self.assertIn({"type": "null"}, spec["anyOf"], name)

    def test_every_action_is_in_the_prompt(self):
        for action in assistant.ACTIONS:
            self.assertIn(action, assistant.SYSTEM_PROMPT, action)

    def test_coach_prompt_never_asks_to_compose(self):
        text = assistant.COACH_PROMPT.lower()
        self.assertIn("do not make the music", text)
        self.assertIn("never write the part for them", text)


class ProcessRequestTests(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.TemporaryDirectory()
        self.root = Path(self.dir.name)
        self.request = self.root / "request.txt"
        self.status = self.root / "status.txt"
        self.response = self.root / "response.json"
        self.request.write_text("make a C major chord on track 1")
        self.original_command_file = assistant.COMMAND_FILE
        assistant.COMMAND_FILE = self.root / "ai_command.json"
        self.original = (assistant.run_claude, assistant.run_coach)

    def tearDown(self):
        assistant.COMMAND_FILE = self.original_command_file
        assistant.run_claude, assistant.run_coach = self.original
        self.dir.cleanup()

    def test_command_mode_writes_command_file(self):
        assistant.run_claude = lambda text: '{"action":"set_tempo","bpm":100}'
        code = assistant.process_request(self.request, self.status, self.response, "r1")
        self.assertEqual(code, 0)
        self.assertTrue(assistant.COMMAND_FILE.exists())
        self.assertTrue(self.status.read_text().startswith("done"))

    def test_coach_mode_never_writes_a_command(self):
        assistant.run_coach = lambda text: "Try a minor key for a moodier feel."
        code = assistant.process_request(self.request, self.status, self.response, "r2", mode="coach")
        self.assertEqual(code, 0)
        self.assertFalse(assistant.COMMAND_FILE.exists())
        self.assertIn("minor key", self.response.read_text())

    def test_errors_reach_the_status_file(self):
        def boom(text):
            raise RuntimeError("Claude took too long to respond. Try again.")
        assistant.run_claude = boom
        code = assistant.process_request(self.request, self.status, self.response, "r3")
        self.assertEqual(code, 1)
        self.assertTrue(self.status.read_text().startswith("error"))
        self.assertFalse(assistant.COMMAND_FILE.exists())

    def test_empty_request_is_refused(self):
        self.request.write_text("   ")
        self.assertEqual(assistant.process_request(self.request, self.status, self.response, "r4"), 1)


if __name__ == "__main__":
    unittest.main()
