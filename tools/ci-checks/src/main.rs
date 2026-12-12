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

/// Splits a line from its terminator ("\n", or nothing on a final unterminated line).
fn split_eol(raw: &str) -> (&str, &str) {
    let body = raw.strip_suffix('\n').unwrap_or(raw);
    (body, &raw[body.len()..])
}

/// Points the busbar image in the artifacthub.io/images annotation at the candidate; returns the
/// new text and how many images were rewritten.
fn rewrite_images(text: &str, candidate: &str) -> (String, usize) {
    const HEAD: &str = "artifacthub.io/images: |\n";
    const NAME: &str = "- name: busbar\n";
    const IMG: &str = "image: getbusbar/busbar:";
    let mut out = String::new();
    let mut count = 0;
    let mut rest = text;
    while let Some(i) = rest.find(HEAD) {
        let after_head = i + HEAD.len();
        let mut rewritten = false;
        if let Some(t2) = rest[after_head..].trim_start().strip_prefix(NAME) {
            if let Some(t4) = t2.trim_start().strip_prefix(IMG) {
                let n = t4.find(|c: char| c == '\n' || c == '"').unwrap_or(t4.len());
                if n > 0 {
                    let tag_start = rest.len() - t4.len();
                    out.push_str(&rest[..tag_start]);
                    out.push_str(candidate);
                    rest = &rest[tag_start + n..];
                    count += 1;
                    rewritten = true;
                }
            }
        }
        if !rewritten {
            out.push_str(&rest[..after_head]);
            rest = &rest[after_head..];
        }
    }
    out.push_str(rest);
    (out, count)
}

fn bump(path: &str, candidate: &str) {
    let text = match std::fs::read_to_string(path) {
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
        println!(
            "appVersion {current_app_version} already >= candidate {candidate} \
             (chart is ahead of the latest tagged release) - no-op"
        );
        return;
    }
    if candidate.contains('+') {
        fail(&format!(
            "candidate {candidate:?} contains build metadata ('+'), which is not a valid OCI image tag"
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
        let body = body.trim_end_matches('\r');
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

    let target = std::path::Path::new(path);
    let tmp = target.with_extension(format!("yaml.tmp.{}", process::id()));
    if let Err(e) = std::fs::write(&tmp, out) {
        let _ = std::fs::remove_file(&tmp);
        fail(&format!(
            "could not write temporary file {}: {e}",
            tmp.display()
        ));
    }
    if let Ok(meta) = std::fs::metadata(target) {
        let _ = std::fs::set_permissions(&tmp, meta.permissions());
    }
    if let Err(e) = std::fs::rename(&tmp, target) {
        let _ = std::fs::remove_file(&tmp);
        fail(&format!("could not replace {path}: {e}"));
    }
    println!(
        "chart version {major}.{minor}.{patch} -> {new_version}, \
         appVersion {current_app_version} -> {candidate}"
    );
}

fn main() {
    let args: Vec<String> = std::env::args().skip(1).collect();
    if args.len() == 2 && args[0] == "--validate" {
        parse_semver(&args[1]);
        process::exit(0);
    }
    if args.len() == 3 && args[0] == "--is-newer" {
        let candidate = parse_semver(&args[2]);
        let current = parse_semver(&args[1]);
        process::exit(if candidate > current { 0 } else { 1 });
    }
    if args.len() != 2 || args[0].starts_with("--") {
        die(USAGE);
    }
    bump(&args[0], &args[1]);
}
