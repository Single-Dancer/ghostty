"""Exercise the real verification entrypoints with isolated fake Xcode tools."""
import json
import os
from pathlib import Path
import subprocess
import shutil
import tempfile
import time
import unittest

SCRIPTS = Path(__file__).resolve().parents[1]


class RetentionTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name).resolve()
        self.bin = self.root / "bin"
        self.bin.mkdir()
        self.e = self.root / "evidence"
        self.e.mkdir()
        work = self.root / "work"
        work.mkdir()
        (work / ".owner").write_text(str(self.root))
        (self.root / "build.zig.zon").touch()
        (self.root / "macos/GhosttyKit.xcframework").mkdir(parents=True)
        (self.root / "macos/GhosttyKit.xcframework/Info.plist").touch()
        (self.root / "macos/build.nu").touch()
        dev = Path("/Applications/Xcode.app/Contents/Developer")
        if not (dev / "usr/bin/xcodebuild").is_file():
            self.skipTest("Requires a full macOS Xcode installation for the system Python launcher")
        self.env = dict(os.environ, RUN=str(self.root), DEVELOPER_DIR=str(dev),
                        PATH=str(self.bin) + os.pathsep + os.environ["PATH"])
        self.tool("nu", """
import pathlib, sys, os
bundle = pathlib.Path(sys.argv[sys.argv.index('--result-bundle') + 1])
bundle.mkdir()
(bundle / 'raw-result').write_text('original')
print('test output')
sys.exit(1 if os.environ.get('FAKE_CASE') == 'build-failed' else 0)
""")
        self.tool("xcrun", """
import json, os, sys
if 'summary' in sys.argv:
    failed = os.environ.get('FAKE_CASE') == 'no-passing-tests'
    print(json.dumps(dict(passedTests=0 if failed else 1, totalTestCount=1, skippedTests=0,
                          result='Failed' if failed else 'Passed')))
else:
    print(json.dumps({'testNodes': [dict(nodeType='Test Case', nodeIdentifier='ExampleTests/example()',
                                        result='Passed')], 'devices': []}))
""")

    def tool(self, name, body):
        path = self.bin / name
        path.write_text("#!/usr/bin/env python3\n" + body)
        path.chmod(0o755)

    def run_tests(self, *args, case="pass"):
        result = subprocess.run([SCRIPTS / "macos-build", "test", "ExampleTests", *args],
                                cwd=self.root, env=dict(self.env, FAKE_CASE=case),
                                capture_output=True, text=True)
        dirs = list(self.e.iterdir())
        self.assertTrue(dirs, result.stderr)
        return result, dirs[0]

    def test_success_exports_evidence_and_removes_raw_bundle(self):
        result, d = self.run_tests()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(json.loads((d / "summary.json").read_text())["passedTests"], 1)
        self.assertEqual(json.loads((d / "tests.json").read_text())["testNodes"][0]["result"], "Passed")
        self.assertTrue((d / "verified.txt").is_file())
        self.assertIn("test output", (d / "xcode.log").read_text())
        self.assertFalse((d / "tests.xcresult").exists())

    def test_explicit_opt_in_preserves_raw_bundle(self):
        result, d = self.run_tests("--keep-result-bundle")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue((d / "tests.xcresult/raw-result").exists())
        self.assertTrue((d / "tests.json").exists())

    def test_xcode_failure_preserves_raw_bundle(self):
        result, d = self.run_tests(case="build-failed")
        self.assertNotEqual(result.returncode, 0)
        self.assertTrue((d / "tests.xcresult/raw-result").exists())
        self.assertFalse((d / "verified.txt").exists())

    def test_verification_failure_preserves_raw_bundle(self):
        result, d = self.run_tests(case="no-passing-tests")
        self.assertNotEqual(result.returncode, 0)
        self.assertTrue((d / "tests.xcresult/raw-result").exists())
        self.assertFalse((d / "verified.txt").exists())

    def test_prune_is_confined_to_the_active_run(self):
        temp = self.root / "system-temp"
        temp.mkdir()
        self.tool("getconf", f"print({str(temp)!r})")
        old, fresh, held, other, link = [temp / name for name in (
            "instrumentsABC123.ktrace", "instrumentsNEW123.ktrace",
            "instrumentsUSE123.ktrace", "other.ktrace", "instrumentsLNK123.ktrace")]
        for p in (old, fresh, held, other):
            p.write_text("trace")
        past = time.time() - 3 * 3600
        for p in (old, held, other):
            os.utime(p, (past, past))
        link.symlink_to(other)
        with held.open() as stream:
            start = subprocess.run([SCRIPTS / "session", "start"], cwd=self.root,
                                   env=self.env, capture_output=True, text=True, check=True)
            run = Path(start.stdout.strip())
            self.addCleanup(shutil.rmtree, run, ignore_errors=True)
            self.assertTrue(old.exists())
            self.assertTrue(fresh.exists())
            self.assertTrue(held.exists())
            self.assertTrue(other.exists())
            self.assertTrue(link.is_symlink())
            owned = run / "work" / old.name
            owned.write_text("owned")
            os.utime(owned, (past, past))
            symlink = owned.with_name(link.name)
            symlink.symlink_to(old)
            subprocess.run([SCRIPTS / "session", "prune"], cwd=self.root,
                           env=dict(self.env, RUN=str(run)), capture_output=True, check=True)
            self.assertTrue(old.exists())
            self.assertFalse(owned.exists())
            self.assertTrue(symlink.is_symlink())
            cleanup = subprocess.run([SCRIPTS / "session", "cleanup"], cwd=self.root,
                                     env=dict(self.env, RUN=str(run)), capture_output=True, text=True)
            self.assertEqual(cleanup.returncode, 0, cleanup.stderr)
            self.assertTrue(old.exists())
            self.assertTrue(held.exists())
            self.assertTrue((run / "evidence").is_dir())
            self.assertFalse((run / "work").exists())


if __name__ == "__main__":
    unittest.main()
