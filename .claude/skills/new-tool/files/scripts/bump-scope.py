#!/usr/bin/env python3
"""Is a pull request only a release's version bump? CI's `scope` job asks it of the Release workflow's bump
pull request (branch `release-bump`), and skips the build when the answer is yes.

    python3 -I scripts/bump-scope.py BASE HEAD    # prints only=true or only=false, and why on stderr

After a release, that pull request moves `main` to the next version. While it is open the release holds its lock,
so it must not wait for a green `main`: its `ci` judges only its own diff. That is yes only when every change is
one of these, and no file changes its mode:

- `Cargo.toml`: the `version` line of `[package]` or `[workspace.package]`;
- `Cargo.lock`: the `version` line of this package's own entry;
- `README.md`: lines that differ only in their version numbers (the install pins);
- `binary.json`, `CHANGELOG.md` and `changelog.d/*.md`: anything.

Anything else is no, and CI runs in full.
"""
import re
import subprocess
import sys
import tomllib

SEMVER = re.compile(r"\d+\.\d+\.\d+(?:-[0-9A-Za-z.-]+)?")
VERSION = re.compile(r'version = "[^"\n]*"')
FREE = ("binary.json", "CHANGELOG.md")


def changed(old, new):
    """The pairs of lines that differ, or None when a line was added or removed."""
    a, b = old.splitlines(), new.splitlines()
    if len(a) != len(b):
        return None
    return [(i, x, y) for i, (x, y) in enumerate(zip(a, b)) if x != y]


def manifest_ok(old, new):
    pairs = changed(old, new)
    if pairs is None:
        return False
    section = {}
    current = ""
    for i, line in enumerate(new.splitlines()):
        if line.startswith("["):
            current = line.strip()
        section[i] = current
    return all(
        VERSION.fullmatch(x) and VERSION.fullmatch(y) and section[i] in ("[package]", "[workspace.package]")
        for i, x, y in pairs
    )


def lock_ok(old, new, name):
    pairs = changed(old, new)
    if pairs is None:
        return False
    lines = new.splitlines()
    own = f'name = "{name}"'
    return all(VERSION.fullmatch(x) and VERSION.fullmatch(y) and i > 0 and lines[i - 1] == own for i, x, y in pairs)


def readme_ok(old, new):
    pairs = changed(old, new)
    return pairs is not None and all(SEMVER.sub("V", x) == SEMVER.sub("V", y) for _, x, y in pairs)


def why_not(changes, name):
    """None if `changes` are only a version bump, else the first reason they aren't. Each change is
    (status, path, old mode, new mode, old text, new text), as `git diff --raw` lists them."""
    if not changes:
        return "it changes nothing"
    for status, path, old_mode, new_mode, old, new in changes:
        if path in FREE or (path.startswith("changelog.d/") and path.endswith(".md") and "/" not in path[12:]):
            if status in "AMD" and (status != "M" or old_mode == new_mode):
                continue
            return f"{path}: {status} with mode {old_mode} -> {new_mode}"
        if status != "M" or old_mode != new_mode:
            return f"{path}: {status}"
        if path == "Cargo.toml" and manifest_ok(old, new):
            continue
        if path == "Cargo.lock" and name and lock_ok(old, new, name):
            continue
        if path == "README.md" and readme_ok(old, new):
            continue
        return f"{path}: a change that isn't a version"
    return None


def git(*args):
    return subprocess.run(["git", *args], check=True, capture_output=True, text=True, errors="replace").stdout


def show(rev, path, status, side):
    if (side == "old" and status == "A") or (side == "new" and status == "D"):
        return ""
    return git("show", f"{rev}:{path}")


def main():
    if len(sys.argv) != 3:
        sys.exit(__doc__)
    base, head = sys.argv[1:]
    changes = []
    fields = git("diff", "--raw", "--no-renames", "-z", base, head).split("\0")
    for meta, path in zip(fields[0:-1:2], fields[1::2]):
        old_mode, new_mode, _, _, status = meta.removeprefix(":").split()
        changes.append((status[0], path, old_mode, new_mode, show(base, path, status[0], "old"), show(head, path, status[0], "new")))
    try:
        name = tomllib.loads(git("show", f"{head}:Cargo.toml"))["package"]["name"]
    except (subprocess.CalledProcessError, KeyError, tomllib.TOMLDecodeError):
        name = None
    why = why_not(changes, name)
    print(f"only={'false' if why else 'true'}")
    print(f"bump-scope: {why or 'only the version moves'}", file=sys.stderr)


if __name__ == "__main__":
    main()
