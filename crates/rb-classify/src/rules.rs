//! Which CI jobs a change to a path needs: the rules of `scripts/ci/changes.sh`, in Rust.
//!
//! `changes.sh` still runs as each CI job's first step (it needs no toolchain); a test runs both
//! over every tracked file and fails when they disagree, so a rule changes in both places or in
//! neither.

use std::path::Path;

/// One path pattern: the path itself, or every path that starts with it (a shell `prefix*`).
#[derive(Clone, Copy, Debug)]
enum Pat {
    Exact(&'static str),
    Prefix(&'static str),
}

impl Pat {
    fn matches(self, path: &str) -> bool {
        match self {
            Pat::Exact(p) => path == p,
            Pat::Prefix(p) => path.starts_with(p),
        }
    }
}

/// Paths the Rust jobs always need, though a rule below would skip them: tests read them, or a
/// Rust job runs them (`rust_jobs_scripts_are_rust`).
const ALWAYS_RUST: &[Pat] = &[
    Pat::Exact("AGENTS.md"),                     // e2e checks its size
    Pat::Exact("CONTRIBUTING.md"),               // e2e checks its license sentence
    Pat::Exact("README.md"),                     // e2e checks its command and route tables
    Pat::Exact("docs/benchmarks.md"),            // e2e checks every measured row
    Pat::Exact(".github/workflows/ci.yml"),      // the Rust jobs themselves
    Pat::Exact(".github/workflows/release.yml"), // e2e checks what it diffs
    Pat::Prefix("scripts/release/"),             // e2e runs them
    Pat::Exact("scripts/leak-check.sh"),         // e2e runs it, and so does `test`
    Pat::Exact("scripts/ci/changes.sh"),
    Pat::Exact("scripts/ci/recover.sh"),
    Pat::Exact("scripts/ci/target-cap.sh"),
    Pat::Exact("scripts/ci/tools.sh"),
    Pat::Exact("scripts/ci/flaky.sh"),
    Pat::Exact("scripts/cross-clippy.sh"),
    Pat::Exact("scripts/stub-cc.sh"),
    Pat::Exact("scripts/verify.sh"),
    Pat::Exact("scripts/ci/workspace-cache.sh"),
    // What a VM of the pool installs before a Rust job.
    Pat::Exact("scripts/ci/vm-tools.sh"),
    Pat::Exact("scripts/cloud-env-setup.sh"),
    Pat::Exact("scripts/low-disk.sh"),
    Pat::Exact("scripts/ci/actionlint.sh"),
    Pat::Exact("scripts/ci/stale-base.py"),
];

/// Paths that can't affect the Rust jobs a PR runs (lint, cross, test), unless
/// [`ALWAYS_RUST`] names them. `rb-classify audit` finds a test that reads one.
const NOT_RUST: &[Pat] = &[
    Pat::Prefix("docs/"),
    Pat::Prefix(".claude/"),
    Pat::Prefix(".github/ISSUE_TEMPLATE/"),
    Pat::Prefix("changelog.d/"),
    Pat::Prefix("web/"),           // strip:web
    Pat::Prefix("fuzz/"),          // strip:fuzz
    Pat::Prefix(".bazel"),         // strip:bazel
    Pat::Exact("buildbuddy.yaml"), // strip:bazel
    Pat::Prefix("bazel/"),         // strip:bazel
    Pat::Prefix(".github/workflows/"),
    Pat::Prefix("scripts/"),
    Pat::Prefix("ci/vm/"),
    Pat::Exact("ci/Dockerfile"),
    Pat::Prefix(".githooks/"),
    Pat::Exact("Makefile"),
    Pat::Exact("repo-rules.toml"),
    Pat::Exact("bacon.toml"),
    Pat::Exact(".github/dependabot.yml"),
    Pat::Exact(".github/CODEOWNERS"),
    Pat::Exact(".github/labels.tsv"),
    Pat::Exact(".github/home-repository"),
    Pat::Exact("_typos.toml"),
    Pat::Exact(".shellcheckrc"),
    Pat::Exact(".editorconfig"),
];

/// Whether a change to `path` can skip the Rust jobs. When unsure, a path is Rust. Every
/// Cargo.toml is: e2e's license test reads them all, a separate workspace's too.
#[expect(clippy::case_sensitive_file_extension_comparisons, reason = "changes.sh matches `*.md` case-sensitively; the port must agree")]
pub fn not_rust(path: &str) -> bool {
    if ALWAYS_RUST.iter().any(|p| p.matches(path)) || path == "Cargo.toml" || path.ends_with("/Cargo.toml") {
        return false;
    }
    if NOT_RUST.iter().any(|p| p.matches(path)) {
        return true;
    }
    // Top-level documents and the .github ones; a crate's README is Rust (it may be its docs).
    let doc = (path.starts_with(".github/") && path.ends_with(".md")) || path.starts_with("LICENSE") || path.ends_with(".md");
    doc && (!path.contains('/') || path.starts_with(".github/"))
}

/// Paths the e2e release-script tests (publish, set-version, changelog, release, preflight) read or
/// run: the scripts, the manifests they copy, the tests and their support, and the CI wiring that
/// skips them. They build no workspace code, so a change to the crates alone doesn't rerun them on
/// a pull request.
const RELEASE_TESTS: &[Pat] = &[
    Pat::Prefix("scripts/release/"),
    Pat::Exact(".github/workflows/release.yml"),
    Pat::Exact("Cargo.lock"),
    Pat::Exact("rust-toolchain.toml"),
    Pat::Prefix("apps/rb/tests/"),
    Pat::Prefix("crates/rb-testkit/"),
    Pat::Exact(".config/nextest.toml"),
    Pat::Exact(".github/workflows/ci.yml"),
    Pat::Exact("scripts/ci/changes.sh"),
    Pat::Exact("scripts/ci/recover.sh"),
    Pat::Exact("scripts/leak-check.sh"),
    Pat::Exact("ci/tools.txt"),
];

/// Whether a change to `path` reruns the e2e release-script tests on a pull request. Every
/// Cargo.toml does: the tests copy the workspace's manifests.
pub fn release_tests(path: &str) -> bool {
    path == "Cargo.toml" || path.ends_with("/Cargo.toml") || RELEASE_TESTS.iter().any(|p| p.matches(path))
}

/// A formal check a path change reruns (docs/verification.md).
#[derive(Clone, Debug, PartialEq, Eq, PartialOrd, Ord)]
pub enum Formal {
    Tla,
    Loom,
    /// The Kani harnesses of this crate.
    Kani(String),
}

/// Whether `line` holds a `cfg(` whose rest names `word` as a whole word (grep `cfg\(.*\bword\b`).
fn cfg_names(line: &str, word: &str) -> bool {
    let Some(at) = line.find("cfg(") else { return false };
    let rest = &line[at + "cfg(".len()..];
    let is_word = |c: char| c.is_ascii_alphanumeric() || c == '_';
    rest.match_indices(word).any(|(i, _)| {
        let before = rest[..i].chars().next_back().is_none_or(|c| !is_word(c));
        let after = rest[i + word.len()..].chars().next().is_none_or(|c| !is_word(c));
        before && after
    })
}

fn file_has(path: &Path, word: &str) -> bool {
    std::fs::read(path).is_ok_and(|b| String::from_utf8_lossy(&b).lines().any(|l| cfg_names(l, word)))
}

/// Whether any file under `dir` (recursively) has a Kani `cfg`.
fn dir_has_kani(dir: &Path) -> bool {
    let Ok(entries) = std::fs::read_dir(dir) else { return false };
    entries.flatten().any(|e| {
        let path = e.path();
        if path.is_dir() { dir_has_kani(&path) } else { file_has(&path, "kani") }
    })
}

/// Every crate with Kani harnesses (`crates/*` then `apps/*`, sorted): what a change to the tool
/// or its runner must re-check.
pub fn kani_crates(root: &Path) -> Vec<String> {
    let mut out = Vec::new();
    for parent in ["crates", "apps"] {
        let Ok(entries) = std::fs::read_dir(root.join(parent)) else { continue };
        let mut names: Vec<String> = entries.flatten().filter_map(|e| e.file_name().into_string().ok()).collect();
        names.sort();
        for name in names {
            if dir_has_kani(&root.join(parent).join(&name).join("src")) {
                out.push(name);
            }
        }
    }
    out
}

/// The formal checks a change to `path` reruns. The checkout at `root` is read: a file with loom
/// tests reruns loom, any source of a crate with Kani harnesses its Kani.
#[expect(clippy::case_sensitive_file_extension_comparisons, reason = "changes.sh matches `*.rs` case-sensitively; the port must agree")]
pub fn formal(root: &Path, path: &str) -> Vec<Formal> {
    let mut out = Vec::new();
    match path {
        "scripts/verify.sh" | ".github/workflows/ci.yml" | "ci/tools.txt" => {
            out.extend([Formal::Tla, Formal::Loom]);
            out.extend(kani_crates(root).into_iter().map(Formal::Kani));
        }
        "ci/tools.sha256" => out.push(Formal::Tla),
        p if p.starts_with("docs/verification/") => out.push(Formal::Tla),
        "Cargo.toml" | "Cargo.lock" => out.push(Formal::Loom),
        _ => {}
    }
    if path.ends_with(".rs") && file_has(&root.join(path), "loom") {
        out.push(Formal::Loom);
    }
    // The loom dev-dependency, not the workspace-wide `check-cfg` line a crate may repeat.
    if path.ends_with("/Cargo.toml")
        && std::fs::read(root.join(path)).is_ok_and(|b| String::from_utf8_lossy(&b).lines().any(|l| l.starts_with(LOOM_DEV_DEPENDENCIES)))
    {
        out.push(Formal::Loom);
    }
    if let Some(name) = source_crate(path)
        && let Some((dir, _)) = path.split_once("/src/")
        && dir_has_kani(&root.join(dir).join("src"))
    {
        out.push(Formal::Kani(name.to_owned()));
    }
    out
}

/// Split, here and in the tests: a line with the whole `cfg` and `loom` or `kani` would make this
/// file a loom test or a Kani source to the rules it holds.
const LOOM_DEV_DEPENDENCIES: &str = concat!("[target.'cf", "g(loom)'.dev-dependencies]");

/// The crate name of a path under `crates/<name>/src/` or `apps/<name>/src/`.
fn source_crate(path: &str) -> Option<&str> {
    let rest = path.strip_prefix("crates/").or_else(|| path.strip_prefix("apps/"))?;
    let (name, after) = rest.split_once('/')?;
    (!name.is_empty() && after.starts_with("src/")).then_some(name)
}

/// What a set of changed paths needs, in the order and format `changes.sh` prints.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Outcome {
    pub rust: bool,
    pub tla: bool,
    pub loom: bool,
    /// Crates whose Kani harnesses to run, in first-seen order.
    pub kani: Vec<String>,
    /// The e2e release-script tests.
    pub release: bool,
}

impl Outcome {
    /// Everything but Kani, which `kani` names.
    pub fn everything(kani: Vec<String>) -> Outcome {
        Outcome { rust: true, tla: true, loom: true, kani, release: true }
    }

    /// `rust=…`, `tla=…`, `loom=…`, `kani=…`, `release=…` lines, as `changes.sh` prints them.
    pub fn render(&self) -> String {
        format!("rust={}\ntla={}\nloom={}\nkani={}\nrelease={}\n", self.rust, self.tla, self.loom, self.kani.join(" "), self.release)
    }
}

/// Classifies changed `paths` against the checkout at `root`. Empty paths are ignored.
pub fn classify<'a>(root: &Path, paths: impl IntoIterator<Item = &'a str>) -> Outcome {
    let mut out = Outcome::default();
    for path in paths.into_iter().filter(|p| !p.is_empty()) {
        out.rust |= !not_rust(path);
        out.release |= release_tests(path);
        for f in formal(root, path) {
            match f {
                Formal::Tla => out.tla = true,
                Formal::Loom => out.loom = true,
                Formal::Kani(name) => {
                    if !out.kani.contains(&name) {
                        out.kani.push(name);
                    }
                }
            }
        }
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    fn root() -> std::path::PathBuf {
        // Run time, not `env!`: see docs/development.md, "Baked paths".
        let dir = std::env::var_os("CARGO_MANIFEST_DIR").expect("cargo sets CARGO_MANIFEST_DIR");
        Path::new(&dir).join("../..")
    }

    /// One `changes.sh` row: the expected `key=value` line, then the changed paths. The formal
    /// rows read the checkout: rb-core's quota.rs has loom tests.
    // rb-tunnel has Kani harnesses. strip:tunnel
    fn check(want: &str, paths: &[&str]) {
        let got = classify(&root(), paths.iter().copied()).render();
        let key = want.split_once('=').expect("key=value").0;
        let line = got.lines().find(|l| l.starts_with(&format!("{key}="))).expect("a line per key");
        assert_eq!(line, want, "{paths:?}");
    }

    #[test]
    fn the_rows_of_changes_test_sh() {
        check("rust=false", &["docs/ci.md"]);
        check("rust=false", &["CHANGELOG.md", "LICENSE-MIT"]);
        check("rust=true", &["CONTRIBUTING.md"]);
        check("rust=false", &["web/src/main.tsx"]); // strip:web
        check("rust=false", &[".github/workflows/web.yml"]); // strip:web
        check("rust=false", &[".github/workflows/audit.yml", ".github/workflows/new.yml"]);
        check("rust=true", &[".github/workflows/release.yml"]);
        check("rust=false", &["scripts/ci/vm.py", "scripts/ci/vm.test.sh", "ci/vm/provision.sh"]);
        check("rust=false", &["scripts/prepush.sh", ".githooks/pre-push", "Makefile", "repo-rules.toml"]);
        check("rust=true", &["scripts/ci/recover.sh"]);
        check("rust=true", &["scripts/release/version.sh"]);
        check("rust=true", &["scripts/ci/vm.py", "crates/rb-core/src/lib.rs"]);
        check("rust=false", &[".github/ISSUE_TEMPLATE/bug.yml", ".github/pull_request_template.md"]);
        check("rust=false", &["fuzz/fuzz_targets/token_verify.rs", ".github/workflows/fuzz.yml"]); // strip:fuzz
        check("rust=true", &["fuzz/Cargo.toml"]); // strip:fuzz
        check("rust=true", &[".claude/skills/new-tool/files/Cargo.toml"]);
        check("rust=false", &[".github/workflows/hosts.yml", ".github/workflows/strip.yml", "changelog.d/x.fixed.md"]);
        check("rust=false", &["_typos.toml", ".shellcheckrc"]);
        check("rust=false", &[".bazelrc", "bazel/crate.bzl", "buildbuddy.yaml", "docs/bazel.md"]); // strip:bazel
        check("rust=false", &["scripts/template/init.py", "scripts/template/check.sh", ".github/workflows/template.yml"]);
        check("rust=false", &["scripts/repo/labels.sh", ".github/labels.tsv", ".github/home-repository"]);
        check("rust=true", &["ci/tools.txt"]);
        check("rust=true", &["docs/benchmarks.md"]);
        check("rust=true", &["README.md"]);
        check("rust=true", &["AGENTS.md"]);
        check("rust=true", &["crates/rb-core/README.md"]);
        check("rust=true", &["Cargo.lock"]);
        check("rust=true", &["rust-toolchain.toml"]);
        check("rust=true", &[".cargo/config.toml"]);
        check("rust=true", &[".github/workflows/ci.yml"]);
        check("rust=true", &["scripts/ci/changes.sh"]);
        check("rust=true", &["desktop/src/main.rs"]); // strip:desktop
        check("rust=true", &["docs/ci.md", "crates/rb-core/src/lib.rs"]);
        check("rust=false", &[]);
        check("tla=true", &["docs/verification/JobLease.cfg"]);
        check("tla=true", &["scripts/verify.sh"]);
        check("tla=false", &["docs/ci.md", "crates/rb-jobs/src/mem.rs"]);
        check("loom=true", &["crates/rb-core/src/quota.rs"]);
        check("loom=true", &["Cargo.lock"]);
        check("loom=false", &["crates/rb-core/src/retry.rs", "docs/verification/JobLease.tla"]);
        // strip:tunnel begin
        check("kani=rb-tunnel", &["crates/rb-tunnel/src/target.rs", "crates/rb-tunnel/src/allow.rs", "crates/rb-core/src/quota.rs"]);
        check("kani=", &["crates/rb-core/src/retry.rs", "crates/rb-tunnel/Cargo.toml", "docs/verification/JobLease.tla"]);
        check("kani=rb-tunnel", &["ci/tools.txt"]);
        check("kani=rb-tunnel", &["scripts/verify.sh"]);
        // strip:tunnel end
        check("loom=false", &["crates/rb-boundary-example/Cargo.toml"]); // strip:boundary-example
        check("loom=true", &["crates/rb-core/Cargo.toml"]);
        check("kani=", &[]);
        check("release=false", &["apps/rb/src/main.rs", "crates/rb-core/src/lib.rs"]);
        check("release=false", &["docs/ci.md", "README.md"]);
        check("release=true", &["scripts/release/publish.sh"]);
        check("release=true", &["apps/rb/src/main.rs", "scripts/release/set-version.sh"]);
        check("release=true", &[".github/workflows/release.yml"]);
        check("release=false", &["changelog.d/x.fixed.md"]);
        check("release=false", &["CHANGELOG.md"]);
        check("release=true", &["Cargo.toml"]);
        check("release=true", &["crates/rb-core/Cargo.toml"]);
        check("release=true", &["Cargo.lock"]);
        check("release=true", &["apps/rb/tests/e2e.rs"]);
        check("release=true", &["crates/rb-testkit/src/lib.rs"]);
        check("release=true", &[".github/workflows/ci.yml"]);
        check("release=true", &["scripts/leak-check.sh"]);
        check("release=true", &["scripts/ci/recover.sh"]);
        check("release=true", &["ci/tools.txt"]);
        check("release=false", &[]);
    }

    #[test]
    fn cfg_names_matches_whole_words_after_cfg() {
        const CFG: &str = concat!("cf", "g(");
        assert!(cfg_names(&format!("#[{CFG}kani)]"), "kani"));
        assert!(cfg_names(&format!("#[{CFG}all(test, not(loom)))]"), "loom"));
        assert!(!cfg_names(&format!("#[{CFG}kanine)]"), "kani"));
        assert!(!cfg_names("kani::any(); // no cfg", "kani"));
        assert!(!cfg_names("loom cfg(test)", "loom"));
    }

    #[test]
    fn source_crate_is_the_crate_of_a_source_file() {
        assert_eq!(source_crate("crates/rb-core/src/lib.rs"), Some("rb-core"));
        assert_eq!(source_crate("apps/rb/src/cmd/x.rs"), Some("rb"));
        assert_eq!(source_crate("crates/rb-core/tests/x.rs"), None);
        assert_eq!(source_crate("tools/x/src/main.rs"), None);
    }

    mod props {
        use super::super::*;
        use tear_pbt::prelude::*;
        use tear_pbt::property;

        /// A set of changes needs the Rust jobs exactly when one of its paths does, in any order:
        /// the per-job input sets (`inputs`) rely on it.
        #[test]
        fn rust_of_a_set_is_any_of_its_paths() {
            let part = gens::constant_from(vec![
                "docs/",
                ".github/",
                "crates/x/",
                "",
                "README",
                ".md",
                "LICENSE",
                "a/",
                "changelog.d/",
                "scripts/template/",
            ]);
            let path = gens::vec(part, 0..=4).map(|parts: Vec<&str>| parts.concat());
            property(gens::vec(path, 0..=5), |_cx, paths: Vec<String>| {
                let root = Path::new("/nonexistent");
                let all = classify(root, paths.iter().map(String::as_str));
                let any = paths.iter().any(|p| !p.is_empty() && !not_rust(p));
                prop_assert_eq!(all.rust, any);
                let reversed = classify(root, paths.iter().rev().map(String::as_str));
                prop_assert_eq!(reversed.rust, all.rust);
            })
            .check();
        }
    }
}
