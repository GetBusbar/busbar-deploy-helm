//! Golden equivalence: for real bump commits recorded in git history (written by the original
//! Python `scripts/ci/bump_chart.py`), the Rust `bump-chart` must turn the parent's Chart.yaml
//! into byte-identical committed output.
//!
//! Fixtures: tests/golden/<commit>/{before.Chart.yaml,after.Chart.yaml,candidate}, where
//! before/after are charts/busbar/Chart.yaml at <commit>^ and <commit>, and candidate is the
//! appVersion of the after file. Only commits whose Chart.yaml diff is exactly the version,
//! appVersion and artifacthub image lines are used.

use std::fs;
use std::path::PathBuf;
use std::process::Command;

const COMMITS: &[&str] = &[
    "d7f737b", "3dde3be", "28b540f", "db1c13b", "ed8e778", "9d1f797",
];

fn bin(args: &[&str]) -> i32 {
    Command::new(env!("CARGO_BIN_EXE_bump-chart"))
        .args(args)
        .output()
        .expect("spawn bump-chart")
        .status
        .code()
        .unwrap_or(-1)
}

fn dir(commit: &str) -> PathBuf {
    PathBuf::from(env!("CARGO_MANIFEST_DIR"))
        .join("tests")
        .join("golden")
        .join(commit)
}

fn app_version(chart: &str) -> String {
    chart
        .lines()
        .find_map(|l| l.strip_prefix("appVersion: \""))
        .and_then(|l| l.strip_suffix('"'))
        .expect("appVersion line")
        .to_string()
}

#[test]
fn rust_output_is_byte_identical_to_recorded_python_output() {
    for commit in COMMITS {
        let d = dir(commit);
        let before = fs::read(d.join("before.Chart.yaml")).unwrap();
        let after = fs::read(d.join("after.Chart.yaml")).unwrap();
        let candidate = fs::read_to_string(d.join("candidate")).unwrap();

        let work = std::env::temp_dir().join(format!("golden-{}-{}", std::process::id(), commit));
        fs::create_dir_all(&work).unwrap();
        let path = work.join("Chart.yaml");
        fs::write(&path, &before).unwrap();
        let code = bin(&[path.to_str().unwrap(), candidate.trim()]);
        let got = fs::read(&path).unwrap();
        let _ = fs::remove_dir_all(&work);

        assert_eq!(code, 0, "{commit}: bump-chart exit status");
        assert_eq!(
            String::from_utf8_lossy(&got),
            String::from_utf8_lossy(&after),
            "{commit}: output differs from recorded Python output"
        );
    }
}

#[test]
fn verdicts_match_history() {
    for commit in COMMITS {
        let d = dir(commit);
        let before = fs::read_to_string(d.join("before.Chart.yaml")).unwrap();
        let after = fs::read_to_string(d.join("after.Chart.yaml")).unwrap();
        let candidate = fs::read_to_string(d.join("candidate")).unwrap();
        let candidate = candidate.trim();
        assert_eq!(
            candidate,
            app_version(&after),
            "{commit}: fixture candidate"
        );
        let current = app_version(&before);

        // The bump was published, so the candidate was valid and newer than the previous appVersion.
        assert_eq!(bin(&["--validate", candidate]), 0, "{commit}: --validate");
        assert_eq!(
            bin(&["--validate", &current]),
            0,
            "{commit}: --validate current"
        );
        assert_eq!(
            bin(&["--is-newer", &current, candidate]),
            0,
            "{commit}: --is-newer"
        );
        // The reverse and equal comparisons are not newer.
        assert_eq!(
            bin(&["--is-newer", candidate, &current]),
            1,
            "{commit}: reverse"
        );
        assert_eq!(
            bin(&["--is-newer", candidate, candidate]),
            1,
            "{commit}: equal"
        );
    }
}
