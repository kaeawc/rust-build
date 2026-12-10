//! `cargo xtask <task>`: repository chores that need more than a Makefile line.
//!
//! - `strip`: cut the template down to the components a project needs (see [`strip`]).

mod strip;

use std::path::PathBuf;
use std::process::ExitCode;

const USAGE: &str = "\
usage: cargo xtask strip (--keep <components> | --preset <name>) [--dry-run] [--root <dir>]
       cargo xtask strip --list

Removes every component not named in --keep (comma-separated) and the code, manifests, CI,
docs and scripts that reference it. Run it on a clean checkout: it deletes files.";

fn main() -> ExitCode {
    let args: Vec<String> = std::env::args().skip(1).collect();
    match run(&args) {
        Ok(()) => ExitCode::SUCCESS,
        Err(e) => {
            eprintln!("error: {e}");
            ExitCode::from(2)
        }
    }
}

fn run(args: &[String]) -> Result<(), String> {
    let Some((task, rest)) = args.split_first() else { return Err(USAGE.into()) };
    match task.as_str() {
        "strip" => {
            let opts = parse_strip(rest)?;
            if opts.list {
                print!("{}", strip::describe());
                return Ok(());
            }
            let keep = strip::resolve(&opts.keep)?;
            let root = match opts.root {
                Some(r) => r,
                None => workspace_root()?,
            };
            let report = strip::run(&root, &keep, opts.dry_run)?;
            print!("{report}");
            if !opts.dry_run {
                // Removing a line can change how rustfmt aligns its neighbours' trailing comments.
                let cargo = std::env::var_os("CARGO").unwrap_or_else(|| "cargo".into());
                let ok = std::process::Command::new(cargo).args(["fmt", "--all"]).current_dir(&root).status().is_ok_and(|s| s.success());
                if !ok {
                    return Err("stripped, but `cargo fmt --all` failed: run it before committing".into());
                }
            }
            Ok(())
        }
        "-h" | "--help" | "help" => {
            println!("{USAGE}");
            Ok(())
        }
        other => Err(format!("unknown task {other:?}\n\n{USAGE}")),
    }
}

#[derive(Debug, Default)]
struct StripOpts {
    keep: Vec<String>,
    dry_run: bool,
    list: bool,
    root: Option<PathBuf>,
}

fn parse_strip(args: &[String]) -> Result<StripOpts, String> {
    let mut o = StripOpts::default();
    let mut chosen = false;
    let mut it = args.iter();
    while let Some(a) = it.next() {
        let mut value = |flag: &str| it.next().cloned().ok_or_else(|| format!("{flag} needs a value"));
        match a.as_str() {
            "--keep" => {
                o.keep.extend(value("--keep")?.split(',').map(str::trim).filter(|s| !s.is_empty()).map(String::from));
                chosen = true;
            }
            "--preset" => {
                let name = value("--preset")?;
                let p = strip::preset(&name).ok_or_else(|| format!("unknown preset {name:?} (try --list)"))?;
                o.keep.extend(p.iter().map(|s| s.to_string()));
                chosen = true;
            }
            "--root" => o.root = Some(PathBuf::from(value("--root")?)),
            "--dry-run" | "-n" => o.dry_run = true,
            "--list" => o.list = true,
            other => return Err(format!("unknown argument {other:?}\n\n{USAGE}")),
        }
    }
    if !chosen && !o.list {
        return Err(format!("pass --keep or --preset\n\n{USAGE}"));
    }
    Ok(o)
}

/// The workspace root: this crate lives in `<root>/xtask`.
fn workspace_root() -> Result<PathBuf, String> {
    let dir = PathBuf::from(env!("CARGO_MANIFEST_DIR"));
    dir.parent().map(PathBuf::from).ok_or_else(|| "no workspace root above xtask/".into())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn args(s: &str) -> Vec<String> {
        s.split_whitespace().map(String::from).collect()
    }

    #[test]
    fn keep_and_preset_merge() {
        let o = parse_strip(&args("--keep cli, --preset cli-only --dry-run")).expect("parse");
        assert!(o.dry_run);
        assert_eq!(o.keep, ["cli", "cli", "client"]);
    }

    #[test]
    fn requires_a_selection() {
        assert!(parse_strip(&args("--dry-run")).is_err());
        assert!(parse_strip(&args("--list")).expect("list").list);
        assert!(parse_strip(&args("--keep")).is_err());
        assert!(parse_strip(&args("--preset nope")).is_err());
    }
}
