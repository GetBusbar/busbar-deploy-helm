"""The CI jobs must request a runner tag a live runner serves, and fetch tools built for it.

The GitLab fleet is arm64 only (size-s-arm, size-m-arm, ...); a bare `size-s` tag matches no runner
and the job sticks pending (stuck_pending_no_matching_runners). Tools the jobs download must be the
linux-arm64 builds, or they fail with an exec format error on the arm runner.
"""
import pathlib
import re
import unittest

CI = pathlib.Path(__file__).resolve().parent.parent / ".gitlab-ci.yml"
LIVE_TAGS = {"arm", "size-s-arm", "size-m-arm", "size-8-arm", "size-l-arm", "on-demand-arm"}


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
