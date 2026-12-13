//! The CI configuration must keep real install proof available only as explicit commissioning work,
//! and every job must request a runner tag a live runner serves and fetch tools built for it.
//!
//! Normal push and merge-request pipelines run chart-tests alone. A web pipeline must opt into
//! chart-install; its real kind/install/health checks remain available.
//!
//! The fleet serves the classes native (Mac host) and linux (Tart VM); an unknown tag matches no
//! runner and the job sticks pending. Tools the jobs download must be the arm64 builds for the job
//! OS (darwin on native, linux on linux), or they fail with an exec format error.

use std::fs;
use std::path::PathBuf;

const ON_PREM_TAGS: [&str; 7] = [
    "native",
    "linux",
    "x86",
    "native-protected",
    "linux-protected",
    "x86-protected",
    "macos-protected",
];
const LIVE_TAGS: [&str; 3] = ["native", "linux", "native-protected"];
const CARRIED: [&str; 1] = ["chart-install"];

fn repo_file(rel: &str) -> String {
    let path = PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .join("../..")
        .join(rel);
    fs::read_to_string(&path).unwrap_or_else(|e| panic!("read {rel}: {e}"))
}

fn ci_text() -> String {
    repo_file(".gitlab-ci.yml")
}

/// Top-level `name:` blocks (a bare key with an indented body) as (name, body).
fn jobs(text: &str) -> Vec<(String, String)> {
    let mut out: Vec<(String, String)> = Vec::new();
    let mut cur: Option<(String, String)> = None;
    for line in text.lines() {
        let indented = line.starts_with(' ') || line.starts_with('\t') || line.trim().is_empty();
        if indented {
            if let Some((_, body)) = cur.as_mut() {
                body.push_str(line);
                body.push('\n');
            }
            continue;
        }
        if let Some(job) = cur.take() {
            out.push(job);
        }
        if let Some(name) = line.trim_end().strip_suffix(':') {
            let ok = !name.is_empty()
                && name
                    .chars()
                    .all(|c| c.is_ascii_alphanumeric() || c == '_' || c == '.' || c == '-');
            if ok {
                cur = Some((name.to_string(), String::new()));
            }
        }
    }
    if let Some(job) = cur.take() {
        out.push(job);
    }
    out
}

fn job_body(text: &str, name: &str) -> String {
    jobs(text)
        .into_iter()
        .find(|(n, _)| n == name)
        .map(|(_, b)| b)
        .unwrap_or_else(|| panic!("job {name} not found"))
}

/// The tags listed on a `tags: [a, b]` line, if the line is one.
fn tags_of(line: &str) -> Option<Vec<String>> {
    let rest = line.trim_start().strip_prefix("tags:")?;
    let rest = rest.trim_start().strip_prefix('[')?;
    let end = rest.find(']')?;
    Some(
        rest[..end]
            .split(',')
            .map(|t| {
                t.trim()
                    .trim_matches('"')
                    .replace("${BUSBAR_POOL_SUFFIX}", "")
                    .to_string()
            })
            .collect(),
    )
}

fn has_line(body: &str, key: &str, value: &str) -> bool {
    body.lines().any(|l| match l.strip_prefix(key) {
        Some(rest) => rest.trim() == value,
        None => false,
    })
}

#[test]
fn carried_jobs_are_manual_and_allow_failure() {
    let text = ci_text();
    for name in CARRIED {
        let body = job_body(&text, name);
        // GitLab silently ignores top-level `when:` when `rules:` is present; both must live inside the matching rule.
        assert!(!has_line(&body, "  when:", "manual"), "{name}");
        assert!(!has_line(&body, "  allow_failure:", "true"), "{name}");
        assert!(has_line(&body, "      when:", "manual"), "{name}");
        assert!(has_line(&body, "      allow_failure:", "true"), "{name}");
    }
}

#[test]
fn install_requires_explicit_web_commissioning() {
    let body = job_body(&ci_text(), "chart-install");
    assert!(
        body.contains(
            "    - if: '$CI_PIPELINE_SOURCE == \"web\" && $RUN_CHART_INSTALL == \"true\"'"
        ),
        "{body}"
    );
    assert!(
        body.lines().any(|l| l.trim_end() == "    - when: never"),
        "{body}"
    );
}

#[test]
fn real_install_proof_remains() {
    let job = job_body(&ci_text(), "chart-install");
    assert!(job.contains("- sh scripts/ci/chart_install.sh"), "{job}");
    let body = repo_file("scripts/ci/chart_install.sh");
    for command in [
        "kind create cluster --name \"$cluster\" --wait 180s",
        "for fixture in default governance mutable; do",
        "helm install \"$release\" charts/busbar",
        "--wait --timeout 6m",
        "helm test \"$release\" --timeout 3m",
        "helm uninstall \"$release\" --wait",
    ] {
        assert!(body.contains(command), "{command}");
    }
}

#[test]
fn protected_chart_publish_runs_the_publisher() {
    let body = job_body(&ci_text(), "chart-publish");
    let command = "- sh scripts/ci/publish_chart.sh";
    assert!(body.lines().any(|line| line.trim() == command));
}

#[cfg(unix)]
#[test]
fn failed_helm_health_check_fails_the_install_harness() {
    use std::process::Command;

    let dir = std::env::temp_dir().join(format!("chart-install-test-{}", std::process::id()));
    fs::create_dir_all(&dir).unwrap();
    let harness = dir.join("chart_install.sh");
    fs::write(&harness, repo_file("scripts/ci/chart_install.sh")).unwrap();
    fs::write(
        dir.join("tools.sh"),
        r#"chart_tools="$FIXTURE_DIR/bin"
mkdir "$chart_tools"
fetch_verified() { cp "$FIXTURE_DIR/command" "$3"; }
cp "$FIXTURE_DIR/command" "$chart_tools/helm"
chmod +x "$chart_tools/helm"
"#,
    )
    .unwrap();
    fs::write(
        dir.join("command"),
        r#"#!/bin/sh
command=${0##*/}
printf '%s %s\n' "$command" "$*" >> "$FIXTURE_DIR/calls"
if [ "$command" = helm ] && [ "$1" = test ]; then
  exit 7
fi
exit 0
"#,
    )
    .unwrap();

    let output = Command::new("sh")
        .arg(harness)
        .env("FIXTURE_DIR", &dir)
        .env("CI_JOB_ID", "fixture")
        .output()
        .unwrap();
    let calls = fs::read_to_string(dir.join("calls")).unwrap();
    fs::remove_dir_all(dir).unwrap();
    assert_eq!(output.status.code(), Some(1), "{output:?}");
    for expected in [
        "helm test t-default --timeout 3m",
        "kubectl logs t-default-busbar-test-connection",
        "kind delete cluster --name chart-install-fixture",
    ] {
        assert!(calls.contains(expected), "{calls}");
    }
    assert!(!calls.contains("helm uninstall"), "{calls}");
}

#[test]
fn carried_jobs_say_why_in_a_comment() {
    let text = ci_text();
    for name in CARRIED {
        let before = text
            .split(format!("\n{name}:").as_str())
            .next()
            .unwrap_or("");
        let paragraph = before.rsplit("\n\n").next().unwrap_or("");
        assert!(paragraph.contains("rc.1"), "{name}");
    }
}

#[test]
fn every_job_tag_is_in_the_class_set() {
    let text = ci_text();
    for (name, body) in jobs(&text) {
        for line in body.lines() {
            if !line.starts_with("  tags:") {
                continue;
            }
            for tag in tags_of(line).unwrap_or_default() {
                assert!(ON_PREM_TAGS.contains(&tag.as_str()), "{name}: {tag}");
            }
        }
    }
}

#[test]
fn every_job_tag_is_served_by_a_live_runner() {
    let text = ci_text();
    let mut groups = 0;
    for line in text.lines() {
        if !(line.starts_with(' ') || line.starts_with('\t')) {
            continue;
        }
        if let Some(tags) = tags_of(line) {
            groups += 1;
            for tag in tags {
                assert!(LIVE_TAGS.contains(&tag.as_str()), "{tag}");
            }
        }
    }
    assert!(
        groups >= 2,
        "expected chart-tests and chart-install to carry tags"
    );
}

#[test]
fn downloaded_tools_are_arm64_builds() {
    for rel in [
        ".gitlab-ci.yml",
        "scripts/ci/tools.sh",
        "scripts/ci/chart_install.sh",
    ] {
        let text = repo_file(rel);
        assert!(!text.contains("amd64"), "{rel}");
        assert!(!text.contains("x86_64"), "{rel}");
    }
}

/// A branch with an open MR gets the MR pipeline only; dev, a branch without one, tag, web and API pipelines keep
/// running. chart-tests carries rules so it runs in the MR pipeline too.
#[test]
fn workflow_runs_mr_pipelines_without_branch_duplicates() {
    let text = ci_text();
    assert!(
        text.contains(
            "    - if: '$CI_COMMIT_BRANCH == $CI_DEFAULT_BRANCH'\n    - if: '$CI_OPEN_MERGE_REQUESTS && $CI_PIPELINE_SOURCE == \"push\"'\n      when: never\n    - when: always\n"
        ),
        "workflow:rules must drop push pipelines on branches with an open MR and keep every other source"
    );
    let body = job_body(&text, "chart-tests");
    assert!(
        body.contains("  rules:\n    - when: on_success\n"),
        "{body}"
    );
}

/// Two chart tags pushed close together publish one at a time instead of racing on the index.
#[test]
fn chart_publish_is_serialized() {
    let body = job_body(&ci_text(), "chart-publish");
    assert!(
        has_line(&body, "  resource_group:", "chart-publish"),
        "{body}"
    );
}

/// chart-tests runs on the Mac host: no Linux cgroup telemetry that can only ever print nothing.
#[test]
fn no_linux_cgroup_telemetry() {
    assert!(!ci_text().contains("/sys/fs/cgroup"));
}

/// Downloads and checksums live in scripts/ci/tools.sh (one fetch_verified helper), not inline in the YAML, and the
/// helper checks with the tool each OS has (shasum on the Mac host, sha256sum on Linux).
#[test]
fn downloads_and_checksums_live_in_the_tools_script() {
    let text = ci_text();
    for inline in ["curl ", "shasum", "sha256sum", "fetch https://"] {
        assert!(
            !text.contains(inline),
            "inline {inline:?} in .gitlab-ci.yml"
        );
    }
    let tools = repo_file("scripts/ci/tools.sh");
    assert!(tools.contains("fetch_verified()"), "{tools}");
    assert!(tools.contains("shasum -a 256 -c -"), "{tools}");
    assert!(tools.contains("sha256sum -c -"), "{tools}");
    let install = repo_file("scripts/ci/chart_install.sh");
    assert!(!install.contains("sha256sum --check"), "{install}");
    assert!(install.contains("fetch_verified "), "{install}");
}

/// Owner directive #50: CI runs only when expected. Only v* (and chart-v*, which chart-publish keys on) release
/// tags, and branch pushes only on dev, qa, main and the merge train; archive/* tags, other tags and
/// feature-branch pushes get no pipeline.
#[test]
fn workflow_runs_only_when_expected() {
    let text = ci_text();
    assert!(
        text.contains("- if: '$CI_COMMIT_TAG && $CI_COMMIT_TAG !~ /^(v|chart-v)[0-9]/'"),
        "workflow:rules lacks the never-guard for non-release tags"
    );
    assert!(
        text.contains(
            r#"- if: '$CI_PIPELINE_SOURCE == "push" && $CI_COMMIT_BRANCH && $CI_COMMIT_BRANCH !~ /^(dev|qa|main|train\/.+)$/'"#
        ),
        "workflow:rules lacks the never-guard for pushes to other branches"
    );
}
