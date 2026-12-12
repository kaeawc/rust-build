//! Test support that leaves nothing behind: a temp dir removed on drop, and child processes
//! started in their own process group and stopped as a group.
//!
//! A test that panics still drops its guards, so a failure no longer leaks a directory or a
//! process. `scripts/leak-check.sh` checks a whole test run for leaks (AGENTS.md, "Tests leave
//! nothing behind").

use std::io;
use std::path::{Path, PathBuf};
use std::process::{Child, Command, Output};
use std::sync::atomic::{AtomicU32, Ordering};

/// Every temp dir made here starts with this, so `scripts/leak-check.sh` can find leaks.
pub const PREFIX: &str = "rb-";

/// A fresh, empty directory under the system temp dir, removed with its contents on drop.
#[derive(Debug)]
pub struct TempDir {
    path: PathBuf,
}

impl TempDir {
    /// Creates `<temp>/rb-<name>-<pid>-<n>`. `n` counts per process, so two tests with the same
    /// `name` in one test binary don't share a directory.
    pub fn new(name: &str) -> io::Result<Self> {
        static NEXT: AtomicU32 = AtomicU32::new(0);
        let n = NEXT.fetch_add(1, Ordering::Relaxed);
        let path = std::env::temp_dir().join(format!("{PREFIX}{name}-{}-{n}", std::process::id()));
        // A directory left by a crashed run whose pid was reused: start empty.
        match std::fs::remove_dir_all(&path) {
            Err(e) if e.kind() != io::ErrorKind::NotFound => return Err(e),
            _ => {}
        }
        std::fs::create_dir_all(&path)?;
        Ok(Self { path })
    }

    pub fn path(&self) -> &Path {
        &self.path
    }
}

/// So a guard goes wherever a `&Path` does: `dir.join("f")`, `fn f(dir: &Path)` called as `f(&dir)`.
impl std::ops::Deref for TempDir {
    type Target = Path;

    fn deref(&self) -> &Path {
        &self.path
    }
}

impl AsRef<Path> for TempDir {
    fn as_ref(&self) -> &Path {
        &self.path
    }
}

impl Drop for TempDir {
    fn drop(&mut self) {
        // Best effort: a drop can't fail, and the leak check reports what's left.
        let _ = std::fs::remove_dir_all(&self.path);
    }
}

/// A child started by [`spawn_group`]. Dropping it kills the child and everything it started,
/// then reaps the child.
#[derive(Debug)]
pub struct GroupChild {
    child: Option<Child>,
}

/// Spawns `cmd` as the leader of a new process group (Unix). A shell script that starts a
/// grandchild and is then stopped no longer orphans the grandchild: the whole group goes.
///
/// On other hosts the child is spawned normally and only it is killed on drop (a Windows Job
/// Object needs `unsafe`, which belongs in a boundary crate; see docs/unsafe-boundaries.md).
pub fn spawn_group(cmd: &mut Command) -> io::Result<GroupChild> {
    sys::new_group(cmd);
    Ok(GroupChild { child: Some(cmd.spawn()?) })
}

impl GroupChild {
    /// The child, to take its pipes or check on it.
    pub fn child(&mut self) -> &mut Child {
        self.child.as_mut().expect("present until consumed or dropped")
    }

    pub fn id(&self) -> u32 {
        self.child.as_ref().expect("present until consumed or dropped").id()
    }

    /// Waits for the child to exit and collects its output, then stops whatever it left running
    /// in its group.
    pub fn wait_with_output(mut self) -> io::Result<Output> {
        let child = self.child.take().expect("present until consumed or dropped");
        let pgid = child.id();
        let out = child.wait_with_output();
        sys::kill_group(pgid);
        out
    }

    /// Kills the group and reaps the child.
    pub fn kill(mut self) -> io::Result<()> {
        self.stop()
    }

    fn stop(&mut self) -> io::Result<()> {
        let Some(mut child) = self.child.take() else { return Ok(()) };
        sys::kill_group(child.id());
        // Covers hosts without groups, and a group kill that couldn't run.
        let _ = child.kill();
        child.wait().map(drop)
    }
}

impl Drop for GroupChild {
    fn drop(&mut self) {
        let _ = self.stop();
    }
}

#[cfg(unix)]
mod sys {
    use std::os::unix::process::CommandExt as _;
    use std::process::{Command, Stdio};

    pub(crate) fn new_group(cmd: &mut Command) {
        cmd.process_group(0);
    }

    /// `kill -KILL -- -<pgid>`: std has no safe killpg, and the workspace forbids `unsafe`.
    /// An empty group (everything already exited) is not an error.
    #[expect(
        clippy::disallowed_methods,
        reason = "std has no safe killpg and the workspace forbids `unsafe`; test-only, once per stopped group"
    )]
    pub(crate) fn kill_group(pgid: u32) {
        let _ = Command::new("kill")
            .args(["-KILL", "--", &format!("-{pgid}")])
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .status();
    }
}

#[cfg(not(unix))]
mod sys {
    use std::process::Command;

    pub(crate) fn new_group(_: &mut Command) {}

    pub(crate) fn kill_group(_: u32) {}
}

#[cfg(test)]
#[cfg_attr(unix, expect(clippy::disallowed_methods, reason = "the group tests spawn a shell that starts a grandchild"))]
mod tests {
    use super::*;

    #[test]
    fn temp_dir_is_fresh_unique_and_removed_on_drop() {
        let a = TempDir::new("testkit").expect("a");
        let b = TempDir::new("testkit").expect("b");
        assert_ne!(a.path(), b.path());
        assert!(a.path().file_name().and_then(|n| n.to_str()).is_some_and(|n| n.starts_with(PREFIX)));
        std::fs::create_dir_all(a.join("x/y")).expect("nested");
        std::fs::write(a.join("x/y/f"), b"data").expect("write");
        let path = a.path().to_path_buf();
        drop(a);
        assert!(!path.exists(), "{} survived its guard", path.display());
        assert!(b.path().is_dir());
    }

    #[test]
    fn temp_dir_is_removed_when_the_test_panics() {
        let path = std::panic::catch_unwind(|| {
            let dir = TempDir::new("testkit-panic").expect("dir");
            std::fs::write(dir.join("f"), b"data").expect("write");
            std::panic::panic_any(dir.path().to_path_buf());
        })
        .expect_err("panics")
        .downcast::<PathBuf>()
        .expect("payload is the path");
        assert!(!path.exists(), "{} survived a panic", path.display());
    }

    /// The simee bug (#69): a fake tool `sh -c 'cat > /dev/null'` is stopped by pid and its
    /// `cat` child is orphaned. With a group, the grandchild goes too.
    #[cfg(unix)]
    #[test]
    fn dropping_the_group_stops_a_grandchild() {
        use std::io::BufRead as _;
        let (closed, holder) = closed_when_holders_exit();
        let mut child = spawn_group(
            Command::new("sh").args(["-c", "sleep 600 & echo started; wait"]).stdout(std::process::Stdio::piped()).stderr(holder),
        )
        .expect("spawn");
        let mut line = String::new();
        std::io::BufReader::new(child.child().stdout.take().expect("stdout")).read_line(&mut line).expect("read");
        assert_eq!(line.trim(), "started");
        drop(child);
        assert!(closed(), "the grandchild outlived the group");
    }

    #[cfg(unix)]
    #[test]
    fn wait_with_output_stops_what_the_child_left_behind() {
        let (closed, holder) = closed_when_holders_exit();
        // The shell exits at once and leaves `sleep` running in its group.
        let child = spawn_group(
            Command::new("sh").args(["-c", "sleep 600 >/dev/null & echo done"]).stdout(std::process::Stdio::piped()).stderr(holder),
        )
        .expect("spawn");
        let out = child.wait_with_output().expect("output");
        assert_eq!(String::from_utf8_lossy(&out.stdout).trim(), "done");
        assert!(closed(), "the grandchild outlived wait_with_output");
    }

    /// A pipe whose write end goes to the child as stderr, which a background job keeps (unlike
    /// stdin). Every process holding it must exit before the read end sees EOF, so the returned
    /// check waits on that event. Bounded, so a leak fails the test instead of hanging it.
    #[cfg(unix)]
    fn closed_when_holders_exit() -> (impl FnOnce() -> bool, std::process::Stdio) {
        use std::io::Read as _;
        let (mut reader, writer) = std::io::pipe().expect("pipe");
        let closed = move || {
            let (tx, rx) = std::sync::mpsc::channel();
            std::thread::spawn(move || {
                let mut sink = Vec::new();
                let _ = tx.send(reader.read_to_end(&mut sink).is_ok());
            });
            rx.recv_timeout(std::time::Duration::from_secs(30)).unwrap_or(false)
        };
        (closed, writer.into())
    }
}
