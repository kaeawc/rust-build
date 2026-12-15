//! Which jobs of `ci.yml` an edit to it is an input of (#249): `ci_jobs_touched` of
//! `scripts/ci/changes.sh`, in Rust.
//!
//! An edit inside one job's block (`jobs.<id>`, with the comment and blank lines just above its key)
//! is an input of that job and of the jobs that `needs:` it, transitively, in either version. Any
//! other edit (`on:`, `env:`, `concurrency:`), a YAML anchor, alias or merge key anywhere (one block
//! could change another), or a line at a job key's indentation that isn't a plain job key makes it an
//! input of every job: when unsure, a job runs. A test runs both over the same edits.

use std::collections::BTreeSet;

/// The workflow whose edits are scoped by job.
pub const CI_YML: &str = ".github/workflows/ci.yml";

/// The jobs that run code reading ci.yml (rb-classify's and e2e's tests): every edit of the file is
/// their input. `CI_YML_READERS` in changes.sh; a test keeps the two equal.
pub const READERS: &[&str] = &["test"];

/// The jobs of `ci.yml` an edit is an input of.
#[derive(Clone, Debug, PartialEq, Eq)]
pub enum Touched {
    /// Every job.
    All,
    /// These jobs (empty: the blocks are as they were).
    Jobs(BTreeSet<String>),
}

impl Touched {
    /// As `changes.sh --ci-jobs` prints it: `*`, or the ids one per line, sorted.
    pub fn render(&self) -> String {
        match self {
            Touched::All => "*\n".to_owned(),
            Touched::Jobs(ids) => ids.iter().map(|id| format!("{id}\n")).collect(),
        }
    }
}

/// Who a line belongs to.
#[derive(Clone, Debug, PartialEq, Eq)]
enum Owner {
    /// Outside `jobs:` (or before its first job).
    Rest,
    Job(String),
    /// At a job key's indentation, but not a plain job key.
    Unknown,
}

/// Each line of `text` with its owner, as `ci_blocks` assigns them.
fn blocks(text: &str) -> Vec<(Owner, &str)> {
    let mut out = Vec::new();
    let mut held: Vec<&str> = Vec::new();
    let (mut in_jobs, mut id): (bool, Option<String>) = (false, None);
    let owner = |id: &Option<String>| id.clone().map_or(Owner::Rest, Owner::Job);
    for line in text.lines() {
        if !in_jobs {
            out.push((Owner::Rest, line));
            in_jobs = blank_or_comment(line.strip_prefix("jobs:").unwrap_or("x"));
            continue;
        }
        if line.starts_with(|c: char| c != ' ' && c != '#') {
            out.extend(held.drain(..).map(|h| (owner(&id), h)));
            (in_jobs, id) = (false, None);
            out.push((Owner::Rest, line));
        } else if let Some(key) = job_key(line) {
            id = Some(key.to_owned());
            out.extend(held.drain(..).map(|h| (owner(&id), h)));
            out.push((owner(&id), line));
        } else if blank_or_comment(line) {
            held.push(line);
        } else if line.strip_prefix("  ").is_some_and(|l| !l.starts_with(' ')) {
            out.extend(held.drain(..).map(|h| (owner(&id), h)));
            out.push((Owner::Unknown, line));
        } else {
            out.extend(held.drain(..).map(|h| (owner(&id), h)));
            out.push((owner(&id), line));
        }
    }
    out.extend(held.drain(..).map(|h| (owner(&id), h)));
    out
}

/// Spaces and tabs, then nothing or a comment (`^[ \t]*(#.*)?$`).
fn blank_or_comment(s: &str) -> bool {
    let t = s.trim_start_matches([' ', '\t']);
    t.is_empty() || t.starts_with('#')
}

/// The id of a plain job key line (`^  [A-Za-z0-9_-]+:[ \t]*(#.*)?$`).
fn job_key(line: &str) -> Option<&str> {
    let rest = line.strip_prefix("  ")?;
    let (id, after) = rest.split_once(':')?;
    let ok = !id.is_empty() && id.chars().all(|c| c.is_ascii_alphanumeric() || c == '_' || c == '-');
    (ok && blank_or_comment(after)).then_some(id)
}

/// Whether `text` has a YAML anchor, alias or merge key, as `ci_anchors` greps for them.
fn anchors(text: &str) -> bool {
    text.lines().any(|line| {
        if line.contains("<<:") {
            return true;
        }
        let b = line.as_bytes();
        let lead_dash = line.trim_start_matches([' ', '\t']).starts_with('-');
        (0..b.len()).any(|i| {
            let mark = matches!(b[i], b'&' | b'*') && b.get(i + 1).is_some_and(|c| c.is_ascii_alphanumeric() || *c == b'_' || *c == b'-');
            if !mark {
                return false;
            }
            // One or more spaces or tabs before the mark, and before those `:`, `[`, `,` or the
            // line's leading `-`.
            let mut j = i;
            while j > 0 && matches!(b[j - 1], b' ' | b'\t') {
                j -= 1;
            }
            if j == i {
                return false;
            }
            let before = j.checked_sub(1).map(|k| b[k]);
            matches!(before, Some(b':' | b'[' | b','))
                || (before == Some(b'-') && lead_dash && line[..j].trim_start_matches([' ', '\t']) == "-")
        })
    })
}

/// The jobs `job` needs in `lines`, `*` for a block list.
fn needs(lines: &[(Owner, &str)], job: &str) -> Vec<String> {
    let mut out = Vec::new();
    for (o, line) in lines {
        if *o != Owner::Job(job.to_owned()) {
            continue;
        }
        let Some(v) = line.strip_prefix("    needs:") else { continue };
        let v: String = v.split('#').next().unwrap_or("").chars().filter(|c| !matches!(c, '[' | ']' | ' ' | '\t' | '"' | '\'')).collect();
        if v.is_empty() {
            out.push("*".to_owned());
        } else {
            out.extend(v.split(',').filter(|s| !s.is_empty()).map(str::to_owned));
        }
    }
    out
}

/// The jobs of `ci.yml` an edit from `old` to `new` is an input of.
pub fn touched(old: &str, new: &str) -> Touched {
    // As `"$(cat file)"` in changes.sh: trailing newlines don't count.
    let (old, new) = (old.trim_end_matches('\n'), new.trim_end_matches('\n'));
    let (a, b) = (blocks(old), blocks(new));
    let lines_of =
        |v: &[(Owner, &str)], who: &Owner| -> Vec<String> { v.iter().filter(|(o, _)| o == who).map(|(_, l)| (*l).to_owned()).collect() };
    if a.iter().chain(&b).any(|(o, _)| *o == Owner::Unknown)
        || anchors(old)
        || anchors(new)
        || lines_of(&a, &Owner::Rest) != lines_of(&b, &Owner::Rest)
    {
        return Touched::All;
    }
    let ids: BTreeSet<String> = a
        .iter()
        .chain(&b)
        .filter_map(|(o, _)| match o {
            Owner::Job(id) => Some(id.clone()),
            _ => None,
        })
        .collect();
    let mut hit: BTreeSet<String> =
        ids.iter().filter(|id| lines_of(&a, &Owner::Job((*id).clone())) != lines_of(&b, &Owner::Job((*id).clone()))).cloned().collect();
    loop {
        let more: Vec<String> = ids
            .iter()
            .filter(|id| !hit.contains(*id))
            .filter(|id| needs(&a, id).into_iter().chain(needs(&b, id)).any(|d| if d == "*" { !hit.is_empty() } else { hit.contains(&d) }))
            .cloned()
            .collect();
        if more.is_empty() {
            return Touched::Jobs(hit);
        }
        hit.extend(more);
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const CI: &str = "on:\n  pull_request:\nenv:\n  A: 1\njobs:\n  # Builds nothing.\n  static:\n    runs-on: x\n  lint:\n    runs-on: x\n  test:\n    runs-on: x\n  semver:\n    needs: static\n    runs-on: x\n  ci:\n    needs: [static, lint, test, semver]\n    runs-on: x\n";

    fn jobs(ids: &[&str]) -> Touched {
        Touched::Jobs(ids.iter().map(|s| (*s).to_owned()).collect())
    }

    fn after(old: &str, from: &str, to: &str) -> String {
        assert!(old.contains(from), "{from} is in the workflow");
        old.replacen(from, to, 1)
    }

    #[test]
    fn an_edit_in_one_block_touches_it_and_what_needs_it() {
        assert_eq!(touched(CI, CI), jobs(&[]));
        assert_eq!(touched(CI, &after(CI, "  static:\n", "  static:\n    timeout-minutes: 5\n")), jobs(&["ci", "semver", "static"]));
        assert_eq!(touched(CI, &after(CI, "  lint:\n", "  lint:\n    timeout-minutes: 5\n")), jobs(&["ci", "lint"]));
        assert_eq!(touched(CI, &after(CI, "  ci:\n", "  ci:\n    timeout-minutes: 5\n")), jobs(&["ci"]));
        // The comment above a key is that job's.
        assert_eq!(touched(CI, &after(CI, "  # Builds nothing.\n", "  # Builds nothing at all.\n")), jobs(&["ci", "semver", "static"]));
        assert_eq!(touched(CI, &after(CI, "  test:\n", "  tests:\n")), jobs(&["ci", "test", "tests"]));
    }

    #[test]
    fn anything_it_cannot_scope_touches_every_job() {
        assert_eq!(touched(CI, &after(CI, "  A: 1\n", "  A: 2\n")), Touched::All, "env");
        assert_eq!(touched(CI, &after(CI, "  static:\n", "  static:\n    timeout-minutes: &t 5\n")), Touched::All, "an anchor");
        assert_eq!(touched(CI, &after(CI, "    runs-on: x\n  lint", "    runs-on: *x\n  lint")), Touched::All, "an alias");
        assert_eq!(touched(CI, &after(CI, "  static:\n", "  \"static\":\n")), Touched::All, "a quoted key");
        assert_eq!(touched(CI, &after(CI, "  static:\n", "  static: {}\n")), Touched::All, "a flow mapping");
        assert_eq!(touched(CI, ""), Touched::All, "a deleted file");
    }

    #[test]
    fn a_block_list_of_needs_needs_every_job() {
        let list = after(CI, "    needs: static\n", "    needs:\n      - static\n");
        assert_eq!(touched(&list, &after(&list, "  lint:\n", "  lint:\n    timeout-minutes: 5\n")), jobs(&["ci", "lint", "semver"]));
    }

    #[test]
    fn anchors_are_marks_after_a_separator_only() {
        assert!(anchors("a: &x 1"));
        assert!(anchors("  - *x"));
        assert!(anchors("a: [b, *x]"));
        assert!(anchors("<<: x"));
        assert!(!anchors("if: contains(needs.*.result, 'failure')"));
        assert!(!anchors("  - \"crates/**\""));
        assert!(!anchors("run: a && b"));
        assert!(!anchors("run: x &"));
    }

    /// A job of the real ci.yml: an edit inside its block touches it and the jobs that need it.
    #[test]
    fn the_real_ci_yml_scopes_by_job() {
        let dir = std::env::var_os("CARGO_MANIFEST_DIR").expect("cargo sets CARGO_MANIFEST_DIR");
        let text = std::fs::read_to_string(std::path::Path::new(&dir).join("../..").join(CI_YML)).expect("read ci.yml");
        assert_eq!(touched(&text, &text), jobs(&[]));
        assert_eq!(touched(&text, &after(&text, "\n  test:\n", "\n  test:\n    # x\n")), jobs(&["cache-prune", "ci", "test"]));
    }

    mod props {
        use super::super::*;
        use tear_pbt::prelude::*;
        use tear_pbt::property;

        /// Any edit inside one job's block of a workflow without needs touches that job alone, and
        /// any edit at all touches it or everything: an edit never goes unseen.
        #[test]
        fn an_edit_is_never_lost() {
            let job = gens::constant_from(vec!["a", "b", "c", "d"]);
            let line = gens::constant_from(vec!["    x: 1", "    # c", "", "      - run: y", "  e:", "    y: *z", "  # above"]);
            property(
                gens::tuple((gens::vec(job, 1..=4), line, gens::usize_range(2..=9))),
                |_cx, (ids, extra, at): (Vec<&str>, &str, usize)| {
                    let mut ids = ids;
                    ids.sort_unstable();
                    ids.dedup();
                    let old: String = std::iter::once("on: push\njobs:\n".to_owned())
                        .chain(ids.iter().map(|id| format!("  {id}:\n    runs-on: x\n")))
                        .collect();
                    let mut lines: Vec<&str> = old.lines().collect();
                    lines.insert(at.min(lines.len() - 1), extra);
                    let new = lines.join("\n") + "\n";
                    match touched(&old, &new) {
                        Touched::All => {}
                        Touched::Jobs(hit) => {
                            prop_assert!(!hit.is_empty() || new == old, "an edit touched nothing: {new}");
                        }
                    }
                },
            )
            .check();
        }
    }
}
