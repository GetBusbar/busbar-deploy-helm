//! Tests for the `bump-chart` binary: comparator, validation, appVersion/version bump, error paths.

use std::fs;
use std::process::Command;

struct Out {
    status: i32,
    stderr: String,
}

fn run(args: &[&str]) -> Out {
    let o = Command::new(env!("CARGO_BIN_EXE_bump-chart"))
        .args(args)
        .output()
        .expect("spawn bump-chart");
    Out {
        status: o.status.code().unwrap_or(-1),
        stderr: String::from_utf8_lossy(&o.stderr).into_owned(),
    }
}

fn status(args: &[&str]) -> i32 {
    run(args).status
}

/// Runs the bump against a Chart.yaml holding `content`; returns (output, file after the run).
fn run_file(name: &str, content: &str, candidate: &str) -> (Out, String) {
    let dir = std::env::temp_dir().join(format!("bump-chart-test-{}-{}", std::process::id(), name));
    fs::create_dir_all(&dir).expect("create temp dir");
    let path = dir.join("Chart.yaml");
    fs::write(&path, content).expect("write Chart.yaml");
    let out = run(&[path.to_str().expect("utf-8 path"), candidate]);
    let after = fs::read_to_string(&path).expect("read Chart.yaml");
    let _ = fs::remove_dir_all(&dir);
    (out, after)
}

// --- comparator and validation

#[test]
fn newer_rc_to_final() {
    assert_eq!(status(&["--is-newer", "1.6.0-rc.1", "1.6.0"]), 0);
}

#[test]
fn not_newer_final_to_rc() {
    assert_eq!(status(&["--is-newer", "1.6.0", "1.6.0-rc.1"]), 1);
}

#[test]
fn not_newer_equal() {
    assert_eq!(status(&["--is-newer", "1.6.0", "1.6.0"]), 1);
}

#[test]
fn not_newer_metadata_ignored() {
    assert_eq!(status(&["--is-newer", "1.6.0+one", "1.6.0+two"]), 1);
}

#[test]
fn not_newer_equal_rc() {
    assert_eq!(status(&["--is-newer", "1.6.0-rc.1", "1.6.0-rc.1"]), 1);
}

#[test]
fn validate_ok() {
    assert_eq!(status(&["--validate", "1.6.0"]), 0);
}

#[test]
fn validate_rejects_newline() {
    assert_eq!(status(&["--validate", "1.6.0\nact=yes"]), 2);
}

#[test]
fn malformed_candidate_v_prefix() {
    assert_eq!(status(&["--is-newer", "1.6.0", "v1.7.0"]), 2);
}

#[test]
fn malformed_current_v_prefix() {
    assert_eq!(status(&["--is-newer", "v1.6.0", "1.7.0"]), 2);
}

/// SemVer 2.0.0 section 11.4 precedence.
#[test]
fn semver_precedence_chain() {
    let chain = [
        "1.0.0-1",
        "1.0.0-alpha",
        "1.0.0-alpha.1",
        "1.0.0-alpha.beta",
        "1.0.0-beta",
        "1.0.0-beta.2",
        "1.0.0-beta.11",
        "1.0.0-rc",
        "1.0.0-rc.1",
        "1.0.0",
    ];
    for pair in chain.windows(2) {
        let (lo, hi) = (pair[0], pair[1]);
        assert_eq!(status(&["--is-newer", lo, hi]), 0, "{lo} < {hi}");
        assert_eq!(status(&["--is-newer", hi, lo]), 1, "{hi} > {lo}");
    }
}

#[test]
fn numeric_comparison_not_lexical() {
    assert_eq!(status(&["--is-newer", "1.9.0", "1.10.0"]), 0);
    assert_eq!(status(&["--is-newer", "1.10.0", "1.9.0"]), 1);
    assert_eq!(status(&["--is-newer", "9.0.0", "10.0.0"]), 0);
    assert_eq!(status(&["--is-newer", "1.6.0-rc.9", "1.6.0-rc.10"]), 0);
}

// --- bump

#[test]
fn release_advances() {
    let (out, after) = run_file(
        "release",
        "version: 0.3.0\nappVersion: \"1.6.0-rc.1\"\nannotations:\n  artifacthub.io/images: |\n    - name: busbar\n      image: getbusbar/busbar:1.6.0-rc.1\n",
        "1.6.0",
    );
    assert_eq!(out.status, 0);
    assert!(after.contains("appVersion: \"1.6.0\""), "{after}");
    assert!(after.contains("version: 0.3.1"), "{after}");
}

#[test]
fn rc_numbers_numeric() {
    let (out, after) = run_file(
        "rcnum",
        "version: 0.3.0\nappVersion: \"1.6.0-rc.9\"\nannotations:\n  artifacthub.io/images: |\n    - name: busbar\n      image: getbusbar/busbar:1.6.0-rc.9\n",
        "1.6.0-rc.10",
    );
    assert_eq!(out.status, 0);
    assert!(after.contains("appVersion: \"1.6.0-rc.10\""), "{after}");
}

#[test]
fn lower_or_equal_candidate_is_a_noop() {
    for (current, candidate) in [
        ("1.6.0", "1.6.0-rc.1"),
        ("1.6.0+one", "1.6.0+two"),
        ("1.6.1", "1.6.0"),
    ] {
        let before = format!("version: 0.3.0\nappVersion: \"{current}\"\n");
        let (out, after) = run_file("noop", &before, candidate);
        assert_eq!(out.status, 0, "{current} -> {candidate}");
        assert_eq!(after, before, "{current} -> {candidate}");
    }
}

#[cfg(target_os = "linux")]
#[test]
fn no_op_succeeds_when_stdout_cannot_be_written() {
    let dir = std::env::temp_dir().join(format!("bump-chart-full-{}", std::process::id()));
    fs::create_dir_all(&dir).expect("create temp dir");
    let path = dir.join("Chart.yaml");
    let before = "version: 0.3.0\nappVersion: \"1.6.0\"\n";
    fs::write(&path, before).expect("write Chart.yaml");
    let out = Command::new(env!("CARGO_BIN_EXE_bump-chart"))
        .arg(&path)
        .arg("1.6.0")
        .stdout(
            fs::OpenOptions::new()
                .write(true)
                .open("/dev/full")
                .expect("open /dev/full"),
        )
        .output()
        .expect("spawn bump-chart");
    let after = fs::read_to_string(&path).expect("read Chart.yaml");
    let _ = fs::remove_dir_all(&dir);
    assert!(
        out.status.success(),
        "{}",
        String::from_utf8_lossy(&out.stderr)
    );
    assert_eq!(after, before);
}

#[test]
fn artifacthub_image_rewritten() {
    let before = "version: 0.3.1\nappVersion: \"1.6.0\"\nannotations:\n  artifacthub.io/images: |\n    - name: busbar\n      image: getbusbar/busbar:1.6.0\n";
    let (out, after) = run_file("ahub", before, "1.6.1");
    assert_eq!(out.status, 0);
    assert!(after.contains("image: getbusbar/busbar:1.6.1\n"), "{after}");
    assert_eq!(out.stderr, "");
}

#[test]
fn artifacthub_missing_refused_without_writing() {
    let before = "version: 0.3.0\nappVersion: \"1.6.0\"\n";
    let (out, after) = run_file("ahubmissing", before, "1.6.1");
    assert_ne!(out.status, 0);
    assert_eq!(after, before);
    assert!(
        out.stderr.contains("artifacthub.io/images"),
        "{}",
        out.stderr
    );
}

#[test]
fn malformed_candidates_refused_and_not_written() {
    for cand in [
        "1.7.0garbage",
        "1.7.0\nmalicious: true",
        "01.7.0",
        "1.7.0-01",
    ] {
        let before = "version: 0.3.0\nappVersion: \"1.6.0\"\nannotations:\n  artifacthub.io/images: |\n    - name: busbar\n      image: getbusbar/busbar:1.6.0\n";
        let (out, after) = run_file("malformed", before, cand);
        assert_eq!(out.status, 2, "{cand:?}: stderr={}", out.stderr);
        assert_eq!(after, before, "{cand:?}");
    }
}

#[test]
fn newer_tags_must_follow_oci_grammar() {
    let before = "version: 0.3.0\nappVersion: \"1.6.0\"\nannotations:\n  artifacthub.io/images: |\n    - name: busbar\n      image: getbusbar/busbar:1.6.0\n";
    let oversized = format!("1.6.1-{}", "a".repeat(123));
    for candidate in ["1.6.1+build.7", oversized.as_str()] {
        let (out, after) = run_file("invalidtag", before, candidate);
        assert_ne!(out.status, 0, "{candidate}");
        assert!(out.stderr.contains("not a valid OCI image tag"));
        assert_eq!(after, before, "{candidate}");
    }
    let limit = format!("1.6.1-{}", "a".repeat(122));
    let (out, after) = run_file("taglimit", before, &limit);
    assert_eq!(out.status, 0);
    assert!(after.contains(&format!("appVersion: \"{limit}\"")));
}

#[test]
fn bump_preserves_crlf_and_the_unterminated_last_line() {
    let before = concat!(
        "version: 0.3.1\r\n",
        "appVersion: \"1.6.0\"\r\n",
        "annotations:\r\n",
        "  artifacthub.io/images: |\r\n",
        "    - name: busbar\r\n",
        "      image: getbusbar/busbar:1.6.0"
    );
    let (out, after) = run_file("crlf", before, "1.6.1");
    assert_eq!(out.status, 0);
    assert_eq!(out.stderr, "");
    let expected = before.replace("0.3.1", "0.3.2").replace("1.6.0", "1.6.1");
    assert_eq!(after, expected);
}

#[cfg(unix)]
#[test]
fn unix_paths_may_have_non_unicode_bytes_but_versions_may_not() {
    use std::ffi::OsString;
    use std::os::unix::ffi::OsStringExt;

    let invalid = OsString::from_vec(vec![0xff]);
    let dir = std::env::temp_dir().join(format!("bump-path-test-{}", std::process::id()));
    fs::create_dir_all(&dir).unwrap();
    let path = dir.join(&invalid);
    let before = "version: 0.3.0\nappVersion: \"1.6.0\"\nannotations:\n  artifacthub.io/images: |\n    - name: busbar\n      image: getbusbar/busbar:1.6.0\n";
    let created = fs::write(&path, before).is_ok();
    let malformed = Command::new(env!("CARGO_BIN_EXE_bump-chart"))
        .arg(&path)
        .arg(&invalid)
        .output()
        .unwrap();
    assert_eq!(malformed.status.code(), Some(2));
    assert!(String::from_utf8_lossy(&malformed.stderr).contains("valid Unicode"));
    if created {
        assert_eq!(fs::read_to_string(&path).unwrap(), before);
    }
    let valid = Command::new(env!("CARGO_BIN_EXE_bump-chart"))
        .arg(&path)
        .arg("1.6.1")
        .output()
        .unwrap();
    if created {
        assert!(valid.status.success());
        assert!(fs::read_to_string(&path).unwrap().contains("1.6.1"));
    } else {
        // APFS rejects non-UTF-8 filenames at the filesystem layer; bump-chart must
        // report the OS error with exit status 1 rather than panicking in arg parsing.
        assert_eq!(valid.status.code(), Some(1));
        assert!(!String::from_utf8_lossy(&valid.stderr).contains("panicked"));
    }
    fs::remove_dir_all(dir).unwrap();
}

#[test]
fn bump_waits_for_the_target_lock_before_reading() {
    use std::fs::File;
    use std::time::{Duration, Instant};

    let dir = std::env::temp_dir().join(format!("bump-lock-test-{}", std::process::id()));
    fs::create_dir(&dir).unwrap();
    let path = dir.join("Chart.yaml");
    fs::write(&path, "version: 0.3.0\nappVersion: \"1.6.0\"\n").unwrap();
    let lock = File::create(dir.join("Chart.yaml.bump-lock")).unwrap();
    lock.lock().unwrap();
    let marker = dir.join("lock-waiting");
    let mut waiting = Command::new(env!("CARGO_BIN_EXE_bump-chart"))
        .arg(&path)
        .arg("1.6.1")
        .env("BUMP_CHART_LOCK_WAIT_MARKER", &marker)
        .spawn()
        .unwrap();
    let deadline = Instant::now() + Duration::from_secs(10);
    while !marker.is_file() {
        let exited = waiting.try_wait().unwrap().is_some();
        if exited || Instant::now() >= deadline {
            if !exited {
                waiting.kill().unwrap();
                waiting.wait().unwrap();
            }
            fs::remove_dir_all(&dir).unwrap();
            panic!("bump-chart did not observe lock contention");
        }
        std::thread::sleep(Duration::from_millis(10));
    }
    // Simulate a newer invocation completing while it still holds the lock.
    let newer = "version: 0.3.1\nappVersion: \"1.6.2\"\n";
    fs::write(&path, newer).unwrap();
    drop(lock);
    let status = waiting.wait().unwrap();
    let after = fs::read_to_string(&path).unwrap();
    fs::remove_dir_all(dir).unwrap();
    assert!(status.success());
    assert_eq!(after, newer);
}

// --- error paths

#[test]
fn no_args_prints_usage() {
    let out = run(&[]);
    assert_eq!(out.status, 2);
    assert!(out.stderr.contains("usage: bump-chart"), "{}", out.stderr);
}

#[test]
fn four_args_prints_usage() {
    let out = run(&["a", "b", "c", "d"]);
    assert_eq!(out.status, 2);
    assert!(out.stderr.contains("usage: bump-chart"), "{}", out.stderr);
}

#[test]
fn is_newer_one_arg_prints_usage() {
    let out = run(&["--is-newer", "1.0.0"]);
    assert_eq!(out.status, 2);
    assert!(out.stderr.contains("usage: bump-chart"), "{}", out.stderr);
}

#[test]
fn oversized_numeric_is_refused_without_a_panic() {
    let nines = "9".repeat(5000);
    let big_patch = format!("1.6.{nines}");
    let big_pre = format!("1.6.0-{nines}");
    let cases: [Vec<&str>; 3] = [
        vec!["--is-newer", "1.6.0", big_patch.as_str()],
        vec!["--validate", big_patch.as_str()],
        vec!["--validate", big_pre.as_str()],
    ];
    for args in cases.iter() {
        let out = run(args);
        assert_eq!(out.status, 2);
        assert!(!out.stderr.contains("panicked"), "{}", out.stderr);
    }
}

#[test]
fn missing_version_line_refused() {
    let before = "appVersion: \"1.6.0\"\n";
    let (out, after) = run_file("noversion", before, "1.7.0");
    assert_ne!(out.status, 0);
    assert!(
        out.stderr
            .contains("could not find a semver 'version:' line"),
        "{}",
        out.stderr
    );
    assert_eq!(after, before);
}

#[test]
fn unquoted_app_version_refused() {
    let before = "version: 0.3.0\nappVersion: 1.6.0\n";
    let (out, after) = run_file("unquoted", before, "1.7.0");
    assert_ne!(out.status, 0);
    assert!(
        out.stderr.contains("could not find an 'appVersion:' line"),
        "{}",
        out.stderr
    );
    assert_eq!(after, before);
}

#[test]
fn only_the_top_level_version_is_bumped() {
    let before = "apiVersion: v2\nversion: 1.2.9\nappVersion: \"1.6.0\"\nannotations:\n  artifacthub.io/images: |\n    - name: busbar\n      image: getbusbar/busbar:1.6.0\ndependencies:\n  - name: x\n    version: 9.9.9\n";
    let (out, after) = run_file("toplevel", before, "1.7.0");
    assert_eq!(out.status, 0);
    assert!(after.contains("\nversion: 1.2.10\n"), "{after}");
    assert!(after.contains("    version: 9.9.9\n"), "{after}");
    assert!(after.contains("apiVersion: v2\n"), "{after}");
}
