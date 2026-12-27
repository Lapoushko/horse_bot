"""Offline release checks. No device, network or signing secrets required."""
import re
import hashlib
import pathlib
import struct
import unittest

root = pathlib.Path(__file__).parent
manifest = root / 'updates' / 'stable.dat'


@unittest.skipUnless(manifest.exists(), 'release not packaged')
class Release(unittest.TestCase):
    def test_artifacts(self):
        magic, version, length, digest, signature = struct.unpack('>8sII32s64s', manifest.read_bytes())
        self.assertEqual(magic, b'TOYS3R8!')
        image = (manifest.parent / f'toy-{version}.bin').read_bytes()
        self.assertEqual(length, len(image))
        self.assertLessEqual(length, 0x300000)
        self.assertEqual(image[0], 0xe9)
        self.assertEqual(image[12:14], b'\x09\x00')
        self.assertEqual(hashlib.sha256(image).digest(), digest)
        self.assertTrue(f'TOYS3R8:{version}\0'.encode() in image)
        self.assertFalse(b'LOCAL_ONLY_BOOTSTRAP' in image)
        # TLS includes NUL-terminated PEM delimiter literals.
        self.assertFalse(re.search(rb'-----BEGIN [^-]*PRIVATE KEY-----(?!\x00)', image))
        self.assertFalse(re.search(rb'(?i)[a-z]:[\\/]+users[\\/]', image))
        self.assertTrue(any(signature))


if __name__ == '__main__':
    unittest.main()
