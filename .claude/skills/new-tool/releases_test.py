#!/usr/bin/env python3
"""Tests for releases.py's `pin` and `table`, offline: each way a repository pins a tool, as the
repositories write them today. And for files/scripts/bump-scope.py, which CI runs on the release's bump
pull request. Run by scripts/template/new-tool-check.sh."""

import importlib.util
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

import releases

# No __pycache__ in files/: scaffold.py copies everything there into a new tool.
sys.dont_write_bytecode = True
_spec = importlib.util.spec_from_file_location("bump_scope", Path(__file__).parent / "files/scripts/bump-scope.py")
bump_scope = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(bump_scope)

SHA = "a" * 64
TOOLS_TXT = """\
# tool                 version   crate
cargo-nextest          0.9.152
lock-rules             0.2.0     -
repo-rules             0.2.0     -
"""
TOOLS_SHA256 = f"""\
{SHA}  actionlint_1.7.12_linux_amd64.tar.gz
{SHA}  lock-rules-x86_64-unknown-linux-musl-v0.1.0.tar.gz
{"b" * 64}  lock-rules-x86_64-unknown-linux-musl-v0.2.0.tar.gz
{"c" * 64}  lock-rules-aarch64-apple-darwin-v0.2.0.tar.gz
{"d" * 64}  repo-rules-x86_64-unknown-linux-musl-v0.2.0.tar.gz
"""


class Pinned(unittest.TestCase):
    def test_copies_the_named_tools_lines_and_only_their_pinned_archives(self):
        txt, sums = releases.pinned(TOOLS_TXT, TOOLS_SHA256, ["repo-rules", "lock-rules"])
        self.assertTrue(txt.startswith(releases.PINNED_HEADER))
        self.assertEqual(txt.removeprefix(releases.PINNED_HEADER), "lock-rules             0.2.0     -\nrepo-rules             0.2.0     -\n")
        self.assertEqual(sums.removeprefix(releases.PINNED_HEADER).split(), [
            "b" * 64, "lock-rules-x86_64-unknown-linux-musl-v0.2.0.tar.gz",
            "c" * 64, "lock-rules-aarch64-apple-darwin-v0.2.0.tar.gz",
            "d" * 64, "repo-rules-x86_64-unknown-linux-musl-v0.2.0.tar.gz",
        ])

    def test_a_tool_the_template_does_not_pin_is_an_error(self):
        with self.assertRaises(SystemExit):
            releases.pinned(TOOLS_TXT, TOOLS_SHA256, ["one-unit"])

    def test_a_version_without_an_archive_is_an_error(self):
        with self.assertRaises(SystemExit):
            releases.pinned("repo-rules 0.3.0 -\n", TOOLS_SHA256, ["repo-rules"])


class CannotPlan(unittest.TestCase):
    def test_a_tool_that_pins_release_plan_can_plan(self):
        self.assertIsNone(releases.cannot_plan(True, "release-plan 0.3.0 -\n"))

    def test_without_pinned_binary_or_a_release_plan_line_it_cannot(self):
        self.assertIn("pinned-binary.sh", releases.cannot_plan(False, "release-plan 0.3.0 -\n"))
        self.assertIn("no release-plan", releases.cannot_plan(True, None))
        self.assertIn("no release-plan", releases.cannot_plan(True, TOOLS_TXT + "# release-plan 0.3.0 -\n"))


class CannotBump(unittest.TestCase):
    def test_a_ci_yml_with_the_scope_job_can_bump(self):
        self.assertIsNone(releases.cannot_bump("          script=$(git show HEAD^1:scripts/bump-scope.py)\n"))

    def test_without_ci_yml_or_its_scope_job_it_cannot(self):
        self.assertIn("no .github/workflows/ci.yml", releases.cannot_bump(None))
        self.assertIn("no `scope` job", releases.cannot_bump("jobs:\n  rust:\n"))


MANIFEST = """\
[package]
name = "my-tool"
version = "{}"
edition = "2024"

[dependencies]
clap = {{ version = "4" }}
"""
LOCK = """\
version = 4

[[package]]
name = "clap"
version = "4.5.0"

[[package]]
name = "my-tool"
version = "{}"
dependencies = [
 "clap",
]
"""
README = """\
# my-tool

    cargo binstall my-tool@{}

Answers in under a second.
"""


def bump(path, old, new, status="M", modes=("100644", "100644")):
    return (status, path, *modes, old, new)


class BumpScope(unittest.TestCase):
    def the_bump(self):
        return [
            bump("Cargo.toml", MANIFEST.format("0.4.0"), MANIFEST.format("0.4.1")),
            bump("Cargo.lock", LOCK.format("0.4.0"), LOCK.format("0.4.1")),
            bump("README.md", README.format("0.3.0"), README.format("0.4.0")),
            bump("binary.json", '{"version": "0.3.0"}\n', '{"version": "0.4.0"}\n'),
            bump("CHANGELOG.md", "", "## 0.4.0\n- a fix\n", status="A"),
            bump("changelog.d/fix.fixed.md", "- a fix\n", "", status="D"),
        ]

    def test_only_versions_is_only_a_bump(self):
        self.assertIsNone(bump_scope.why_not(self.the_bump(), "my-tool"))

    def test_another_file_is_a_full_run(self):
        changes = [*self.the_bump(), bump("src/main.rs", "fn main() {}\n", "fn main() { evil() }\n")]
        self.assertIn("src/main.rs", bump_scope.why_not(changes, "my-tool"))

    def test_another_line_in_cargo_toml_is_a_full_run(self):
        old = MANIFEST.format("0.4.0")
        for new in (
            old.replace('clap = { version = "4" }', 'clap = { version = "5" }'),
            old.replace('version = "0.4.0"', 'version = "0.4.1"') + 'build = "build.rs"\n',
            old.replace('edition = "2024"', 'version = "9.9.9"'),
        ):
            self.assertIn("Cargo.toml", bump_scope.why_not([bump("Cargo.toml", old, new)], "my-tool"))

    def test_a_dependency_under_an_indented_table_header_is_a_full_run(self):
        # Right under [package], so a reader that only knows unindented headers takes it for [package].
        manifest = '[package]\nname = "my-tool"\nversion = "{}"\n  [dependencies.serde]\nversion = "{}"\n'
        old, new = manifest.format("0.4.0", "1.0.0"), manifest.format("0.4.1", "1.0.200")
        self.assertIn("Cargo.toml", bump_scope.why_not([bump("Cargo.toml", old, new)], "my-tool"))
        # The same file with only the package's version moved is a bump.
        self.assertIsNone(bump_scope.why_not([bump("Cargo.toml", old, manifest.format("0.4.1", "1.0.0"))], "my-tool"))

    def test_a_version_that_isnt_x_y_z_is_a_full_run(self):
        for version in ("0.4.1-evil", "latest", "0.4", "0.4.1 ", "00.4.1"):
            with self.subTest(version=version):
                manifest = bump("Cargo.toml", MANIFEST.format("0.4.0"), MANIFEST.format(version))
                self.assertIn("Cargo.toml", bump_scope.why_not([manifest], "my-tool"))
                lock = bump("Cargo.lock", LOCK.format("0.4.0"), LOCK.format(version))
                self.assertIn("Cargo.lock", bump_scope.why_not([lock], "my-tool"))

    def test_a_workspace_package_version_is_a_bump(self):
        old = '[workspace]\nmembers = ["."]\n\n[workspace.package]\nversion = "0.4.0"\n\n' + MANIFEST.format("0.4.0")
        new = old.replace('"0.4.0"', '"0.4.1"')
        self.assertIsNone(bump_scope.why_not([bump("Cargo.toml", old, new)], "my-tool"))

    def test_a_cargo_toml_that_doesnt_parse_is_a_full_run(self):
        old = MANIFEST.format("0.4.0")
        self.assertIn("Cargo.toml", bump_scope.why_not([bump("Cargo.toml", old, old + "[package\n")], "my-tool"))

    def test_another_entry_in_cargo_lock_is_a_full_run(self):
        old = LOCK.format("0.4.0")
        for new in (
            LOCK.format("0.4.1").replace(' "clap",\n', ' "clap",\n "serde",\n'),
            LOCK.format("0.4.1") + '\n[[package]]\nname = "serde"\nversion = "1.0.0"\n',
            LOCK.format("0.4.1").replace('version = 4\n', 'version = 3\n'),
        ):
            self.assertIn("Cargo.lock", bump_scope.why_not([bump("Cargo.lock", old, new)], "my-tool"))

    def test_another_crate_in_cargo_lock_is_a_full_run(self):
        old = LOCK.format("0.4.0")
        new = old.replace('version = "4.5.0"', 'version = "4.6.0"')
        self.assertIn("Cargo.lock", bump_scope.why_not([bump("Cargo.lock", old, new)], "my-tool"))

    def test_a_readme_line_that_changes_more_than_its_version_is_a_full_run(self):
        old = README.format("0.3.0")
        new = old.replace("my-tool@0.3.0", "other@0.4.0")
        self.assertIn("README.md", bump_scope.why_not([bump("README.md", old, new)], "my-tool"))

    def test_a_mode_change_or_a_new_file_is_a_full_run(self):
        self.assertIsNotNone(bump_scope.why_not([bump("README.md", "a\n", "a\n", modes=("100644", "100755"))], "my-tool"))
        self.assertIsNotNone(bump_scope.why_not([bump("Cargo.toml", "", "x", status="A")], "my-tool"))
        self.assertIsNotNone(bump_scope.why_not([bump("changelog.d/sub/x.md", "", "x", status="A")], "my-tool"))

    def test_nothing_is_not_a_bump(self):
        self.assertIsNotNone(bump_scope.why_not([], "my-tool"))

    def test_the_script_on_a_git_history(self):
        script = Path(__file__).parent / "files/scripts/bump-scope.py"
        with tempfile.TemporaryDirectory(prefix="new-tool-bump-scope-") as d:
            git = ["git", "-C", d, "-c", "user.name=t", "-c", "user.email=t@example.invalid", "-c", "commit.gpgsign=false"]

            def commit(files, message):
                for name, text in files.items():
                    (Path(d) / name).parent.mkdir(parents=True, exist_ok=True)
                    (Path(d) / name).write_text(text)
                subprocess.run([*git, "add", "-A"], check=True)
                subprocess.run([*git, "commit", "-qm", message], check=True)

            def scope(base, head):
                out = subprocess.run(["python3", "-I", str(script), base, head], cwd=d, check=True, capture_output=True, text=True)
                return out.stdout.strip()

            subprocess.run(["git", "init", "-q", d], check=True)
            commit({"Cargo.toml": MANIFEST.format("0.4.0"), "Cargo.lock": LOCK.format("0.4.0"), "README.md": README.format("0.3.0"), "src/main.rs": "fn main() {}\n"}, "base")
            commit({"Cargo.toml": MANIFEST.format("0.4.1"), "Cargo.lock": LOCK.format("0.4.1"), "README.md": README.format("0.4.0")}, "bump")
            self.assertEqual(scope("HEAD^1", "HEAD"), "only=true")
            commit({"src/main.rs": "fn main() { evil() }\n"}, "more")
            self.assertEqual(scope("HEAD~2", "HEAD"), "only=false")


class Uses(unittest.TestCase):
    def test_a_tools_txt_line(self):
        self.assertEqual(releases.uses([TOOLS_TXT], "repo-rules"), {"0.2.0"})

    def test_a_commented_line_or_a_longer_name_is_not_a_pin(self):
        self.assertEqual(releases.uses(["# repo-rules 0.2.0\nmy-repo-rules 0.1.0\n"], "repo-rules"), set())

    def test_a_list_of_name_version_sha256(self):
        text = f"          done <<'TOOLS'\n          lock-rules 0.3.0 {SHA}\n          TOOLS\n"
        self.assertEqual(releases.uses([text], "lock-rules"), {"0.3.0"})

    def test_an_install_scripts_arguments(self):
        text = f"          scripts/install-tool.sh release-plan 0.2.0 {SHA}\n"
        self.assertEqual(releases.uses([text], "release-plan"), {"0.2.0"})

    def test_a_release_download_url(self):
        text = f"scripts/install-tool.sh repo-rules {SHA} \\\n  https://github.com/o/repo-rules/releases/download/v0.3.0/repo-rules-x86_64-unknown-linux-musl-v0.3.0.tar.gz\n"
        self.assertEqual(releases.uses([text], "repo-rules"), {"0.3.0"})

    def test_an_action_with_its_version_or_only_a_commit(self):
        sha = "1c8b2a2177016a0659cbd1f4195477ceb609ba4c"
        self.assertEqual(releases.uses([f"      - uses: o/ci-setup@{sha} # 0.2.0\n"], "ci-setup"), {"0.2.0"})
        self.assertEqual(releases.uses([f"      - uses: o/ci-setup@{sha} # v0.2.0\n"], "ci-setup"), {"0.2.0"})
        self.assertEqual(releases.uses([f"        uses: o/ci-verdict/red-main@{sha} # main after 0.3.0\n"], "ci-verdict"), {"commit 1c8b2a2"})
        self.assertEqual(releases.uses([f"      - uses: o/ci-setup@{sha}\n"], "ci-setup"), {"commit 1c8b2a2"})

    def test_two_files_at_two_versions(self):
        self.assertEqual(releases.uses([TOOLS_TXT, f"lock-rules 0.3.0 {SHA}"], "lock-rules"), {"0.2.0", "0.3.0"})


class ReadRepo(unittest.TestCase):
    def test_a_repository_it_cannot_read_is_an_error_not_a_row_that_uses_nothing(self):
        with self.assertRaises(SystemExit) as e:
            releases.read_repo("kaeawc/gone", api=lambda *args: None)
        self.assertIn("can't read kaeawc/gone", str(e.exception.code))

    def test_a_file_it_cannot_read_is_an_error(self):
        answers = {"tree": "ci/tools.txt\nREADME.md\n"}
        api = lambda *args: answers["tree"] if "trees" in args[0] else None
        with self.assertRaises(SystemExit):
            releases.read_repo("kaeawc/x", api=api)

    def test_reads_only_the_files_that_may_pin_a_tool(self):
        seen = []

        def api(*args):
            if "trees" in args[0]:
                return "ci/tools.txt\nREADME.md\n.github/workflows/ci.yml\n"
            seen.append(args[-1])
            return "text"

        self.assertEqual(releases.read_repo("kaeawc/x", api=api), ["text", "text"])
        self.assertEqual(seen, ["repos/kaeawc/x/contents/ci/tools.txt", "repos/kaeawc/x/contents/.github/workflows/ci.yml"])


class Table(unittest.TestCase):
    def test_the_table(self):
        files = {
            "o/rust-build": [TOOLS_TXT, "uses: o/ci-setup@1c8b2a2177016a0659cbd1f4195477ceb609ba4c # 0.2.0"],
            "o/repo-rules": [f"lock-rules 0.5.1 {SHA}", "repo-rules 0.1.0 -"],
            "o/ci-setup": [""],
        }
        latest = {"ci-setup": "0.2.0", "lock-rules": "0.5.1", "repo-rules": "0.3.0", "one-unit": "0.2.0", "ci-verdict": "0.3.0", "release-plan": None}
        self.assertEqual(releases.table(files, latest), (
            "| | Uses | Doesn't use yet |\n"
            "| --- | --- | --- |\n"
            "| rust-build | ci-setup 0.2.0, lock-rules 0.2.0 (latest 0.5.1), repo-rules 0.2.0 (latest 0.3.0) | ci-verdict, one-unit, release-plan |\n"
            "| repo-rules | lock-rules 0.5.1 | ci-setup, ci-verdict, one-unit, release-plan |\n"
            "| ci-setup | none | ci-verdict, lock-rules, one-unit, release-plan, repo-rules |\n"
        ))

    def test_a_cell_names_what_is_newer(self):
        self.assertEqual(releases.cell("t", {"0.2.0", "0.10.0"}, "0.10.0"), "t 0.2.0/0.10.0 (latest 0.10.0)")
        self.assertEqual(releases.cell("t", {"commit abc1234"}, "0.1.0"), "t commit abc1234 (latest 0.1.0)")
        self.assertEqual(releases.cell("t", {"0.1.0"}, None), "t 0.1.0 (no release)")


if __name__ == "__main__":
    unittest.main()
