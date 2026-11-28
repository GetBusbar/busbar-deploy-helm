"""Keep real install proof available only as explicit commissioning work.

Normal push and merge-request pipelines run chart-tests alone. A web pipeline must
opt into chart-install; its real kind/install/health checks remain available.
"""
import pathlib
import re
import unittest

CI = pathlib.Path(__file__).resolve().parent.parent / ".gitlab-ci.yml"
ON_PREM_TAGS = {"native", "linux", "x86", "native-protected", "linux-protected", "x86-protected", "macos-protected"}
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

    def test_install_requires_explicit_web_commissioning(self):
        body = self.jobs["chart-install"]
        self.assertIn(
            '    - if: \'$CI_PIPELINE_SOURCE == "web" && $RUN_CHART_INSTALL == "true"\'',
            body,
        )
        self.assertRegex(body, r"(?m)^    - when: never\s*$")

    def test_real_install_proof_remains(self):
        body = self.jobs["chart-install"]
        for command in (
            'kind create cluster --name "$cluster" --wait 180s',
            'for fixture in default governance mutable; do',
            'helm install "$release" charts/busbar',
            '--wait --timeout 6m',
            'helm test "$release" --timeout 3m',
            'helm uninstall "$release" --wait',
        ):
            self.assertIn(command, body)

    def test_carried_jobs_say_why_in_a_comment(self):
        text = CI.read_text()
        for name in CARRIED:
            before = text.split("\n" + name + ":")[0].rsplit("\n\n", 1)[-1]
            self.assertIn("rc.1", before, name)

    def test_every_job_tag_is_in_the_class_set(self):
        for name, body in self.jobs.items():
            m = re.search(r"(?m)^  tags:\s*\[([^\]]*)\]", body)
            if not m:
                continue
            for tag in (t.strip() for t in m.group(1).split(",")):
                self.assertIn(tag, ON_PREM_TAGS, name)


if __name__ == "__main__":
    unittest.main()
