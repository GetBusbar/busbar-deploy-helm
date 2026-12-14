//! bump-chart <Chart.yaml> <candidate-app-version>
//! bump-chart --validate <version>             exit 0 if SemVer, 2 if not
//! bump-chart --is-newer <current> <candidate>  exit 0 if newer, 1 if not, 2 if malformed
//!
//! Sets `appVersion` to <candidate-app-version> and bumps the chart's own semver
//! `version` (Helm requires a chart version bump whenever chart content
//! changes - here, the rendered appVersion changed) - but ONLY moves appVersion
//! FORWARD. GetBusbar/busbar's latest tagged GitHub Release can legitimately
//! trail the chart's appVersion (e.g. a maintainer deliberately bumped ahead of
//! an in-progress release, as with the 1.5.0 config-redesign chart update that
//! shipped before busbar 1.5.0 itself tagged); a lower-or-equal candidate is a
//! no-op here rather than a downgrade, so release automation can never silently
//! revert an intentional look-ahead bump. Patch+1 on `version` so a routine
//! upstream release doesn't force a manual choice between major/minor/patch; a
//! maintainer doing a deliberate breaking chart change still bumps `version` by
//! hand; this tool always advances the patch component of whatever version
//! is on disk when appVersion moves forward.

use std::ffi::OsStr;
use std::fs::OpenOptions;
use std::io::Write;
use std::path::{Path, PathBuf};
use std::process;

/// Exit status for malformed input, distinct from --is-newer's "not newer" (1).
const MALFORMED: i32 = 2;
/// Numeric parts longer than this are refused (the bound CPython 3.11+ puts on int-from-string).
const MAX_DIGITS: usize = 4300;

const USAGE: &str = "usage: bump-chart <Chart.yaml> <version> | --validate <version> | --is-newer <current> <candidate>";

fn die(message: &str) -> ! {
    eprintln!("{message}");
    process::exit(MALFORMED);
}

fn fail(message: &str) -> ! {
    eprintln!("{message}");
    process::exit(1);
}

/// A numeric identifier with no leading zeros, ordered by magnitude (length, then digits).
#[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord)]
struct Num(usize, String);

#[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord)]
enum Ident {
    Numeric(Num),
    Alpha(String),
}

/// Field order is the SemVer precedence order: core, then release (1) above prerelease (0), then
/// the prerelease identifiers.
#[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord)]
struct Version {
    core: [Num; 3],
    release: u8,
    pre: Vec<Ident>,
}

fn is_ident_char(c: char) -> bool {
    c.is_ascii_alphanumeric() || c == '-'
}

fn is_dotted_idents(s: &str) -> bool {
    s.split('.')
        .all(|p| !p.is_empty() && p.chars().all(is_ident_char))
}

fn number(digits: &str, s: &str) -> Num {
    if digits.len() > MAX_DIGITS {
        let head: String = s.chars().take(40).collect();
        die(&format!(
            "not a semantic version (numeric part too long): {head:?}..."
        ));
    }
    Num(digits.len(), digits.to_string())
}

fn bad(s: &str) -> ! {
    die(&format!("not a semantic version: {s:?}"))
}

fn parse_semver(s: &str) -> Version {
    // Build metadata (after the first '+') is validated and ignored.
    let (main, build) = match s.find('+') {
        Some(i) => (&s[..i], Some(&s[i + 1..])),
        None => (s, None),
    };
    if let Some(b) = build {
        if !is_dotted_idents(b) {
            bad(s);
        }
    }
    let (core_str, pre_str) = match main.find('-') {
        Some(i) => (&main[..i], Some(&main[i + 1..])),
        None => (main, None),
    };
    let parts: Vec<&str> = core_str.split('.').collect();
    if parts.len() != 3 {
        bad(s);
    }
    for p in &parts {
        let all_digits = !p.is_empty() && p.chars().all(|c| c.is_ascii_digit());
        if !all_digits || (p.len() > 1 && p.starts_with('0')) {
            bad(s);
        }
    }
    if let Some(pre) = pre_str {
        if !is_dotted_idents(pre) {
            bad(s);
        }
    }
    let core = [
        number(parts[0], s),
        number(parts[1], s),
        number(parts[2], s),
    ];
    let pre = match pre_str {
        None => {
            return Version {
                core,
                release: 1,
                pre: Vec::new(),
            }
        }
        Some(p) => p,
    };
    let mut pre_idents = Vec::new();
    for identifier in pre.split('.') {
        if identifier.chars().all(|c| c.is_ascii_digit()) {
            if identifier.len() > 1 && identifier.starts_with('0') {
                die(&format!(
                    "numeric prerelease identifier has a leading zero: {s:?}"
                ));
            }
            pre_idents.push(Ident::Numeric(number(identifier, s)));
        } else {
            pre_idents.push(Ident::Alpha(identifier.to_string()));
        }
    }
    Version {
        core,
        release: 0,
        pre: pre_idents,
    }
}

/// `version: X.Y.Z` (optionally quoted) at the start of a line.
fn parse_version_line(line: &str) -> Option<(u64, u64, u64)> {
    let rest = line.strip_prefix("version:")?.trim();
    let rest = if let Some(inner) = rest.strip_prefix('"') {
        inner.strip_suffix('"')?
    } else if let Some(inner) = rest.strip_prefix('\'') {
        inner.strip_suffix('\'')?
    } else {
        rest
    };
    let parts: Vec<&str> = rest.split('.').collect();
    if parts.len() != 3 {
        return None;
    }
    let mut nums = [0u64; 3];
    for (i, p) in parts.iter().enumerate() {
        if p.is_empty() || !p.chars().all(|c| c.is_ascii_digit()) {
            return None;
        }
        nums[i] = p.parse::<u64>().ok()?;
    }
    Some((nums[0], nums[1], nums[2]))
}

/// `appVersion: "X"` (quoted) at the start of a line; returns X.
fn parse_app_line(line: &str) -> Option<String> {
    let rest = line.strip_prefix("appVersion:")?.trim_start();
    let rest = rest.strip_prefix('"')?;
    let end = rest.find('"')?;
    if !rest[end + 1..].trim().is_empty() {
        return None;
    }
    Some(rest[..end].to_string())
}

/// Splits a line from its original terminator.
fn split_eol(raw: &str) -> (&str, &str) {
    let body = raw
        .strip_suffix("\r\n")
        .or_else(|| raw.strip_suffix('\n'))
        .unwrap_or(raw);
    (body, &raw[body.len()..])
}

/// Points the busbar image in the artifacthub.io/images annotation at the candidate; returns the
/// new text and how many images were rewritten.
fn rewrite_images(text: &str, candidate: &str) -> (String, usize) {
    const IMG: &str = "image: getbusbar/busbar:";
    let mut out = String::new();
    let mut count = 0;
    let mut header_indent = None;
    let mut busbar_entry = false;
    for raw in text.split_inclusive('\n') {
        let (body, eol) = split_eol(raw);
        let trimmed = body.trim_start();
        let indent = body.len() - trimmed.len();
        if trimmed == "artifacthub.io/images: |" {
            header_indent = Some(indent);
            busbar_entry = false;
        } else if header_indent.is_some_and(|header| indent > header) {
            if trimmed.starts_with("- ") {
                busbar_entry = trimmed == "- name: busbar";
            }
            if let Some(tag) = trimmed
                .strip_prefix(IMG)
                .filter(|tag| busbar_entry && !tag.is_empty())
            {
                let end = tag
                    .find(|c: char| c.is_whitespace() || c == '"')
                    .unwrap_or(tag.len());
                out.push_str(&body[..indent + IMG.len()]);
                out.push_str(candidate);
                out.push_str(&tag[end..]);
                out.push_str(eol);
                count += 1;
                continue;
            }
        } else if !trimmed.is_empty() {
            header_indent = None;
        }
        out.push_str(raw);
    }
    (out, count)
}

fn valid_image_tag(tag: &str) -> bool {
    let mut bytes = tag.bytes();
    tag.len() <= 128
        && bytes
            .next()
            .is_some_and(|b| b.is_ascii_alphanumeric() || b == b'_')
        && bytes.all(|b| b.is_ascii_alphanumeric() || matches!(b, b'_' | b'.' | b'-'))
}

fn bump(target: &Path, candidate: &str) {
    let target = target
        .canonicalize()
        .unwrap_or_else(|e| fail(&format!("could not read {}: {e}", target.display())));
    let path = target.display();
    let mut lock_name = target.as_os_str().to_os_string();
    lock_name.push(".bump-lock");
    // Keep the lock inode in place so waiters and later processes always lock the same file.
    let lock = OpenOptions::new()
        .write(true)
        .create(true)
        .truncate(false)
        .open(lock_name)
        .unwrap_or_else(|e| fail(&format!("could not open lock for {path}: {e}")));
    let acquired = if let Some(marker) = std::env::var_os("BUMP_CHART_LOCK_WAIT_MARKER") {
        match lock.try_lock() {
            Ok(()) => true,
            Err(std::fs::TryLockError::WouldBlock) => {
                // Signal the integration test only after observing a held lock.
                std::fs::File::create_new(marker)
                    .unwrap_or_else(|e| fail(&format!("could not signal lock wait: {e}")));
                false
            }
            Err(e) => fail(&format!("could not lock {path}: {e}")),
        }
    } else {
        false
    };
    if !acquired {
        lock.lock()
            .unwrap_or_else(|e| fail(&format!("could not lock {path}: {e}")));
    }
    let text = match std::fs::read_to_string(&target) {
        Ok(t) => t,
        Err(e) => fail(&format!("could not read {path}: {e}")),
    };

    let (major, minor, patch) = match text
        .split('\n')
        .find_map(|l| parse_version_line(l.trim_end_matches('\r')))
    {
        Some(v) => v,
        None => fail(&format!(
            "could not find a semver 'version:' line in {path}"
        )),
    };
    let current_app_version = match text.split('\n').find_map(parse_app_line) {
        Some(v) => v,
        None => fail(&format!("could not find an 'appVersion:' line in {path}")),
    };

    if parse_semver(candidate) <= parse_semver(&current_app_version) {
        let _ = writeln!(
            std::io::stdout(),
            "appVersion {current_app_version} already >= candidate {candidate} \
             (chart is ahead of the latest tagged release) - no-op"
        );
        return;
    }
    if !valid_image_tag(candidate) {
        fail(&format!(
            "candidate {candidate:?} is not a valid OCI image tag"
        ));
    }

    let new_patch = match patch.checked_add(1) {
        Some(p) => p,
        None => fail("chart patch version overflows"),
    };
    let new_version = format!("{major}.{minor}.{new_patch}");

    let mut out = String::new();
    let mut version_done = false;
    let mut app_done = false;
    for raw in text.split_inclusive('\n') {
        let (body, eol) = split_eol(raw);
        if !version_done && parse_version_line(body).is_some() {
            out.push_str(&format!("version: {new_version}{eol}"));
            version_done = true;
        } else if !app_done && parse_app_line(body).is_some() {
            out.push_str(&format!("appVersion: \"{candidate}\"{eol}"));
            app_done = true;
        } else {
            out.push_str(raw);
        }
    }
    let (out, image_rewrites) = rewrite_images(&out, candidate);
    if image_rewrites != 1 {
        eprintln!(
            "warning: artifacthub.io/images busbar image not found in {path}; \
             it still names the previous image"
        );
    }

    let mut tmp_name = target.as_os_str().to_os_string();
    tmp_name.push(format!(".tmp.{}", process::id()));
    let tmp = PathBuf::from(tmp_name);
    if let Err(e) = std::fs::write(&tmp, out) {
        let _ = std::fs::remove_file(&tmp);
        fail(&format!(
            "could not write temporary file {}: {e}",
            tmp.display()
        ));
    }
    if let Ok(meta) = std::fs::metadata(&target) {
        let _ = std::fs::set_permissions(&tmp, meta.permissions());
    }
    if let Err(e) = std::fs::rename(&tmp, &target) {
        let _ = std::fs::remove_file(&tmp);
        fail(&format!("could not replace {path}: {e}"));
    }
    let _ = writeln!(
        std::io::stdout(),
        "chart version {major}.{minor}.{patch} -> {new_version}, \
         appVersion {current_app_version} -> {candidate}"
    );
}

fn version_arg(arg: &OsStr) -> &str {
    arg.to_str()
        .unwrap_or_else(|| die("version argument must be valid Unicode"))
}

fn main() {
    let args: Vec<_> = std::env::args_os().skip(1).collect();
    if args.len() == 2 && args[0] == "--validate" {
        parse_semver(version_arg(&args[1]));
        process::exit(0);
    }
    if args.len() == 3 && args[0] == "--is-newer" {
        let candidate = parse_semver(version_arg(&args[2]));
        let current = parse_semver(version_arg(&args[1]));
        process::exit(if candidate > current { 0 } else { 1 });
    }
    if args.len() != 2 || args[0].as_encoded_bytes().starts_with(b"--") {
        die(USAGE);
    }
    let path = PathBuf::from(&args[0]);
    bump(&path, version_arg(&args[1]));
}
