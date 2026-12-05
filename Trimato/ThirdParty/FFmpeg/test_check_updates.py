import contextlib
import importlib.util
import io
from pathlib import Path
import subprocess
import unittest
from unittest.mock import patch

spec = importlib.util.spec_from_file_location("check_updates", Path(__file__).with_name("check-updates.py"))
checker = importlib.util.module_from_spec(spec)
spec.loader.exec_module(checker)

LISTING = '''<a href="ffmpeg-8.1.2.tar.xz">Old maintenance</a>
<a href="ffmpeg-8.1.4.tar.xz">Current maintenance</a>
<a href="ffmpeg-9.1.tar.xz">Current stable series</a>
<a href="ffmpeg-10.0-rc1.tar.xz">Release candidate</a>
<a href="ffmpeg-snapshot.tar.xz">Development snapshot</a>'''


class UpdateCheckTests(unittest.TestCase):
    def test_distinguishes_maintenance_and_stable(self):
        self.assertEqual(checker.latest_releases(LISTING, "8.1.2"), ("8.1.4", "9.1"))

    def test_versions_sort_numerically(self):
        html = LISTING + '<a href="ffmpeg-8.1.12.tar.xz">Later patch</a>'
        self.assertEqual(checker.latest_releases(html, "8.1.2"), ("8.1.12", "9.1"))

    def test_missing_series_and_error_pages_fail(self):
        for html in ('<h1>Service unavailable</h1>', '<a href="ffmpeg-9.1.tar.xz">New</a>'):
            with self.assertRaises(ValueError):
                checker.latest_releases(html, "8.1.4")

    def test_rejects_unrecognized_binary_versions(self):
        for output in ("ffmpeg version N-123-gabcdef", "ffprobe version 8.1.4"):
            with self.assertRaises(ValueError):
                checker.tool_version("ffmpeg", output)

    def run_check(self, pinned, response):
        output = io.StringIO()
        with patch.object(checker, "pinned_version", return_value=pinned), \
             patch.object(checker, "check_bundled"), \
             patch.object(checker.subprocess, "run", **response), \
             contextlib.redirect_stdout(output), contextlib.redirect_stderr(output):
            return checker.main([]), output.getvalue()

    def test_old_maintenance_blocks_preparation(self):
        code, output = self.run_check("8.1.2", {"return_value": subprocess.CompletedProcess([], 0, LISTING)})
        self.assertEqual(code, 2)
        self.assertIn("Maintenance update available", output)

    def test_new_series_reports_without_replacing_current_maintenance(self):
        code, output = self.run_check("8.1.4", {"return_value": subprocess.CompletedProcess([], 0, LISTING)})
        self.assertEqual(code, 0)
        self.assertIn("newer release series", output)

    def test_network_failure_is_not_reported_as_current(self):
        code, output = self.run_check("8.1.4", {"side_effect": subprocess.TimeoutExpired("curl", 30)})
        self.assertEqual(code, 1)
        self.assertIn("unverified", output)
        self.assertNotIn("up to date", output)

    def test_binary_mismatch_fails_before_network(self):
        with patch.object(checker, "pinned_version", return_value="8.1.4"), \
             patch.object(checker.subprocess, "run", return_value=subprocess.CompletedProcess([], 0, "ffmpeg version 8.1.2 Copyright")) as run, \
             contextlib.redirect_stdout(io.StringIO()), contextlib.redirect_stderr(io.StringIO()):
            self.assertEqual(checker.main([]), 1)
            self.assertEqual(run.call_count, 1)


if __name__ == "__main__":
    unittest.main()
