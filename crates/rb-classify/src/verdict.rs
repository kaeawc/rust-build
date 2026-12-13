//! The verdict cache's rules (#105), as `scripts/ci/verdict.sh` keeps them in git refs: a pull
//! request job whose inputs hash to a key main recorded a pass for reports green without running.
//!
//! 1. Only a pass is served.
//! 2. Only executed runs record: a job whose steps a hit (or a change with no Rust input) skipped
//!    never does, so a wrong entry can't copy itself forward.
//! 3. Only the trusted writer records: a push to main. Pull requests only read.
//! 4. A failure on a key that has a pass poisons it (the pass may have been a flake) until
//!    `verdict.sh clear` removes both.
//!
//! The key hashes the job's input set: [`crate::inputs`]'s `rust` paths, which the read audit
//! keeps sound. The tests below check the script against [`Store`], and [`Store`] against the
//! history of what happened.

use std::collections::BTreeSet;

/// Where a key's pass is recorded: this prefix, then the key.
pub const PASS: &str = "refs/ci/verdicts/pass/";
/// Where a key's poison is recorded: this prefix, then the key.
pub const POISON: &str = "refs/ci/verdicts/poison/";

/// A finished job run that may record a verdict.
#[derive(Clone, Copy, Debug)]
pub struct Run<'a> {
    /// `GITHUB_EVENT_NAME`.
    pub event: &'a str,
    /// `GITHUB_REF`.
    pub git_ref: &'a str,
    /// Whether the job's steps ran (not skipped by a hit or by a change with no input).
    pub executed: bool,
    /// The job's result: `success`, `failure`, `cancelled` or `skipped`.
    pub result: &'a str,
}

impl Run<'_> {
    /// A push to main: the one writer whose verdicts are served.
    pub fn trusted(&self) -> bool {
        self.event == "push" && self.git_ref == "refs/heads/main"
    }
}

/// The store's refs, by name.
#[derive(Clone, Debug, Default, PartialEq, Eq)]
pub struct Store {
    refs: BTreeSet<String>,
}

impl Store {
    /// Whether a job of `event` skips on `key`: only a pull request reads the store, and only a
    /// pass with no poison answers.
    pub fn serves(&self, event: &str, key: &str) -> bool {
        event == "pull_request" && self.refs.contains(&format!("{PASS}{key}")) && !self.refs.contains(&format!("{POISON}{key}"))
    }

    /// Records `run`'s verdict on `key`; the ref it created, if any.
    pub fn record(&mut self, run: &Run<'_>, key: &str) -> Option<String> {
        if !run.trusted() || !run.executed {
            return None;
        }
        let (pass, poison) = (format!("{PASS}{key}"), format!("{POISON}{key}"));
        let new = match run.result {
            "success" if !self.refs.contains(&pass) => pass,
            "failure" if self.refs.contains(&pass) && !self.refs.contains(&poison) => poison,
            _ => return None,
        };
        self.refs.insert(new.clone());
        Some(new)
    }

    /// Removes both of `key`'s refs.
    pub fn clear(&mut self, key: &str) {
        self.refs.remove(&format!("{PASS}{key}"));
        self.refs.remove(&format!("{POISON}{key}"));
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[derive(Clone, Debug)]
    enum Act {
        Record { key: u8, result: &'static str, executed: bool, trusted: bool },
        Clear(u8),
    }

    fn key(n: u8) -> String {
        format!("{n:x}").repeat(64)
    }

    fn record(store: &mut Store, key_: u8, result: &'static str, executed: bool, trusted: bool) -> Option<String> {
        let (event, git_ref) = if trusted { ("push", "refs/heads/main") } else { ("pull_request", "refs/pull/1/merge") };
        store.record(&Run { event, git_ref, executed, result }, &key(key_))
    }

    #[test]
    fn a_failure_after_a_pass_poisons_the_key() {
        let mut s = Store::default();
        assert_eq!(record(&mut s, 1, "success", true, true), Some(format!("{PASS}{}", key(1))));
        assert!(s.serves("pull_request", &key(1)));
        assert!(!s.serves("push", &key(1)), "main never reads the cache");
        assert_eq!(record(&mut s, 1, "failure", true, true), Some(format!("{POISON}{}", key(1))));
        assert!(!s.serves("pull_request", &key(1)));
        assert_eq!(record(&mut s, 1, "success", true, true), None, "a later pass doesn't clear the poison");
        s.clear(&key(1));
        assert!(!s.serves("pull_request", &key(1)));
        assert_eq!(record(&mut s, 2, "success", false, true), None, "a run that didn't execute");
        assert_eq!(record(&mut s, 2, "success", true, false), None, "an untrusted writer");
    }

    /// Model test (tear): any sequence of executed and skipped runs, trusted and untrusted
    /// writers, results and clears over a few keys. After every step a pull request skips on a
    /// key exactly when some trusted executed run succeeded on it since its last clear and no
    /// trusted executed run failed on it after that: checked against the history, not a copy of
    /// the store's state.
    mod model {
        use super::*;
        use tear_pbt::prelude::*;
        use tear_pbt::property;

        fn acts() -> Gen<Vec<Act>> {
            let rec = gens::tuple((gens::u8_range(0..=3), gens::u8_range(0..=9), gens::u8_range(0..=9), gens::u8_range(0..=9))).map(
                |(key, r, e, t)| Act::Record {
                    key,
                    result: match r {
                        0..=5 => "success",
                        6..=8 => "failure",
                        _ => "cancelled",
                    },
                    executed: e >= 2,
                    trusted: t >= 2,
                },
            );
            let act = gens::frequency([(9, rec), (1, gens::u8_range(0..=3).map(Act::Clear))]);
            gens::vec(act, 0..=60)
        }

        #[test]
        fn serves_a_pass_exactly_when_the_history_allows_it() {
            property(acts(), |cx, acts: Vec<Act>| {
                let mut s = Store::default();
                let mut history: Vec<Act> = Vec::new();
                for act in acts {
                    match act {
                        Act::Record { key, result, executed, trusted } => {
                            record(&mut s, key, result, executed, trusted);
                        }
                        Act::Clear(key) => s.clear(&self::key(key)),
                    }
                    history.push(act);
                    for k in 0..=3u8 {
                        // Trusted executed successes and failures on `k` since its last clear.
                        let mut since: Vec<bool> = history
                            .iter()
                            .rev()
                            .take_while(|a| !matches!(a, Act::Clear(x) if *x == k))
                            .filter_map(|a| match a {
                                Act::Record { key, result, executed: true, trusted: true } if *key == k && *result != "cancelled" => {
                                    Some(*result == "success")
                                }
                                _ => None,
                            })
                            .collect();
                        since.reverse();
                        let first = since.iter().position(|p| *p);
                        let expect = first.is_some_and(|i| since[i..].iter().all(|p| *p));
                        if first.is_some() && !expect {
                            cx.collect("poisoned by a later failure");
                        }
                        if !expect
                            && history.iter().any(
                                |a| matches!(a, Act::Record { key, result: "success", executed, trusted } if *key == k && !(*executed && *trusted)),
                            )
                        {
                            cx.collect("a skipped or untrusted pass was not recorded");
                        }
                        prop_assert_eq!(s.serves("pull_request", &key(k)), expect, "key {k} after {history:?}");
                    }
                }
            })
            .cover("poisoned by a later failure", 5.0)
            .cover("a skipped or untrusted pass was not recorded", 5.0)
            .check();
        }
    }

    /// `scripts/ci/verdict.sh` against a throwaway bare remote follows [`Store`] step by step,
    /// through every rule (scripts/ci/verdict.test.sh checks what moves a key).
    #[cfg(unix)]
    mod script {
        use super::*;
        use crate::git::git;
        use rb_testkit::Scratch;
        use std::path::Path;

        fn repo_root() -> std::path::PathBuf {
            let dir = std::env::var_os("CARGO_MANIFEST_DIR").expect("cargo sets CARGO_MANIFEST_DIR");
            std::path::absolute(Path::new(&dir).join("../..")).expect("an absolute root")
        }

        fn script(work: &Path, remote: &Path, args: &[&str], env: &[(&str, &str)]) -> (bool, String) {
            #[expect(clippy::disallowed_methods, reason = "runs verdict.sh itself, to check it against the model")]
            let out = std::process::Command::new(repo_root().join("scripts/ci/verdict.sh"))
                .args(args)
                .current_dir(work)
                .env_remove("GITHUB_OUTPUT")
                .env_remove("TOKEN")
                .env("REMOTE", remote)
                .envs(env.iter().copied())
                .output()
                .expect("run verdict.sh");
            (out.status.success(), String::from_utf8_lossy(&out.stdout).into_owned())
        }

        #[test]
        fn the_script_keeps_the_rules() {
            let dir = Scratch::new("classify-verdict");
            let (work, remote) = (dir.join("work"), dir.join("remote.git"));
            std::fs::create_dir_all(work.join("src")).expect("mkdir");
            std::fs::write(work.join("src/lib.rs"), "fn a() {}\n").expect("write");
            git(&dir, &["init", "-q", "--bare", "remote.git"]).unwrap_or_else(|e| panic!("{e}"));
            git(&work, &["init", "-q"]).unwrap_or_else(|e| panic!("{e}"));
            git(&work, &["add", "-A"]).unwrap_or_else(|e| panic!("{e}"));
            git(&work, &["-c", "user.name=t", "-c", "user.email=t@example.com", "-c", "commit.gpgsign=false", "commit", "-qm", "a"])
                .unwrap_or_else(|e| panic!("{e}"));
            git(&work, &["push", "-q", &remote.display().to_string(), "HEAD:refs/heads/main"]).unwrap_or_else(|e| panic!("{e}"));
            let sha = git(&work, &["rev-parse", "HEAD"]).unwrap_or_else(|e| panic!("{e}")).trim().to_owned();
            let (ok, k) = script(&work, &remote, &["key", "test"], &[]);
            let k = k.trim().to_owned();
            assert!(ok && k.len() == 64, "a key: {k}");

            let acts = [
                Act::Record { key: 0, result: "success", executed: true, trusted: false },
                Act::Record { key: 0, result: "success", executed: false, trusted: true },
                Act::Record { key: 0, result: "failure", executed: true, trusted: true },
                Act::Record { key: 0, result: "cancelled", executed: true, trusted: true },
                Act::Record { key: 0, result: "success", executed: true, trusted: true },
                Act::Record { key: 0, result: "success", executed: true, trusted: true },
                Act::Record { key: 0, result: "failure", executed: true, trusted: false },
                Act::Record { key: 0, result: "failure", executed: true, trusted: true },
                Act::Record { key: 0, result: "success", executed: true, trusted: true },
                Act::Clear(0),
                Act::Record { key: 0, result: "success", executed: true, trusted: true },
            ];
            let mut model = Store::default();
            for (i, act) in acts.iter().enumerate() {
                match *act {
                    Act::Record { result, executed, trusted, .. } => {
                        let (event, git_ref) = if trusted { ("push", "refs/heads/main") } else { ("pull_request", "refs/pull/1/merge") };
                        let run = if executed { "true" } else { "false" };
                        let env = [("EVENT", event), ("REF", git_ref), ("SHA", sha.as_str()), ("RUN", run)];
                        let (ok, out) = script(&work, &remote, &["record", &k, result], &env);
                        assert!(ok, "step {i} {act:?}: record failed: {out}");
                        model.record(&Run { event, git_ref, executed, result }, &k);
                    }
                    Act::Clear(_) => {
                        assert!(script(&work, &remote, &["clear", &k], &[]).0, "step {i}: clear failed");
                        model.clear(&k);
                    }
                }
                for event in ["pull_request", "push"] {
                    let (ok, out) = script(&work, &remote, &["lookup", "test"], &[("EVENT", event), ("RUST", "true")]);
                    assert!(ok, "step {i}: lookup failed: {out}");
                    let skips = out.lines().any(|l| l == "run=false");
                    assert_eq!(skips, model.serves(event, &k), "step {i} {act:?}, {event}: verdict.sh said {out}");
                }
            }
            assert!(model.serves("pull_request", &k), "the sequence ends on a served pass");
        }

        /// The key hashes `changes.sh --rust-inputs` of the tracked paths: exactly
        /// [`crate::inputs`]'s `rust` set, which the read audit checks.
        #[test]
        fn the_keys_input_set_is_rb_classifys() {
            let root = repo_root();
            let tracked = crate::git::tracked(&root).unwrap_or_else(|e| panic!("{e}"));
            let want: Vec<String> = crate::inputs(&root, &tracked).into_iter().filter(|(j, _)| j == "rust").map(|(_, p)| p).collect();
            #[expect(clippy::disallowed_methods, reason = "runs changes.sh itself, once, to compare with rb-classify")]
            let mut child = std::process::Command::new(root.join("scripts/ci/changes.sh"))
                .arg("--rust-inputs")
                .stdin(std::process::Stdio::piped())
                .stdout(std::process::Stdio::piped())
                .spawn()
                .expect("run changes.sh");
            {
                use std::io::Write as _;
                child.stdin.take().expect("stdin").write_all((tracked.join("\n") + "\n").as_bytes()).expect("write paths");
            }
            let out = child.wait_with_output().expect("changes.sh finishes");
            assert!(out.status.success());
            let got: Vec<String> = String::from_utf8_lossy(&out.stdout).lines().map(str::to_owned).collect();
            assert_eq!(got, want);
            assert!(got.iter().any(|p| p == "docs/benchmarks.md") && !got.iter().any(|p| p == "docs/ci.md"));
        }
    }
}
