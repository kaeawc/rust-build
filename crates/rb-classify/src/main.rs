//! `rb-classify`: which CI jobs a change needs, each job's inputs, and the run-time read audit.
//!
//!   rb-classify [--root DIR] classify < paths   # rust=…, tla=…, loom=…, kani=… for a path list
//!   rb-classify [--root DIR] event EVENT        # what a CI event runs (as `EVENT=… changes.sh`)
//!   rb-classify [--root DIR] inputs [JOB]       # `job<TAB>path` per input, or JOB's paths
//!   rb-classify [--root DIR] audit [--report]   # reads a change could skip; exit 1 on any
//!
//! `--root` defaults to the current directory's checkout.

use rb_classify::{audit_checkout, event, git, inputs, rules};
use std::io::Read as _;
use std::path::PathBuf;
use std::process::ExitCode;

const USAGE: &str = "usage: rb-classify [--root DIR] (classify | event EVENT | inputs [JOB] | audit [--report])";

fn main() -> ExitCode {
    match run(std::env::args().skip(1).collect()) {
        Ok(code) => code,
        Err(e) => {
            eprintln!("rb-classify: {e}");
            ExitCode::from(2)
        }
    }
}

fn run(mut args: Vec<String>) -> Result<ExitCode, String> {
    let root = if args.first().is_some_and(|a| a == "--root") {
        let dir = args.get(1).cloned().ok_or(USAGE)?;
        args.drain(..2);
        PathBuf::from(dir)
    } else {
        PathBuf::from(git::git(std::path::Path::new("."), &["rev-parse", "--show-toplevel"])?.trim())
    };
    let args: Vec<&str> = args.iter().map(String::as_str).collect();
    match args.as_slice() {
        ["classify"] => {
            let mut paths = String::new();
            std::io::stdin().read_to_string(&mut paths).map_err(|e| format!("stdin: {e}"))?;
            print!("{}", rules::classify(&root, paths.lines()).render());
        }
        ["event", name] => print!("{}", event::decide(&root, name)?.render()),
        ["inputs", job @ ..] if job.len() <= 1 => {
            for (j, path) in inputs(&root, &git::tracked(&root)?) {
                match job.first() {
                    Some(want) if *want == j => println!("{path}"),
                    Some(_) => {}
                    None => println!("{j}\t{path}"),
                }
            }
        }
        ["audit", flags @ ..] if flags.is_empty() || flags == ["--report"] => {
            let (all, findings) = audit_checkout(&root)?;
            println!("{} reads checked", all.len());
            for f in &findings {
                println!("{}:{}: reads {}, and a change to it runs no job that runs this code", f.read.source, f.read.line, f.path);
            }
            if !findings.is_empty() && flags.is_empty() {
                return Ok(ExitCode::FAILURE);
            }
        }
        _ => return Err(USAGE.to_owned()),
    }
    Ok(ExitCode::SUCCESS)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn root() -> String {
        let dir = std::env::var_os("CARGO_MANIFEST_DIR").expect("cargo sets CARGO_MANIFEST_DIR");
        std::path::absolute(std::path::Path::new(&dir).join("../..")).expect("absolute").display().to_string()
    }

    fn args(a: &[&str]) -> Vec<String> {
        let mut v = vec!["--root".to_owned(), root()];
        v.extend(a.iter().map(|&s| s.to_owned()));
        v
    }

    #[test]
    fn commands_run_and_bad_ones_print_usage() {
        assert_eq!(run(args(&["audit"])), Ok(ExitCode::SUCCESS));
        assert_eq!(run(args(&["audit", "--report"])), Ok(ExitCode::SUCCESS));
        assert_eq!(run(args(&["event", "schedule"])), Ok(ExitCode::SUCCESS));
        assert_eq!(run(args(&["inputs", "tla"])), Ok(ExitCode::SUCCESS));
        assert_eq!(run(args(&["audit", "--fix"])), Err(USAGE.to_owned()));
        assert_eq!(run(args(&["inputs", "a", "b"])), Err(USAGE.to_owned()));
        assert_eq!(run(vec!["--root".to_owned()]), Err(USAGE.to_owned()));
    }
}
