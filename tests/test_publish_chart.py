"""The chart publish path: a protected, final-only tag packages the chart into the Pages repository.

The job only exists for a protected chart-vX.Y.Z tag, and scripts/ci/publish_chart.sh refuses everything
else itself (the job rule is not the only guard). The end-to-end case runs the real script against a
local bare repository standing in for the GitLab remote.
"""
import os
import pathlib
import re
import shutil
import subprocess
import tempfile
import unittest

ROOT = pathlib.Path(__file__).resolve().parent.parent
CI = (ROOT / ".gitlab-ci.yml").read_text()
SCRIPT = ROOT / "scripts" / "ci" / "publish_chart.sh"
VERSION = re.search(r"(?m)^version:\s*(\S+)", (ROOT / "charts/busbar/Chart.yaml").read_text()).group(1)


def job(name):
    m = re.search(r"(?ms)^" + re.escape(name) + r":\s*\n((?:[ \t]+.*\n|[ \t]*\n)+)", CI)
    return m.group(1) if m else ""


def git(repo, *args, env=None):
    subprocess.run(["git", "-C", str(repo), *args], check=True, capture_output=True, env=env)


class CiShape(unittest.TestCase):
    def test_chart_tests_lint_and_template_every_fixture(self):
        body = job("chart-tests")
        self.assertIn("helm lint", body)
        self.assertIn("helm template", body)
        self.assertIn("charts/busbar/ci/*-values.yaml", body)

    def test_publish_job_is_protected_tag_only(self):
        body = job("chart-publish")
        self.assertTrue(body, "chart-publish job missing")
        self.assertIn("$CI_COMMIT_REF_PROTECTED == \"true\"", body)
        self.assertIn("$CI_COMMIT_TAG =~ /^chart-v", body)
        self.assertRegex(body, r"(?m)^    - when: never\s*$")
        self.assertRegex(body, r"(?m)^  tags:\s*\[native-protected\]")
        self.assertIn("scripts/ci/publish_chart.sh", body)

    def test_no_other_job_publishes(self):
        for name in ("chart-tests", "chart-install"):
            self.assertNotIn("publish_chart.sh", job(name))


class Refusals(unittest.TestCase):
    def run_script(self, **env):
        base = {"PATH": os.environ["PATH"], "HOME": os.environ.get("HOME", "/")}
        base.update(env)
        return subprocess.run(["sh", str(SCRIPT)], cwd=ROOT, env=base, capture_output=True, text=True)

    def test_refuses_unprotected_ref(self):
        r = self.run_script(CI_COMMIT_TAG=f"chart-v{VERSION}", CI_COMMIT_REF_PROTECTED="false")
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("protected", r.stderr)

    def test_refuses_branch_pipeline(self):
        r = self.run_script(CI_COMMIT_REF_PROTECTED="true")
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("tag", r.stderr)

    def test_refuses_malformed_tag(self):
        for tag in ("v1.6.0", f"chart-v0{VERSION}", f"chart-v{VERSION}-rc.1", "chart-v1.2"):
            r = self.run_script(CI_COMMIT_TAG=tag, CI_COMMIT_REF_PROTECTED="true")
            self.assertNotEqual(r.returncode, 0, tag)
            self.assertIn("chart-vX.Y.Z", r.stderr, tag)

    def test_refuses_tag_that_disagrees_with_chart_version(self):
        r = self.run_script(CI_COMMIT_TAG="chart-v9.9.9", CI_COMMIT_REF_PROTECTED="true")
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("Chart.yaml", r.stderr)


@unittest.skipUnless(shutil.which("helm"), "helm is on PATH in chart-tests")
class EndToEnd(unittest.TestCase):
    def setUp(self):
        self.tmp = pathlib.Path(tempfile.mkdtemp(prefix="publish-chart-"))
        self.addCleanup(shutil.rmtree, self.tmp, ignore_errors=True)
        self.env = {
            "PATH": os.environ["PATH"],
            "HOME": str(self.tmp),
            "GIT_AUTHOR_NAME": "t", "GIT_AUTHOR_EMAIL": "t@example.invalid",
            "GIT_COMMITTER_NAME": "t", "GIT_COMMITTER_EMAIL": "t@example.invalid",
        }
        self.remote = self.tmp / "remote.git"
        self.work = self.tmp / "work"
        subprocess.run(["git", "init", "-q", "--bare", "-b", "main", str(self.remote)], check=True, env=self.env)
        self.work.mkdir()
        git(self.work, "init", "-q", "-b", "main", env=self.env)
        shutil.copytree(ROOT / "charts", self.work / "charts", ignore=shutil.ignore_patterns("tests"))
        (self.work / "docs").mkdir()
        shutil.copy(ROOT / "docs" / "index.yaml", self.work / "docs" / "index.yaml")
        (self.work / "scripts" / "ci").mkdir(parents=True)
        shutil.copy(SCRIPT, self.work / "scripts" / "ci" / "publish_chart.sh")
        git(self.work, "add", "-A", env=self.env)
        git(self.work, "commit", "-q", "-m", "release", env=self.env)
        git(self.work, "remote", "add", "origin", str(self.remote), env=self.env)
        git(self.work, "push", "-q", "origin", "main", env=self.env)
        git(self.work, "push", "-q", "origin", "main:dev", env=self.env)
        git(self.work, "tag", f"chart-v{VERSION}", env=self.env)
        git(self.work, "checkout", "-q", "--detach", f"chart-v{VERSION}", env=self.env)

    def publish(self, **extra):
        env = dict(self.env, CI_COMMIT_TAG=f"chart-v{VERSION}", CI_COMMIT_REF_PROTECTED="true")
        env.update(extra)
        return subprocess.run(["sh", "scripts/ci/publish_chart.sh"], cwd=self.work, env=env,
                              capture_output=True, text=True)

    def dev_file(self, path):
        return subprocess.run(["git", "-C", str(self.remote), "show", f"dev:{path}"], capture_output=True,
                              text=True, env=self.env)

    def test_publishes_package_and_merged_index_to_dev_only(self):
        r = self.publish()
        self.assertEqual(r.returncode, 0, r.stderr)
        self.assertEqual(self.dev_file(f"docs/busbar-{VERSION}.tgz").returncode, 0)
        index = self.dev_file("docs/index.yaml").stdout
        self.assertIn(f"https://getbusbar.github.io/busbar-deploy-helm/busbar-{VERSION}.tgz", index)
        self.assertIn("version: 0.2.10", index)  # earlier releases are kept
        main_tree = subprocess.run(["git", "-C", str(self.remote), "ls-tree", "-r", "--name-only", "main"],
                                   capture_output=True, text=True, env=self.env).stdout
        self.assertNotIn(".tgz", main_tree)

    def test_refuses_to_republish_a_version(self):
        self.assertEqual(self.publish().returncode, 0)
        r = self.publish()
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("already published", r.stderr)

    def test_refuses_a_tag_not_on_main(self):
        (self.work / "extra").write_text("x")
        git(self.work, "add", "-A", env=self.env)
        git(self.work, "commit", "-q", "-m", "off main", env=self.env)
        git(self.work, "tag", "-f", f"chart-v{VERSION}", env=self.env)
        r = self.publish()
        self.assertNotEqual(r.returncode, 0)
        self.assertIn("main", r.stderr)


if __name__ == "__main__":
    unittest.main()
