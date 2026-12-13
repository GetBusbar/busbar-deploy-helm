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

/// Read job-local tags from a flow list or a block list.
fn tags_of(body: &str) -> Result<Vec<String>, &'static str> {
    let mut lines = body.lines().filter_map(|line| {
        let content = line.split('#').next()?.trim_end();
        let trimmed = content.trim_start();
        (!trimmed.is_empty()).then_some((content.len() - trimmed.len(), trimmed))
    });
    let indent = lines.clone().map(|(indent, _)| indent).min().unwrap_or(0);
    let rest = lines
        .by_ref()
        .filter(|&(depth, _)| depth == indent)
        .find_map(|(_, line)| line.strip_prefix("tags:").map(str::trim))
        .ok_or("missing tags")?;
    let tags: Vec<&str> = if rest.is_empty() {
        lines
            .take_while(|&(depth, line)| depth > indent || line.starts_with("- "))
            .map(|(_, line)| line.strip_prefix("- ").ok_or("invalid tags block list"))
            .collect::<Result<_, _>>()?
    } else {
        let list = rest
            .strip_prefix('[')
            .and_then(|rest| rest.strip_suffix(']'))
            .ok_or("unsupported tags syntax")?;
        list.split_terminator(',').collect()
    };
    if tags.is_empty() {
        return Err("expected at least one runner tag");
    }
    Ok(tags
        .into_iter()
        .map(|tag| {
            tag.trim()
                .trim_matches(['"', '\''])
                .replace("${BUSBAR_POOL_SUFFIX}", "")
        })
        .collect())
}

fn validate_runner_tags(text: &str, allowed: &[&str]) -> Result<(), String> {
    for (name, body) in jobs(text) {
        if name.starts_with('.')
            || [
                "default",
                "include",
                "stages",
                "variables",
                "workflow",
                "spec",
                "image",
                "services",
                "before_script",
                "after_script",
                "cache",
            ]
            .contains(&name.as_str())
        {
            continue;
        }
        let tags = tags_of(&body).map_err(|error| format!("{name}: {error}"))?;
        for tag in tags {
            if !allowed.contains(&tag.as_str()) {
                return Err(format!("{name}: unknown runner tag {tag:?}"));
            }
        }
    }
    Ok(())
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
    validate_runner_tags(&ci_text(), &ON_PREM_TAGS).unwrap();
}

#[test]
fn every_job_tag_is_served_by_a_live_runner() {
    validate_runner_tags(&ci_text(), &LIVE_TAGS).unwrap();
}

#[test]
fn runner_tag_validation_checks_block_lists() {
    let ci = "chart-publish:\n  tags:\n    - native-protected\n  script: [publish]\n";
    assert_eq!(validate_runner_tags(ci, &LIVE_TAGS), Ok(()));
    assert_eq!(
        validate_runner_tags(
            &ci.replace("native-protected", "native-protcted"),
            &LIVE_TAGS
        ),
        Err("chart-publish: unknown runner tag \"native-protcted\"".into())
    );
}

#[test]
fn runner_tag_validation_requires_tags_for_every_job() {
    let ci = "first:\n  tags: [native]\n  script: [test]\nsecond:\n  script: [publish]\n";
    assert_eq!(
        validate_runner_tags(ci, &LIVE_TAGS),
        Err("second: missing tags".into())
    );
    assert_eq!(
        validate_runner_tags("job:\n  tags: []\n  script: [test]\n", &LIVE_TAGS),
        Err("job: expected at least one runner tag".into())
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
