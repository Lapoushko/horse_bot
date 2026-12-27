"""Run without a board, radio or cloud credentials."""
import io
import json
import tempfile
import unittest
import wave
from pathlib import Path

from make_test_audio import generate
from send_voice import prepare
from toy_usb_sequence import DEMO_STEPS, encode_plan


class HardwareTests(unittest.TestCase):
    def test_plan(self):
        line = encode_plan(DEMO_STEPS)
        self.assertTrue(line.endswith(bytes([10])))
        self.assertEqual(json.loads(line), {"steps": DEMO_STEPS})

    def test_reject_invalid_plans(self):
        for steps in ([], [[]], [["blink", "blink"]], [["unknown"]], [["blink"]] * 17):
            with self.assertRaises(ValueError):
                encode_plan(steps)

    def test_audio(self):
        with tempfile.TemporaryDirectory() as tmp:
            folder = Path(tmp)
            generate(folder)
            a, b = [prepare(folder / name) for name in ("hello.wav", "hello_pavel.wav")]
            self.assertNotEqual(a, b)
            with wave.open(io.BytesIO(a)) as wav:
                self.assertEqual(wav.getparams()[:4], (1, 2, 16000, 80000))
            path = folder / "hello.wav"
            path.write_bytes(a[:-10])
            generate(folder)
            with self.assertRaises(ValueError):
                prepare(path)

    def test_reject_stereo(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / "stereo.wav"
            with wave.open(str(path), "wb") as w:
                w.setparams((2, 2, 16000, 0, "NONE", "NONE"))
                w.writeframes(bytes(400))
            with self.assertRaises(ValueError):
                prepare(path)


if __name__ == "__main__":
    unittest.main()
