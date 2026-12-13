#!/usr/bin/env python3
"""One way to release, in every tool made from this template.

    .claude/skills/new-tool/releases.py add DIR          # write the release files into a tool
    .claude/skills/new-tool/releases.py check [REPO...]  # compare the tools' main with the files here

`release/` holds RELEASING.md and the release workflow. `add` fills in this template's action pins.
`check` ignores pins, which Dependabot raises in each repository on its own, and lists every file that
differs; it needs `gh`. Without REPO it looks at the tools in TOOLS.
"""
import difflib
import re
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[3]
RELEASE = Path(__file__).resolve().parent / "release"
FILES = {"RELEASING.md": "RELEASING.md", "release.yml": ".github/workflows/release.yml"}
# Every tool with releases.
TOOLS = (
    "kaeawc/ci-setup",
    "kaeawc/ci-verdict",
    "kaeawc/lock-rules",
    "kaeawc/one-unit",
    "kaeawc/release-plan",
    "kaeawc/repo-rules",
)
PIN = r"@[0-9a-f]{40} # v[\d.]+"


def pins():
    text = "".join(p.read_text() for p in sorted((ROOT / ".github/workflows").glob("*.yml")))
    return dict(re.findall(rf"uses: ([\w./-]+)({PIN})", text))


def add(dest):
    if not (dest / "Cargo.toml").is_file():
        sys.exit(f"releases: {dest} isn't a tool: no Cargo.toml")
    known = pins()
    for src, rel in FILES.items():
        text = re.sub(r"\{\{action:([\w./-]+)\}\}", lambda m: m[1] + known[m[1]], (RELEASE / src).read_text())
        (dest / rel).parent.mkdir(parents=True, exist_ok=True)
        (dest / rel).write_text(text)
        print(f"wrote {dest / rel}")


def on_main(repo, path):
    """The file on the repository's main, or None if it has none. Any other failure ends the check."""
    r = subprocess.run(
        ["gh", "api", "-H", "Accept: application/vnd.github.raw", f"repos/{repo}/contents/{path}?ref=main"],
        stdin=subprocess.DEVNULL, capture_output=True, text=True,
    )
    if r.returncode == 0:
        return r.stdout
    if "HTTP 404" in r.stderr:
        return None
    sys.exit(f"releases: can't read {path} in {repo}: {r.stderr.strip()}")


def check(repos):
    different = False
    for repo in repos:
        for src, path in FILES.items():
            want = re.sub(r"\{\{action:([\w./-]+)\}\}", r"\1", (RELEASE / src).read_text())
            got = on_main(repo, path)
            have = None if got is None else re.sub(PIN, "", got)
            if have == want:
                continue
            different = True
            print(f"{repo}: {path} {'is missing' if have is None else 'differs'}")
            if have is not None:
                sys.stdout.writelines(difflib.unified_diff(
                    want.splitlines(True), have.splitlines(True), "the template's", f"{repo}'s", n=1))
    if different:
        sys.exit(1)
    print(f"releases: {len(repos)} tools release the same way")


def main():
    match sys.argv[1:]:
        case ["add", dest]:
            add(Path(dest))
        case ["check", *repos]:
            check(repos or TOOLS)
        case _:
            sys.exit(__doc__)


if __name__ == "__main__":
    main()
