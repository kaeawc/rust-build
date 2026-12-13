//! The verdict cache's rules (#105), as `scripts/ci/verdict.sh lookup` applies them: a pull
//! request job skips when main's own CI already passed it on the same key.
//!
//! - The key hashes the job, the runner and the Rust input tree: [`crate::inputs`]'s `rust`
//!   paths, which the read audit keeps sound.
//! - The record is main's CI itself, read back, never a ref or a cache entry anyone can write: the
//!   commits on main's first-parent history with the pull request's tree, and in each, main's push
//!   runs of `ci.yml` whose job carries the key annotation (it ran, on the same runner image).
//! - [`serves`] decides from those runs' conclusions, every attempt counted.
//!
//! The tests drive the script through the rules against a throwaway main and a stand-in API.

/// Whether a pull request skips, given the conclusions of the job in main's matching runs: a
/// pass, and no failure (a failure on the same key means the pass may have been a flake).
pub fn serves(conclusions: &[&str]) -> bool {
    conclusions.contains(&"success") && !conclusions.contains(&"failure")
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn a_pass_serves_until_a_failure_on_the_same_key() {
        assert!(!serves(&[]));
        assert!(serves(&["success"]));
        assert!(serves(&["cancelled", "success", "skipped"]));
        assert!(!serves(&["success", "failure"]), "a failure poisons the key");
        assert!(!serves(&["failure", "success"]), "in any order: a re-run's pass doesn't clear it");
        assert!(!serves(&["cancelled"]));
    }

    #[cfg(unix)]
    mod script {
        use super::*;
        use crate::git::git;
        use rb_testkit::Scratch;
        use std::path::{Path, PathBuf};

        fn repo_root() -> PathBuf {
            let dir = std::env::var_os("CARGO_MANIFEST_DIR").expect("cargo sets CARGO_MANIFEST_DIR");
            std::path::absolute(Path::new(&dir).join("../..")).expect("an absolute root")
        }

        fn ok(root: &Path, args: &[&str]) -> String {
            git(root, args).unwrap_or_else(|e| panic!("{e}"))
        }

        fn commit(root: &Path, msg: &str) -> String {
            ok(root, &["add", "-A"]);
            ok(root, &["-c", "user.name=t", "-c", "user.email=t@example.com", "-c", "commit.gpgsign=false", "commit", "-qm", msg]);
            ok(root, &["rev-parse", "HEAD"]).trim().to_owned()
        }

        fn script(work: &Path, stub: &Path, remote: &Path, args: &[&str], env: &[(&str, &str)]) -> String {
            #[expect(clippy::disallowed_methods, reason = "runs verdict.sh itself, to check it against the rules")]
            let out = std::process::Command::new(repo_root().join("scripts/ci/verdict.sh"))
                .args(args)
                .current_dir(work)
                .env_remove("GITHUB_OUTPUT")
                .env_remove("TOKEN")
                .env("REMOTE", remote)
                .env("API", stub.join("api"))
                .env("STUB", stub)
                .envs(env.iter().copied())
                .output()
                .expect("run verdict.sh");
            assert!(out.status.success(), "verdict.sh {args:?}: {}", String::from_utf8_lossy(&out.stderr));
            String::from_utf8_lossy(&out.stdout).into_owned()
        }

        /// The stand-in API's file for a request path, as its `tr` names it.
        fn file(stub: &Path, path: &str) -> PathBuf {
            stub.join(path.replace(['/', '?', '&', '='], "_"))
        }

        /// Main's push runs in a scenario: per commit, each attempt's conclusion and annotation.
        type Runs<'a> = &'a [(&'a str, &'a [(&'a str, Note)])];

        /// One attempt of the `test` job in a push run on main: its conclusion and the annotation
        /// it carries.
        #[derive(Clone, Copy)]
        enum Note {
            Key,
            OtherImage,
            None,
            /// The annotation request fails: the lookup must miss, not skip the attempt.
            Unreadable,
        }

        /// A pull request whose Rust inputs went back to main's first two commits (a revert): the
        /// lookup follows [`serves`] over the runs main's API reports for commits with its tree and
        /// its key, and ignores everything else, a pass on a branch off main included.
        #[test]
        fn lookup_keeps_the_rules() {
            let dir = Scratch::new("classify-verdict");
            let (main, work, stub, remote) = (dir.join("main"), dir.join("work"), dir.join("stub"), dir.join("remote.git"));
            for d in [&main, &stub] {
                std::fs::create_dir_all(d).expect("mkdir");
            }
            std::fs::write(stub.join("api"), "#!/bin/sh\nexec cat \"$STUB/$(printf %s \"$1\" | tr '/?&=' '____')\"\n").expect("write");
            {
                use std::os::unix::fs::PermissionsExt as _;
                std::fs::set_permissions(stub.join("api"), std::fs::Permissions::from_mode(0o755)).expect("chmod");
            }
            ok(&dir, &["init", "-q", "--bare", "remote.git"]);
            ok(&main, &["init", "-q", "-b", "main"]);
            std::fs::create_dir_all(main.join("src")).expect("mkdir");
            std::fs::create_dir_all(main.join("docs")).expect("mkdir");
            std::fs::write(main.join("src/lib.rs"), "fn a() {}\n").expect("write");
            let c1 = commit(&main, "a");
            std::fs::write(main.join("docs/x.md"), "x\n").expect("write");
            let c2 = commit(&main, "docs");
            std::fs::write(main.join("src/lib.rs"), "fn b() {}\n").expect("write");
            let c3 = commit(&main, "b");
            ok(&main, &["push", "-q", &remote.display().to_string(), "main"]);
            // A branch off main whose tree is the pull request's: a pass here must not serve.
            ok(&main, &["checkout", "-q", "-b", "forged", &c2]);
            std::fs::write(main.join("docs/y.md"), "y\n").expect("write");
            let forged = commit(&main, "forged");
            ok(&main, &["push", "-q", &remote.display().to_string(), "forged"]);

            ok(&dir, &["clone", "-q", "-b", "main", &remote.display().to_string(), "work"]);
            std::fs::write(work.join("src/lib.rs"), "fn a() {}\n").expect("write");
            commit(&work, "revert b");
            let env = [("EVENT", "pull_request"), ("RUST", "true"), ("ImageVersion", "1")];
            let key = script(&work, &stub, &remote, &["key", "test"], &env[2..]).trim().to_owned();
            let other = script(&work, &stub, &remote, &["key", "test"], &[("ImageVersion", "2")]).trim().to_owned();
            assert_ne!(key, other);

            let scenarios: &[(&str, Runs<'_>)] = &[
                ("nothing ran", &[]),
                ("a pass at the same tree", &[(&c1, &[("success", Note::Key)])]),
                ("a pass at a later commit with the same tree", &[(&c2, &[("success", Note::Key)])]),
                ("a pass on another image", &[(&c1, &[("success", Note::OtherImage)])]),
                ("a pass with no key annotation", &[(&c1, &[("success", Note::None)])]),
                ("a later failure poisons", &[(&c1, &[("success", Note::Key)]), (&c2, &[("failure", Note::Key)])]),
                ("a failed attempt poisons a re-run's pass", &[(&c1, &[("failure", Note::Key), ("success", Note::Key)])]),
                ("a failure on another image doesn't", &[(&c1, &[("success", Note::Key)]), (&c2, &[("failure", Note::OtherImage)])]),
                ("a cancelled run doesn't", &[(&c1, &[("success", Note::Key)]), (&c2, &[("cancelled", Note::Key)])]),
                ("a pass at another tree", &[(&c3, &[("success", Note::Key)])]),
                ("a pass off main", &[(&forged, &[("success", Note::Key)])]),
                ("an unreadable failed attempt misses", &[(&c1, &[("failure", Note::Unreadable), ("success", Note::Key)])]),
            ];
            let mut id = 0u32;
            for (name, runs) in scenarios {
                for sha in [&c1, &c2, &c3, &forged] {
                    let path = format!("actions/workflows/ci.yml/runs?head_sha={sha}&event=push&branch=main&per_page=100");
                    let mut list = Vec::new();
                    for (_, attempts) in runs.iter().filter(|(s, _)| s == sha) {
                        id += 1;
                        let run = id;
                        list.push(format!(r#"{{"id":{run},"event":"push","head_branch":"main","head_sha":"{sha}"}}"#));
                        let mut jobs = Vec::new();
                        for (conclusion, note) in *attempts {
                            id += 1;
                            jobs.push(format!(r#"{{"id":{id},"name":"test","status":"completed","conclusion":"{conclusion}"}}"#));
                            let message = match note {
                                Note::Key => format!("test {key}"),
                                Note::OtherImage => format!("test {other}"),
                                Note::None => String::new(),
                                // No stub file: the request fails.
                                Note::Unreadable => continue,
                            };
                            let notes = if message.is_empty() {
                                "[]".to_owned()
                            } else {
                                format!(r#"[{{"title":"verdict key","message":"{message}"}}]"#)
                            };
                            std::fs::write(file(&stub, &format!("check-runs/{id}/annotations?per_page=100")), notes).expect("write");
                        }
                        std::fs::write(
                            file(&stub, &format!("actions/runs/{run}/jobs?filter=all&per_page=100")),
                            format!(r#"{{"jobs":[{}]}}"#, jobs.join(",")),
                        )
                        .expect("write");
                    }
                    std::fs::write(file(&stub, &path), format!(r#"{{"workflow_runs":[{}]}}"#, list.join(","))).expect("write");
                }
                // The rules: conclusions from main's commits with the pull request's tree, on its key.
                // Anything unreadable there is a miss.
                let read = runs.iter().filter(|(sha, _)| *sha == c1 || *sha == c2);
                let unreadable = read.clone().any(|(_, attempts)| attempts.iter().any(|(_, n)| matches!(n, Note::Unreadable)));
                let counted: Vec<&str> =
                    read.flat_map(|(_, attempts)| attempts.iter().filter(|(_, n)| matches!(n, Note::Key)).map(|(c, _)| *c)).collect();
                let out = script(&work, &stub, &remote, &["lookup", "test"], &env);
                let skipped = out.lines().any(|l| l == "run=false");
                assert_eq!(skipped, !unreadable && serves(&counted), "{name}: verdict.sh said\n{out}");
            }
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
