//! `cargo xtask strip`: remove the components a project doesn't need.
//!
//! Two mechanisms, both driven by [`COMPONENTS`]:
//!
//! 1. **Paths.** Each component owns directories and files (a crate, `web/`, a workflow) that are
//!    deleted outright when it is dropped.
//! 2. **Markers** in any text file (Rust, TOML, YAML, Makefile, Markdown, shell), inside whatever
//!    comment syntax the file uses. `<list>` is one or more component names joined by commas, no
//!    spaces; a marker applies when *any* of them is dropped:
//!    - `strip-begin:<list>` … `strip-end:<list>`: the lines between, markers included, are
//!      removed. Blocks nest; the end must repeat the begin's list.
//!    - `strip-line:<list>`: this one line is removed.
//!    - `strip-alt:<list> | <text>`: the line is replaced by its indentation followed by `<text>`.
//!      It holds the variant for a build without the component as a comment until then.
//!
//!    `any` in a list applies as soon as anything is dropped (template-only CI, for instance).
//!    Where lines are cut, blank lines that would pile up at the seam are dropped as well.
//!
//! Markers of kept components stay, so stripping more later works, and a second run with the same
//! `--keep` changes nothing.

use std::collections::BTreeSet;
use std::fmt::Write as _;
use std::path::{Path, PathBuf};

pub struct Component {
    pub name: &'static str,
    pub about: &'static str,
    /// Components this one can't work without.
    pub requires: &'static [&'static str],
    /// Paths (relative to the workspace root) deleted when the component is dropped.
    pub paths: &'static [&'static str],
}

/// Always kept (not components): `rb-core`, `rb-tls`, `rb-tokens`, `rb-telemetry` (logs and
/// Prometheus metrics) and this xtask.
pub const COMPONENTS: &[Component] = &[
    Component {
        name: "cli",
        about: "the `rb` binary (apps/rb): get, ws, loadgen, admin, cert, token, inspect, scaffold; hosts `rb serve` and the other server commands",
        requires: &["client"],
        paths: &["apps/rb", ".github/workflows/release.yml", "scripts/release", "ci/Dockerfile", ".dockerignore"],
    },
    Component {
        name: "client",
        about: "rb-client: HTTP/1.1 + HTTP/2 client, WebSocket, load generator",
        requires: &[],
        paths: &["crates/rb-client"],
    },
    Component {
        name: "server",
        about: "rb-server (axum API), `rb serve`, `rb env`, `rb devup`, the Docker image",
        requires: &[],
        paths: &[
            "crates/rb-server",
            "apps/rb/src/cmd/serve.rs",
            "apps/rb/src/cmd/env.rs",
            "apps/rb/src/cmd/devup.rs",
            "apps/rb/tests",
            "ci/Dockerfile",
            ".dockerignore",
        ],
    },
    Component {
        name: "tunnel",
        about: "rb-tunnel and `rb tunnel` (its /metrics endpoint is served by rb-server)",
        requires: &["server"],
        paths: &["crates/rb-tunnel", "apps/rb/src/cmd/tunnel.rs"],
    },
    Component {
        name: "db",
        about: "rb-db: Postgres user store and migrations (feature `postgres`), Valkey cache (feature `valkey`), `rb migrate`, sql/",
        requires: &["server"],
        paths: &["crates/rb-db", "sql", "apps/rb/src/backend.rs", "apps/rb/src/cmd/migrate.rs"],
    },
    Component {
        name: "jobs",
        about: "rb-jobs: background jobs (Postgres-backed with `db`), `rb jobs`, `rb serve --jobs`",
        requires: &["db", "server"],
        paths: &["crates/rb-jobs", "apps/rb/src/cmd/jobs.rs"],
    },
    Component {
        name: "telemetry",
        about: "OpenTelemetry trace export and propagation (feature `otel`); logs and metrics stay",
        requires: &[],
        paths: &[],
    },
    Component {
        name: "web",
        about: "the web UI (web/, rb-web, feature `web`) served by `rb serve`",
        requires: &["server", "cli"],
        paths: &["web", "crates/rb-web", ".github/workflows/web.yml"],
    },
    Component {
        name: "desktop",
        about: "the Rune desktop app (desktop/, its own workspace) with an embedded server",
        requires: &["server", "client"],
        paths: &["desktop", ".github/workflows/desktop.yml", "scripts/release/package-desktop.sh", "scripts/release/smoke-desktop.sh"],
    },
];

/// Named `--keep` sets. CI strips a copy of the repo to each and runs check, clippy, test, deny.
pub const PRESETS: &[(&str, &[&str])] = &[
    ("desktop-only", &["desktop", "server", "client"]),
    ("cli-only", &["cli", "client"]),
    ("server-only", &["server", "cli", "client", "db", "jobs", "telemetry", "web"]),
];

pub fn preset(name: &str) -> Option<&'static [&'static str]> {
    PRESETS.iter().find(|(n, _)| *n == name).map(|(_, keep)| *keep)
}

fn component(name: &str) -> Option<&'static Component> {
    COMPONENTS.iter().find(|c| c.name == name)
}

pub fn describe() -> String {
    let mut s = String::from("components (--keep):\n");
    for c in COMPONENTS {
        let req = if c.requires.is_empty() { String::new() } else { format!(" [needs {}]", c.requires.join(", ")) };
        let _ = writeln!(s, "  {:<10} {}{req}", c.name, c.about);
    }
    s.push_str("\npresets (--preset):\n");
    for (name, keep) in PRESETS {
        let _ = writeln!(s, "  {name:<13} {}", keep.join(","));
    }
    s
}

/// Validates `--keep` against the component graph. `all` keeps everything.
pub fn resolve(keep: &[String]) -> Result<BTreeSet<&'static str>, String> {
    let mut set = BTreeSet::new();
    for k in keep {
        if k == "all" {
            set.extend(COMPONENTS.iter().map(|c| c.name));
            continue;
        }
        let c = component(k).ok_or_else(|| {
            let names: Vec<_> = COMPONENTS.iter().map(|c| c.name).collect();
            format!("unknown component {k:?} (known: {})", names.join(", "))
        })?;
        set.insert(c.name);
    }
    let mut missing = Vec::new();
    for name in &set {
        let c = component(name).expect("validated above");
        for r in c.requires {
            if !set.contains(r) {
                missing.push(format!("{name} needs {r}"));
            }
        }
    }
    if !missing.is_empty() {
        return Err(format!("invalid combination: {} (add them to --keep, or drop what needs them)", missing.join("; ")));
    }
    Ok(set)
}

const BEGIN: &str = "strip-begin:";
const END: &str = "strip-end:";
const LINE: &str = "strip-line:";
const ALT: &str = "strip-alt:";

/// The component list right after `token` in `line`, if the token is there.
fn marker<'a>(line: &'a str, token: &str) -> Option<(&'a str, &'a str)> {
    let at = line.find(token)?;
    let rest = &line[at + token.len()..];
    let rest = rest.trim_start();
    let end = rest.find(|c: char| !(c.is_ascii_lowercase() || c == ',')).unwrap_or(rest.len());
    Some((&rest[..end], &rest[end..]))
}

/// In a marker, `any` applies as soon as anything is dropped: for what only makes sense in the
/// full template (e.g. the CI job that strips it).
const ANY: &str = "any";

fn names(list: &str, file: &str, n: usize) -> Result<Vec<&'static str>, String> {
    if list.is_empty() {
        return Err(format!("{file}:{n}: marker without a component"));
    }
    list.split(',')
        .map(|s| match s {
            ANY => Ok(ANY),
            _ => component(s).map(|c| c.name).ok_or_else(|| format!("{file}:{n}: unknown component {s:?} in marker")),
        })
        .collect()
}

/// Collects output lines. Where something was cut, a blank line that would follow another blank
/// line (or start the file, or end it) is dropped too, so removed sections don't leave gaps.
#[derive(Default)]
struct Out {
    text: String,
    cut: bool,
}

impl Out {
    fn blank_tail(&self) -> bool {
        self.text.is_empty() || self.text.ends_with("\n\n") || self.text == "\n"
    }

    fn push(&mut self, line: &str) {
        if self.cut && line.trim().is_empty() && self.blank_tail() {
            return;
        }
        self.text.push_str(line);
        self.cut = false;
    }

    fn finish(mut self) -> String {
        if self.cut {
            while self.text.ends_with("\n\n") {
                self.text.pop();
            }
        }
        self.text
    }
}

/// Applies markers for the `dropped` components to `text`. `file` is only for error messages.
pub fn strip_text(text: &str, dropped: &BTreeSet<&str>, file: &str) -> Result<String, String> {
    let hit = |list: &[&str]| list.iter().any(|c| dropped.contains(c) || (*c == ANY && !dropped.is_empty()));
    let mut out = Out::default();
    // (list, line, removing): `removing` already folds in the enclosing blocks.
    let mut stack: Vec<(Vec<&str>, usize, bool)> = Vec::new();
    for (i, line) in text.split_inclusive('\n').enumerate() {
        let n = i + 1;
        let removing = stack.last().is_some_and(|b| b.2);
        if let Some((list, _)) = marker(line, BEGIN) {
            let list = names(list, file, n)?;
            let drop = removing || hit(&list);
            stack.push((list, n, drop));
            if !drop {
                out.push(line);
            } else {
                out.cut = true;
            }
            continue;
        }
        if let Some((list, _)) = marker(line, END) {
            let list = names(list, file, n)?;
            let (open, at, drop) = stack.pop().ok_or_else(|| format!("{file}:{n}: strip-end without a strip-begin"))?;
            if open != list {
                return Err(format!("{file}:{n}: strip-end {} closes strip-begin {} from line {at}", list.join(","), open.join(",")));
            }
            if drop {
                out.cut = true;
            } else {
                out.push(line);
            }
            continue;
        }
        if let Some((list, _)) = marker(line, LINE) {
            if !removing && !hit(&names(list, file, n)?) {
                out.push(line);
            } else {
                out.cut = true;
            }
            continue;
        }
        if let Some((list, rest)) = marker(line, ALT) {
            let list = names(list, file, n)?;
            let Some(text) = rest.trim_start().strip_prefix('|') else {
                return Err(format!("{file}:{n}: strip-alt needs `| <replacement>`"));
            };
            if removing {
                out.cut = true;
                continue;
            }
            if hit(&list) {
                let indent = &line[..line.len() - line.trim_start().len()];
                let text = text.strip_prefix(' ').unwrap_or(text).trim_end_matches(['\n', '\r']);
                // Markdown/HTML comments close after the replacement.
                let text = text.trim_end().trim_end_matches("-->").trim_end();
                out.push(&format!("{indent}{text}\n"));
            } else {
                out.push(line);
            }
            continue;
        }
        if removing {
            out.cut = true;
        } else {
            out.push(line);
        }
    }
    if let Some((list, at, _)) = stack.pop() {
        return Err(format!("{file}:{at}: strip-begin {} is never closed", list.join(",")));
    }
    Ok(out.finish())
}

/// Directories never scanned for markers. `xtask/` documents the markers itself.
const SKIP_DIRS: &[&str] = &[".git", "target", "node_modules", "xtask", "dist"];

fn text_files(root: &Path, dir: &Path, skip: &BTreeSet<PathBuf>, out: &mut Vec<PathBuf>) -> Result<(), String> {
    let entries = std::fs::read_dir(dir).map_err(|e| format!("reading {}: {e}", dir.display()))?;
    let mut entries: Vec<_> = entries.filter_map(Result::ok).collect();
    entries.sort_by_key(|e| e.file_name());
    for e in entries {
        let path = e.path();
        let rel = path.strip_prefix(root).unwrap_or(&path).to_path_buf();
        if skip.contains(&rel) {
            continue;
        }
        let ty = e.file_type().map_err(|e| format!("{}: {e}", path.display()))?;
        if ty.is_dir() {
            if !SKIP_DIRS.iter().any(|s| e.file_name() == *s) {
                text_files(root, &path, skip, out)?;
            }
        } else if ty.is_file() {
            out.push(path);
        }
    }
    Ok(())
}

/// Strips everything not in `keep` under `root`. With `dry_run`, only reports what would change.
pub fn run(root: &Path, keep: &BTreeSet<&str>, dry_run: bool) -> Result<String, String> {
    if !root.join("Cargo.toml").is_file() {
        return Err(format!("{} is not the workspace root (no Cargo.toml)", root.display()));
    }
    let dropped: BTreeSet<&str> = COMPONENTS.iter().map(|c| c.name).filter(|n| !keep.contains(n)).collect();
    let mut report = String::new();
    let verb = if dry_run { "would " } else { "" };
    let _ = writeln!(report, "keep: {}", keep.iter().copied().collect::<Vec<_>>().join(", "));
    let _ = writeln!(
        report,
        "drop: {}",
        if dropped.is_empty() { "nothing".into() } else { dropped.iter().copied().collect::<Vec<_>>().join(", ") }
    );

    let mut gone = BTreeSet::new();
    for c in COMPONENTS.iter().filter(|c| dropped.contains(c.name)) {
        gone.extend(c.paths.iter().map(PathBuf::from));
    }
    let mut changes = 0;
    for rel in &gone {
        let path = root.join(rel);
        let Ok(meta) = std::fs::symlink_metadata(&path) else { continue };
        changes += 1;
        let _ = writeln!(report, "{verb}remove {}", rel.display());
        if !dry_run {
            let r = if meta.is_dir() { std::fs::remove_dir_all(&path) } else { std::fs::remove_file(&path) };
            r.map_err(|e| format!("removing {}: {e}", path.display()))?;
        }
    }

    let mut files = Vec::new();
    text_files(root, root, &gone, &mut files)?;
    for path in files {
        let Ok(text) = std::fs::read_to_string(&path) else { continue }; // binary
        if !text.contains("strip-") {
            continue;
        }
        let rel = path.strip_prefix(root).unwrap_or(&path).display().to_string();
        let new = strip_text(&text, &dropped, &rel)?;
        if new != text {
            changes += 1;
            let removed = text.lines().count().saturating_sub(new.lines().count());
            let _ = writeln!(report, "{verb}edit {rel} (-{removed} lines)");
            if !dry_run {
                std::fs::write(&path, new).map_err(|e| format!("writing {rel}: {e}"))?;
            }
        }
    }
    if changes == 0 {
        report.push_str("nothing to strip\n");
    } else if !dry_run {
        report.push_str("done: the next `cargo check` refreshes Cargo.lock; commit it with the rest\n");
    }
    Ok(report)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn set<'a>(names: &[&'a str]) -> BTreeSet<&'a str> {
        names.iter().copied().collect()
    }

    fn keep(names: &[&str]) -> Vec<String> {
        names.iter().map(|s| s.to_string()).collect()
    }

    #[test]
    fn graph_names_are_consistent() {
        for c in COMPONENTS {
            for r in c.requires {
                assert!(component(r).is_some(), "{} requires unknown {r}", c.name);
            }
        }
        for (name, list) in PRESETS {
            resolve(&keep(list)).unwrap_or_else(|e| panic!("preset {name}: {e}"));
        }
    }

    #[test]
    fn resolve_refuses_missing_requirements() {
        let e = resolve(&keep(&["jobs"])).expect_err("jobs alone");
        assert!(e.contains("jobs needs db") && e.contains("jobs needs server"), "{e}");
        let e = resolve(&keep(&["cli"])).expect_err("cli alone");
        assert!(e.contains("cli needs client"), "{e}");
        assert!(resolve(&keep(&["desktop", "server"])).is_err());
        assert!(resolve(&keep(&["nope"])).expect_err("unknown").contains("unknown component"));
        assert_eq!(resolve(&keep(&["all"])).expect("all").len(), COMPONENTS.len());
        assert!(resolve(&keep(&[])).expect("nothing").is_empty());
    }

    const SAMPLE: &str = "\
a
// strip-begin:web
b
    # strip-begin:db,jobs
    c
    # strip-end:db,jobs
// strip-end:web
d // strip-line:db
    e = 1 # strip-line:telemetry
    # strip-alt:telemetry | e = 0
<!-- strip-alt:jobs | f -->
g
";

    #[test]
    fn keeping_everything_changes_nothing() {
        assert_eq!(strip_text(SAMPLE, &set(&[]), "s").expect("strip"), SAMPLE);
    }

    #[test]
    fn dropped_blocks_lines_and_alternates() {
        let out = strip_text(SAMPLE, &set(&["web", "telemetry"]), "s").expect("strip");
        assert_eq!(out, "a\nd // strip-line:db\n    e = 0\n<!-- strip-alt:jobs | f -->\ng\n");
        let out = strip_text(SAMPLE, &set(&["jobs"]), "s").expect("strip");
        assert_eq!(
            out,
            "a\n// strip-begin:web\nb\n// strip-end:web\nd // strip-line:db\n    e = 1 # strip-line:telemetry\n    # strip-alt:telemetry | e = 0\nf\ng\n"
        );
    }

    #[test]
    fn cuts_do_not_leave_blank_runs() {
        let text = "# strip-begin:web\nw\n# strip-end:web\n\na\n\n# strip-begin:db\nd\n# strip-end:db\n\nb\n\n\nc\n\n# strip-line:jobs\n";
        assert_eq!(strip_text(text, &set(&["web", "db", "jobs"]), "s").expect("strip"), "a\n\nb\n\n\nc\n");
        assert_eq!(strip_text(text, &set(&[]), "s").expect("keep"), text);
    }

    #[test]
    fn any_applies_once_something_is_dropped() {
        let text = "a\n# strip-begin:any\nci\n# strip-end:any\n";
        assert_eq!(strip_text(text, &set(&[]), "s").expect("keep"), text);
        assert_eq!(strip_text(text, &set(&["telemetry"]), "s").expect("strip"), "a\n");
    }

    #[test]
    fn stripping_is_idempotent() {
        for dropped in [set(&["web"]), set(&["db", "telemetry"]), set(&["jobs", "web", "db"])] {
            let once = strip_text(SAMPLE, &dropped, "s").expect("once");
            assert_eq!(strip_text(&once, &dropped, "s").expect("twice"), once);
        }
    }

    #[test]
    fn malformed_markers_are_errors() {
        let none = set(&[]);
        assert!(strip_text("// strip-begin:web\n", &none, "f").expect_err("open").contains("f:1"));
        assert!(strip_text("// strip-end:web\n", &none, "f").is_err());
        assert!(strip_text("# strip-begin:web\n# strip-end:db\n", &none, "f").expect_err("mismatch").contains("f:2"));
        assert!(strip_text("x # strip-line:webb\n", &none, "f").expect_err("typo").contains("webb"));
        assert!(strip_text("x # strip-line:\n", &none, "f").is_err());
        assert!(strip_text("# strip-alt:web e = 0\n", &none, "f").is_err());
    }

    fn scratch(name: &str) -> PathBuf {
        let dir = std::env::temp_dir().join(format!("xtask-strip-{name}-{}", std::process::id()));
        let _ = std::fs::remove_dir_all(&dir);
        std::fs::create_dir_all(&dir).expect("mkdir");
        dir
    }

    #[test]
    fn run_removes_paths_edits_files_and_is_idempotent() {
        let root = scratch("run");
        std::fs::write(root.join("Cargo.toml"), "[workspace]\nmembers = [\n    \"crates/*\",\n    \"desktop\", # strip-line:desktop\n]\n")
            .expect("write");
        std::fs::create_dir_all(root.join("desktop/src")).expect("mkdir");
        std::fs::write(root.join("desktop/src/main.rs"), "// strip-begin:desktop\n").expect("write");
        std::fs::create_dir_all(root.join("target")).expect("mkdir");
        std::fs::write(root.join("target/x"), "# strip-begin:web\n").expect("write"); // never scanned
        let keep = resolve(&keep(&["cli", "client"])).expect("keep");

        let dry = run(&root, &keep, true).expect("dry run");
        assert!(dry.contains("would remove desktop") && dry.contains("would edit Cargo.toml"), "{dry}");
        assert!(root.join("desktop").exists(), "dry run deletes nothing");

        let report = run(&root, &keep, false).expect("run");
        assert!(report.contains("remove desktop"), "{report}");
        assert!(!root.join("desktop").exists());
        assert_eq!(std::fs::read_to_string(root.join("Cargo.toml")).expect("read"), "[workspace]\nmembers = [\n    \"crates/*\",\n]\n");
        assert!(run(&root, &keep, false).expect("again").contains("nothing to strip"));
        let _ = std::fs::remove_dir_all(&root);
    }

    fn repo() -> PathBuf {
        PathBuf::from(env!("CARGO_MANIFEST_DIR")).parent().expect("root").to_path_buf()
    }

    /// Every marker in the repository names a real component and every block closes; this is
    /// what makes a typo fail here rather than in someone's strip.
    #[test]
    fn repository_markers_are_well_formed() {
        let root = repo();
        let mut files = Vec::new();
        text_files(&root, &root, &BTreeSet::new(), &mut files).expect("walk");
        for path in files {
            let Ok(text) = std::fs::read_to_string(&path) else { continue };
            let rel = path.strip_prefix(&root).unwrap_or(&path).display().to_string();
            assert_eq!(strip_text(&text, &BTreeSet::new(), &rel).expect("markers"), text, "{rel}");
        }
    }

    #[test]
    fn every_component_path_exists_and_presets_plan_cleanly() {
        let root = repo();
        // In a stripped repository the paths of dropped components are gone by design.
        let full = COMPONENTS.iter().all(|c| c.paths.first().is_none_or(|p| root.join(p).exists()));
        for c in COMPONENTS.iter().filter(|_| full) {
            for p in c.paths {
                assert!(root.join(p).exists(), "{}: {p} does not exist", c.name);
            }
        }
        for (name, list) in PRESETS {
            let keep = resolve(&keep(list)).expect("preset");
            run(&root, &keep, true).unwrap_or_else(|e| panic!("{name}: {e}"));
        }
    }
}
