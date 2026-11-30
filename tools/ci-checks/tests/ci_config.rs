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

fn ci_text() -> String {
    let path = PathBuf::from(env!("CARGO_MANIFEST_DIR")).join("../../.gitlab-ci.yml");
    fs::read_to_string(&path).expect("read .gitlab-ci.yml")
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
        assert!(has_line(&body, "  when:", "manual"), "{name}");
        assert!(has_line(&body, "  allow_failure:", "true"), "{name}");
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
    let body = job_body(&ci_text(), "chart-install");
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
    let text = ci_text();
    assert!(!text.contains("amd64"));
    assert!(!text.contains("x86_64"));
}
