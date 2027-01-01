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

const ON_PREM_TAGS: [&str; 3] = ["native", "linux", "x86"];
const LIVE_TAGS: [&str; 2] = ["native", "linux"];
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

fn mapping_key(key: &str) -> Option<&str> {
    let key = key.trim_end();
    for quote in ['"', '\''] {
        if let Some(name) = key.strip_prefix(quote) {
            return name
                .strip_suffix(quote)
                .filter(|name| !name.is_empty() && !name.contains([quote, '\\']));
        }
    }
    (!key.is_empty()
        && key
            .chars()
            .all(|c| c.is_ascii_alphanumeric() || matches!(c, '_' | '.' | '-')))
    .then_some(key)
}

fn job_field(line: &str) -> bool {
    let (key, _) = line.trim_start().split_once(':').unwrap_or_default();
    matches!(mapping_key(key), Some("script" | "trigger" | "extends"))
}

/// Read top-level blocks, reporting unsupported keys with job bodies.
fn jobs(text: &str) -> Result<Vec<(String, String)>, String> {
    let mut blocks = Vec::new();
    let mut header = "";
    let mut body = String::new();
    for line in text.lines() {
        if line.trim_start().starts_with('#') {
            continue;
        }
        if line.trim().is_empty() || line.starts_with([' ', '\t']) {
            body.push_str(line);
            body.push('\n');
        } else {
            blocks.push((header, std::mem::take(&mut body)));
            header = line;
        }
    }
    blocks.push((header, body));

    let mut out = Vec::new();
    for (header, body) in blocks {
        // A quoted key can contain a colon. Find the separator after its closing quote.
        let key_end = match header.chars().next() {
            Some(quote @ ('"' | '\'')) => header[1..].find(quote).map_or(0, |index| index + 2),
            _ => 0,
        };
        let (key, tail) = header[key_end..]
            .split_once(':')
            .map_or(("", ""), |(rest, tail)| {
                (&header[..key_end + rest.len()], tail)
            });
        let mut tail = tail.trim_start();
        if tail.starts_with('&') {
            tail = tail
                .split_once(char::is_whitespace)
                .map_or("", |(_, rest)| rest.trim_start());
        }
        if let Some(name) = mapping_key(key).filter(|_| tail.is_empty() || tail.starts_with('#')) {
            out.push((name.to_owned(), body));
        } else if body.lines().any(job_field)
            || tail
                .strip_prefix('{')
                .is_some_and(|fields| fields.split(',').any(job_field))
        {
            return Err(format!("unsupported CI job key: {header}"));
        }
    }
    Ok(out)
}

fn job_body(text: &str, name: &str) -> String {
    jobs(text)
        .unwrap()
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
        .map(|tag| tag.trim().trim_matches(['"', '\'']).to_owned())
        .collect())
}

fn validate_runner_tag_sets(text: &str, runners: &[&[&str]]) -> Result<(), String> {
    for (name, body) in jobs(text)? {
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
        for tag in &tags {
            if !runners.iter().any(|runner| runner.contains(&tag.as_str())) {
                return Err(format!("{name}: unknown runner tag {tag:?}"));
            }
        }
        if !runners
            .iter()
            .any(|runner| tags.iter().all(|tag| runner.contains(&tag.as_str())))
        {
            return Err(format!("{name}: no runner serves tag set {tags:?}"));
        }
    }
    Ok(())
}

fn validate_runner_tags(text: &str, allowed: &[&str]) -> Result<(), String> {
    let runners: Vec<[&str; 1]> = allowed.iter().map(|&tag| [tag]).collect();
    let slices: Vec<&[&str]> = runners.iter().map(|runner| runner.as_slice()).collect();
    validate_runner_tag_sets(text, &slices)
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
        "kind create cluster --name \"$cluster\" --kubeconfig \"$KUBECONFIG\" --wait 180s",
        "for fixture in default governance mutable; do",
        "helm install \"$release\" charts/busbar",
        "helm test \"$release\" --timeout 3m",
        "helm uninstall \"$release\" --wait",
    ] {
        assert!(body.contains(command), "{command}");
    }
    let ct = repo_file("ct.yaml");
    let timeout_seconds = |duration: &str| -> u64 {
        let duration = duration.trim_end_matches(';');
        let (value, multiplier) = match duration.strip_suffix('m') {
            Some(minutes) => (minutes, 60),
            None => (
                duration
                    .strip_suffix('s')
                    .expect("timeout in minutes or seconds"),
                1,
            ),
        };
        value.parse::<u64>().expect("numeric timeout") * multiplier
    };
    let install_timeout = body
        .lines()
        .find(|line| line.contains("helm install "))
        .and_then(|line| line.split_once("--wait --timeout "))
        .and_then(|(_, tail)| tail.split_whitespace().next())
        .map(timeout_seconds)
        .expect("install timeout");
    let ct_timeout = ct
        .lines()
        .find_map(|line| line.strip_prefix("helm-extra-args:"))
        .and_then(|args| {
            args.split_whitespace()
                .skip_while(|arg| *arg != "--timeout")
                .nth(1)
        })
        .map(timeout_seconds)
        .expect("chart-testing timeout");
    let values = repo_file("charts/busbar/values.yaml");
    let startup_probe = values
        .split_once("\nstartupProbe:\n")
        .expect("startupProbe defaults")
        .1;
    let probe_value = |key: &str| -> u64 {
        startup_probe
            .lines()
            .take_while(|line| line.starts_with(' '))
            .find_map(|line| {
                let (name, value) = line.trim().split_once(':')?;
                (name == key).then_some(value.trim())
            })
            .unwrap_or_else(|| panic!("missing startupProbe.{key}"))
            .parse()
            .unwrap_or_else(|_| panic!("non-numeric startupProbe.{key}"))
    };
    let budget =
        200 + 105 * probe_value("conditionalRecordsPlanes") + probe_value("extraBudgetSeconds");
    let period = probe_value("periodSeconds");
    let probe_window = (budget.div_ceil(period) + 1) * period;
    assert!(
        install_timeout >= 1020 && install_timeout > probe_window,
        "install timeout {install_timeout}s must be at least 1020s and exceed the startup probe window of {probe_window}s"
    );
    assert!(ct_timeout >= probe_window, "chart-testing timeout {ct_timeout}s must cover the startup probe window of {probe_window}s");
    assert_eq!(
        ct_timeout, install_timeout,
        "chart-testing and install timeouts must match"
    );
}

#[test]
fn protected_chart_publish_runs_the_publisher() {
    let body = job_body(&ci_text(), "chart-publish");
    let command = "- /bin/sh scripts/ci/publish_chart.sh";
    assert!(body.lines().any(|line| line.trim() == command));
}

#[cfg(unix)]
#[test]
fn install_harness_reports_test_and_cleanup_failures() {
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
cp "$FIXTURE_DIR/command" "$chart_tools/sleep"
chmod +x "$chart_tools/helm" "$chart_tools/sleep"
"#,
    )
    .unwrap();
    fs::write(
        dir.join("command"),
        r#"#!/bin/sh
command=${0##*/}
case "$command" in
  kind|helm|kubectl)
    printf '%s %s [KUBECONFIG=%s]\n' "$command" "$*" "${KUBECONFIG:-}" >> "$FIXTURE_DIR/calls" ;;
  *) printf '%s %s\n' "$command" "$*" >> "$FIXTURE_DIR/calls" ;;
esac
if [ "$command" = helm ] && [ "$1" = test ] && [ "$FAIL_HELM" = yes ]; then
  exit 7
fi
if [ "$command" = kind ] && [ "$1" = delete ]; then
  attempts=$(grep -c '^kind delete ' "$FIXTURE_DIR/calls")
  if [ "$attempts" -le "$FAIL_DELETIONS" ]; then
    echo "stub kind deletion failure" >&2
    exit 9
  fi
fi
exit 0
"#,
    )
    .unwrap();

    let kubeconfig = dir.join("bin/kubeconfig");
    let kubeconfig = kubeconfig.display();
    let kubeconfig_arg = format!("--kubeconfig {kubeconfig}");
    let kubeconfig_env = format!("[KUBECONFIG={kubeconfig}]");
    let create = format!(
        "kind create cluster --name chart-install-fixture {kubeconfig_arg} --wait 180s {kubeconfig_env}\n"
    );
    let delete = format!(
        "kind delete cluster --name chart-install-fixture {kubeconfig_arg} {kubeconfig_env}\n"
    );
    for (fail_helm, fail_deletions, status, attempts) in [
        ("yes", "0", 7, 1),
        ("no", "1", 0, 2),
        ("no", "3", 1, 3),
        ("yes", "3", 7, 3),
    ] {
        fs::write(dir.join("calls"), "").unwrap();
        let output = Command::new("sh")
            .arg(&harness)
            .env("FIXTURE_DIR", &dir)
            .env("CI_JOB_ID", "fixture")
            .env("KUBECONFIG", dir.join("shared-kubeconfig"))
            .env("FAIL_HELM", fail_helm)
            .env("FAIL_DELETIONS", fail_deletions)
            .output()
            .unwrap();
        let calls = fs::read_to_string(dir.join("calls")).unwrap();
        let stderr = String::from_utf8_lossy(&output.stderr);
        assert_eq!(output.status.code(), Some(status), "{output:?}");
        assert!(calls.contains(create.as_str()), "{calls}");
        assert_eq!(calls.matches(delete.as_str()).count(), attempts, "{calls}");
        for line in calls
            .lines()
            .filter(|line| line.starts_with("helm ") || line.starts_with("kubectl "))
        {
            assert!(line.ends_with(&kubeconfig_env), "{line}");
        }
        assert_eq!(calls.matches("sleep 2\n").count(), attempts - 1, "{calls}");
        assert!(!dir.join("bin").exists(), "tool directory remained");
        if attempts == 3 {
            assert!(
                stderr.contains("failed to delete kind cluster chart-install-fixture")
                    && stderr.contains("stub kind deletion failure"),
                "{stderr}"
            );
        }
        assert!(
            calls.contains("helm test t-default --timeout 3m"),
            "{calls}"
        );
        assert!(
            !calls.contains("--logs"),
            "helm test must not pass --logs: {calls}"
        );
        if fail_helm == "yes" {
            assert!(!calls.contains("helm uninstall"), "{calls}");
        } else {
            assert!(calls.contains("helm uninstall t-mutable --wait"), "{calls}");
        }
    }
    fs::remove_dir_all(dir).unwrap();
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
    let ci = "chart-publish:\n  tags:\n    - native\n  script: [publish]\n";
    assert_eq!(validate_runner_tags(ci, &LIVE_TAGS), Ok(()));
    assert_eq!(
        validate_runner_tags(&ci.replace("native", "native-protected"), &LIVE_TAGS),
        Err("chart-publish: unknown runner tag \"native-protected\"".into())
    );
}

#[test]
fn runner_tag_validation_checks_quoted_job_keys() {
    for key in [r#""extra-check""#, "'extra-check'"] {
        let ci =
            format!("{key}: # runnable job\n  tags:\n    - native-protcted\n  script: [test]\n");
        assert_eq!(
            validate_runner_tags(&ci, &LIVE_TAGS),
            Err("extra-check: unknown runner tag \"native-protcted\"".into())
        );
    }
}

#[test]
fn runner_tag_validation_rejects_unsupported_job_keys() {
    for field in ["script", "trigger", "extends"] {
        let ci = format!("extra check:\n  {field}: test\n");
        assert_eq!(
            validate_runner_tags(&ci, &LIVE_TAGS),
            Err("unsupported CI job key: extra check:".into())
        );
    }
    assert_eq!(
        validate_runner_tags("extra-check: {script: [test]}\n", &LIVE_TAGS),
        Err("unsupported CI job key: extra-check: {script: [test]}".into())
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
fn runner_tag_validation_rejects_retired_protected_tags() {
    for tag in [
        "native-protected",
        "linux-protected",
        "linux${BUSBAR_POOL_SUFFIX}",
    ] {
        let ci = format!("chart-install:\n  tags: [\"{tag}\"]\n  script: [test]\n");
        assert_eq!(
            validate_runner_tags(&ci, &LIVE_TAGS),
            Err(format!("chart-install: unknown runner tag {tag:?}"))
        );
    }
}

#[test]
fn runner_tag_validation_requires_single_runner_for_full_tag_set() {
    let ci = "job:\n  tags: [native, linux]\n  script: [test]\n";
    assert_eq!(
        validate_runner_tag_sets(ci, &[&["native"], &["linux"]]),
        Err("job: no runner serves tag set [\"native\", \"linux\"]".into())
    );
    assert_eq!(
        validate_runner_tag_sets(ci, &[&["native", "linux"]]),
        Ok(())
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

/// A branch with an open MR gets the MR pipeline only; dev and qa pushes (which the GitHub mirror keys on) run even
/// while a promotion MR from them is open, and a branch without an MR, tag, web and API pipelines keep running.
/// chart-tests carries rules so it runs in the MR pipeline too.
#[test]
fn workflow_runs_mr_pipelines_without_branch_duplicates() {
    let text = ci_text();
    assert!(
        text.contains(
            "    - if: '$CI_COMMIT_BRANCH == $CI_DEFAULT_BRANCH'\n    - if: '$CI_OPEN_MERGE_REQUESTS && $CI_PIPELINE_SOURCE == \"push\" && $CI_COMMIT_BRANCH !~ /^(dev|qa)$/'\n      when: never\n    - when: always\n"
        ),
        "workflow:rules must drop push pipelines on non-promotion branches with an open MR and keep every other source"
    );
    assert!(
        !text.contains("    - if: '$CI_OPEN_MERGE_REQUESTS && $CI_PIPELINE_SOURCE == \"push\"'\n"),
        "an open promotion MR must not suppress dev/qa push pipelines (the mirror runs only on them)"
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

/// The public mirror must not start until chart-tests has passed for the same commit or release tag.
#[test]
fn mirror_waits_for_chart_tests() {
    let body = job_body(&ci_text(), "mirror");
    assert!(body.contains("  needs: [\"chart-tests\"]\n"), "{body}");
    assert!(!body.contains("needs: []"), "{body}");
}

#[test]
fn mirror_matches_chart_v_release_tags() {
    let body = job_body(&ci_text(), "mirror");
    assert!(
        body.contains(
            "$CI_COMMIT_TAG =~ /^(v|chart-v)(0|[1-9][0-9]*)\\.(0|[1-9][0-9]*)\\.(0|[1-9][0-9]*)$/"
        ),
        "mirror must match final chart-vX.Y.Z tags so chart releases mirror to GitHub"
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
    let lines: Vec<&str> = text.lines().collect();
    for (needle, label) in [
        (
            "- if: '$CI_COMMIT_TAG && $CI_COMMIT_TAG !~ /^(v|chart-v)[0-9]/'",
            "non-release tags",
        ),
        (
            r#"- if: '$CI_PIPELINE_SOURCE == "push" && $CI_COMMIT_BRANCH && $CI_COMMIT_BRANCH !~ /^(dev|qa|main|train\/.+)$/' "#.trim_end(),
            "pushes to other branches",
        ),
    ] {
        let idx = lines
            .iter()
            .position(|line| line.contains(needle))
            .unwrap_or_else(|| panic!("workflow:rules lacks the never-guard for {label}"));
        let next = lines.get(idx + 1).map(|l| l.trim()).unwrap_or("");
        assert_eq!(
            next, "when: never",
            "workflow:rules guard for {label} must be followed immediately by `when: never`, got {next:?}"
        );
    }
}

#[test]
fn publish_and_mirror_use_absolute_bin_sh_and_cleanup_uses_volumes() {
    let text = ci_text();
    assert!(
        text.contains("- /bin/sh scripts/ci/publish_chart.sh"),
        "chart-publish must invoke /bin/sh scripts/ci/publish_chart.sh"
    );
    assert!(
        text.contains("- /bin/sh scripts/ci/mirror.sh"),
        "mirror must invoke /bin/sh scripts/ci/mirror.sh"
    );
    assert!(
        text.contains("docker rm -f -v"),
        "chart-install after_script cleanup must pass -v to docker rm"
    );
    let install = repo_file("scripts/ci/chart_install.sh");
    assert!(
        !install.contains("--logs"),
        "chart_install.sh must not pass --logs to helm test"
    );
}

#[test]
fn fetch_verified_enforces_checksum_on_local_fixture() {
    let tools = repo_file("scripts/ci/tools.sh");
    let helper_lines: String = tools
        .lines()
        .skip_while(|l| !l.starts_with("ci_sys_path="))
        .take_while(|l| !l.starts_with("fetch_verified \"https://"))
        .collect::<Vec<_>>()
        .join("\n");
    assert!(
        helper_lines.contains("fetch_verified()"),
        "failed to locate fetch_verified in tools.sh"
    );

    let tmp = std::env::temp_dir().join(format!("helm-fetch-verified-{}", std::process::id()));
    let _ = fs::remove_dir_all(&tmp);
    fs::create_dir_all(&tmp).unwrap();
    let fixture = tmp.join("payload.bin");
    fs::write(&fixture, b"verified-payload\n").unwrap();
    let dest_ok = tmp.join("out.ok");
    let dest_bad = tmp.join("out.bad");

    let script = format!(
        "set -eu\n{helper_lines}\n\
         url=\"file://{fix}\"\n\
         if command -v sha256sum >/dev/null 2>&1; then real=$(sha256sum \"{fix}\" | cut -d' ' -f1); else real=$(shasum -a 256 \"{fix}\" | cut -d' ' -f1); fi\n\
         fetch_verified \"$url\" \"$real\" \"{dok}\"\n\
         if fetch_verified \"$url\" \"0000000000000000000000000000000000000000000000000000000000000000\" \"{dbad}\" 2>/dev/null; then exit 1; fi\n",
        fix = fixture.display(),
        dok = dest_ok.display(),
        dbad = dest_bad.display(),
    );
    let out = std::process::Command::new("/bin/sh")
        .env("CI_JOB_ID", "fixture")
        .env("TMPDIR", &tmp)
        .arg("-c")
        .arg(&script)
        .output()
        .unwrap();
    let _ = fs::remove_dir_all(&tmp);
    assert!(
        out.status.success(),
        "stdout={} stderr={}",
        String::from_utf8_lossy(&out.stdout),
        String::from_utf8_lossy(&out.stderr)
    );
}
