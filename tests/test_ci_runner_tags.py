"""The CI jobs must request a runner tag a live runner serves, and fetch tools built for it.

The fleet serves the classes native (Mac host) and linux (Tart VM); an unknown tag matches no runner
and the job sticks pending (stuck_pending_no_matching_runners). Tools the jobs download must be the arm64 builds for the job OS (darwin on native, linux on linux),
or they fail with an exec format error.
"""
import pathlib
import re
import unittest

CI = pathlib.Path(__file__).resolve().parent.parent / ".gitlab-ci.yml"
LIVE_TAGS = {"native", "linux", "native-protected"}


class RunnerTags(unittest.TestCase):
    def setUp(self):
        self.text = CI.read_text()

    def test_every_job_tag_is_served_by_a_live_runner(self):
        found = re.findall(r"^\s+tags:\s*\[([^\]]*)\]", self.text, re.M)
        self.assertGreaterEqual(len(found), 2, "expected chart-tests and chart-install to carry tags")
        for group in found:
            for tag in (t.strip() for t in group.split(",")):
                self.assertIn(tag, LIVE_TAGS)

    def test_downloaded_tools_are_arm64_builds(self):
        self.assertNotIn("amd64", self.text)
        self.assertNotIn("x86_64", self.text)


if __name__ == "__main__":
    unittest.main()
