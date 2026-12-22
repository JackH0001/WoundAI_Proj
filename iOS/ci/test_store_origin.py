"""Exercise the archive check as generated, without signing or connecting to any service."""
from pathlib import Path
import plistlib
import subprocess
import sys
import tempfile
import unittest


class StoreOriginTests(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.source = Path(folder.name) / "PersonalService.plist"
        self.checker = Path(__file__).with_name("check_store_origin.py")

    def run_check(self, data, ok=False):
        if data is not None:
            self.source.write_bytes(data)
        result = subprocess.run([sys.executable, "-ISB", str(self.checker), str(self.source),
                                 "https://configured-sandbox.example.org",
                                 "https://configured-research.example.org"],
                                capture_output=True, text=True)
        if ok:
            self.assertEqual(result.returncode, 0, result.stderr)
        else:
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("WoundLite store archive blocked", result.stderr)

    def test_own_https_service(self):
        for fmt in [plistlib.FMT_XML, plistlib.FMT_BINARY]:
            self.run_check(plistlib.dumps({"ProductionOrigin": "https://personal.example.org"}, fmt=fmt), ok=True)

    def test_disallow_malformed_or_non_origin_values(self):
        for v in ["", 1, False, [], {}, "https://", "https://host", "http://other.example.org",
                  "https://127.0.0.1", "https://host.invalid", "https://foo.localhost", "https://localhost",
                  "https://p.example.org/", "https://p.example.org:443", "https://p.example.org?query",
                  "https://p.example.org#fragment", "https://a@p.example.org", "https://p.example.org.",
                  "https://p..example.org", " https://p.example.org", "https://HOST.example.org",
                  "https://p.example.org\n", "https://p.example.org/path"]:
            with self.subTest(value=v):
                self.run_check(plistlib.dumps({"ProductionOrigin": v}))

    def test_reject_shared_services_including_overridden_build_settings(self):
        for host in ["configured-sandbox.example.org", "configured-research.example.org",
                     "woundai-lite-native-sandbox-421209514056.asia-east1.run.app",
                     "woundai-lite-candidate-421209514056.asia-east1.run.app"]:
            with self.subTest(host=host):
                self.run_check(plistlib.dumps({"ProductionOrigin": "https://" + host}))

    def test_missing_broken_or_inconsistent_plist(self):
        for data in [None, b"not a plist", b"<plist>", plistlib.dumps({}), plistlib.dumps(["x"]),
                     plistlib.dumps({"ProductionOrigin": "https://personal.example.org", "extra": 123})]:
            with self.subTest(data=data):
                self.run_check(data)


if __name__ == "__main__":
    unittest.main()
