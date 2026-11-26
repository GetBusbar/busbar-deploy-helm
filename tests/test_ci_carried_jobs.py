"""Jobs that cannot leave GCP are carried to rc.1 and must never block or hang a pipeline.

chart-install needs a real kubelet (kind needs privileged Docker), so it keeps the GCP-only
size-s-arm tag. Once the GCP runners are paused it would sit pending forever, so it is
`when: manual` + `allow_failure: true`. Every job (carried ones too, so a manual click lands on hardware) names only a tag of the six-tag on-prem set.
"""
import pathlib
import re
import unittest

CI = pathlib.Path(__file__).resolve().parent.parent / ".gitlab-ci.yml"
ON_PREM_TAGS = {"arm", "x86", "arm-protected", "x86-protected", "macos-protected", "any"}
CARRIED = {"chart-install"}


def jobs(text):
    out = {}
    for m in re.finditer(r"^([A-Za-z0-9_.-]+):\s*\n((?:[ \t]+.*\n|[ \t]*\n)+)", text, re.M):
        out[m.group(1)] = m.group(2)
    return out


class CarriedJobs(unittest.TestCase):
    def setUp(self):
        self.jobs = jobs(CI.read_text())

    def test_carried_jobs_are_manual_and_allow_failure(self):
        for name in CARRIED:
            body = self.jobs[name]
            self.assertRegex(body, r"(?m)^  when:\s*manual\s*$", name)
            self.assertRegex(body, r"(?m)^  allow_failure:\s*true\s*$", name)

    def test_carried_jobs_say_why_in_a_comment(self):
        text = CI.read_text()
        for name in CARRIED:
            before = text.split("\n" + name + ":")[0].rsplit("\n\n", 1)[-1]
            self.assertIn("rc.1", before, name)

    def test_every_job_tag_is_in_the_six_tag_set(self):
        for name, body in self.jobs.items():
            m = re.search(r"(?m)^  tags:\s*\[([^\]]*)\]", body)
            if not m:
                continue
            for tag in (t.strip() for t in m.group(1).split(",")):
                self.assertIn(tag, ON_PREM_TAGS, name)


if __name__ == "__main__":
    unittest.main()
