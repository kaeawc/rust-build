#!/usr/bin/env bash
# Tests for the VM pool without a VM or GitHub: whose runs vm.py trusts, what `serve` does step by
# step, that ci.yml asks for the labels vm.py registers, and the check inside the VM.
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
tmp=$(mktemp -d "${TMPDIR:-/tmp}/vm-test.XXXXXX")
trap 'rm -rf "$tmp"' EXIT
fail() { echo "FAIL: $*" >&2; exit 1; }

python3 -I - "$here/vm.py" <<'E'
import copy
import importlib.util
import re
import sys
import unittest
from pathlib import Path

path = Path(sys.argv.pop(1))
spec = importlib.util.spec_from_file_location("vm", path)
vm = importlib.util.module_from_spec(spec)
spec.loader.exec_module(vm)
vm.log = lambda message: None
REPO, ME = "home/repo", "me"


def a_run(number=1, **changes):
    run = {
        "id": number, "run_attempt": 1, "status": "queued", "conclusion": None, "head_branch": "topic",
        "event": "pull_request", "path": vm.WORKFLOW,
        "repository": {"full_name": REPO}, "head_repository": {"full_name": REPO},
        "actor": {"login": ME}, "triggering_actor": {"login": ME},
    }
    return run | changes


class FakeGitHub:
    repo = REPO

    def __init__(self):
        self.all, self.hosted, self.made, self.forgotten, self.head = [], set(), [], [], "a" * 40
        self.broken = False

    def runs(self):
        return copy.deepcopy(self.all)

    def run(self, run_id):
        return next(run for run in self.all if run["id"] == run_id)

    def jobs(self, run):
        labels = ["ubuntu-latest"] if run["id"] in self.hosted else [vm.label(run, "lint")]
        return [{"status": "queued", "labels": labels}]

    def runner(self, run, job):
        if self.broken and job == "ci":
            raise RuntimeError("no")
        self.made.append(vm.label(run, job))
        return len(self.made), f"config-{job}"

    def forget(self, runner_id):
        self.forgotten.append(runner_id)

    def main(self):
        return self.head


class FakeLima:
    def __init__(self):
        self.booted, self.alive, self.started, self.at = 0, set(), {}, "a" * 12

    def commit(self):
        return self.at

    def build(self, commit, fresh):
        self.at = commit[:12]

    def boot(self):
        self.booted += 1
        self.alive.add(f"vm{self.booted}")
        return f"vm{self.booted}"

    def start_jobs(self, name, configs):
        self.started[name] = configs

    def delete(self, name):
        self.alive.remove(name)


class Trusted(unittest.TestCase):
    def test_only_my_pull_request_from_my_branch(self):
        self.assertTrue(vm.trusted(a_run(), REPO, ME))
        self.assertTrue(vm.trusted(a_run(path=vm.WORKFLOW + "@refs/pull/1/merge"), REPO, ME))
        for changes in (
            {"event": "push"},
            {"event": "pull_request_target"},
            {"path": ".github/workflows/other.yml"},
            {"repository": {"full_name": "someone/repo"}},
            {"head_repository": {"full_name": "someone/repo"}},
            {"head_repository": None},  # The fork was deleted.
            {"actor": {"login": "someone"}},
            {"triggering_actor": {"login": "someone"}},
        ):
            self.assertFalse(vm.trusted(a_run(**changes), REPO, ME), changes)


class Serve(unittest.TestCase):
    def setUp(self):
        self.github, self.lima = FakeGitHub(), FakeLima()
        self.pool = vm.Pool(self.github, self.lima, ME, lambda work: work())
        self.pool.step()

    def test_a_run_gets_its_own_vm_and_the_vm_goes_with_it(self):
        self.github.all = [a_run()]
        self.pool.step()
        self.assertEqual(list(self.lima.started), ["vm1"])
        self.assertEqual(list(self.lima.started["vm1"]), list(vm.JOBS))
        self.assertEqual(self.lima.alive, {"vm1", "vm2"})
        self.pool.step()
        self.assertEqual(len(self.github.made), len(vm.JOBS))
        self.github.all[0] |= {"status": "completed", "conclusion": "success"}
        self.pool.step()
        self.assertEqual(self.lima.alive, {"vm2"})
        self.assertEqual(len(self.github.forgotten), len(vm.JOBS))

    def test_no_runner_for_a_run_that_is_not_trusted(self):
        self.github.all = [a_run(head_repository={"full_name": "someone/repo"})]
        self.pool.step()
        self.assertEqual((self.github.made, self.lima.started), ([], {}))

    def test_no_runner_for_a_run_on_githubs_machines(self):
        self.github.all, self.github.hosted = [a_run()], {1}
        self.pool.step()
        self.assertEqual(self.github.made, [])

    def test_a_run_started_again_gets_a_new_vm(self):
        self.github.all = [a_run()]
        self.pool.step()
        self.github.all[0]["run_attempt"] = 2
        self.pool.step()
        self.assertEqual(list(self.lima.started), ["vm1", "vm2"])
        self.assertIn("vm-1-2-test", self.github.made)
        self.assertNotIn("vm1", self.lima.alive)

    def test_at_most_max_runs_at_once(self):
        self.github.all = [a_run(number) for number in range(1, 5)]
        for _ in range(4):
            self.pool.step()
        self.assertEqual(len(self.pool.busy), vm.MAX_RUNS)
        self.assertEqual(len(self.lima.alive), vm.MAX_RUNS + 1)

    def test_a_failure_to_register_leaves_no_vm_behind(self):
        self.github.all, self.github.broken = [a_run()], True
        self.pool.step()
        self.assertEqual(self.pool.busy, {})
        self.assertEqual(self.lima.alive, {"vm2"})
        self.assertEqual(len(self.github.forgotten), len(vm.JOBS) - 1)
        self.github.broken = False
        self.pool.step()
        self.assertEqual(list(self.lima.started), ["vm2"])

    def test_the_base_follows_main_and_the_spare_follows_the_base(self):
        self.github.head = "b" * 40
        self.pool.step(now=vm.REFRESH_SECONDS - 1)
        self.assertEqual(self.lima.at, "a" * 12)
        self.pool.step(now=vm.REFRESH_SECONDS)
        self.assertEqual(self.lima.at, "b" * 12)
        self.pool.step(now=vm.REFRESH_SECONDS + 1)
        self.assertEqual(self.lima.alive, {"vm2"})


class Workflow(unittest.TestCase):
    def test_ci_yml_asks_for_the_labels_that_vm_py_registers(self):
        text = (path.parents[2] / vm.WORKFLOW).read_text()
        self.assertEqual(
            re.findall(r"format\('vm-\{0\}-\{1\}-(\w+)', github\.run_id, github\.run_attempt\)", text), list(vm.JOBS)
        )
        # Every job that can reach the pool has the whole condition.
        guard = (
            "vars.LINUX_VM_POOL && vars.LINUX_VM_POOL == github.event.pull_request.user.login"
            " && github.event.pull_request.head.repo.full_name == github.repository && format("
        )
        self.assertEqual(text.count(guard), len(vm.JOBS))
        self.assertEqual(text.count("LINUX_VM_POOL"), 2 * len(vm.JOBS))


unittest.main(argv=["vm.py"], verbosity=0)
E

# The check inside the VM, as provision.sh writes it.
awk '/job-started <<H$/ { on = 1; next } on && /^H$/ { exit } on' "$here/../../ci/vm/provision.sh" >"$tmp/body"
[[ -s "$tmp/body" ]] || fail "no job-started in provision.sh"
{ echo 'repo=home/repo login=me; cat <<H'; cat "$tmp/body"; echo H; } >"$tmp/write"
bash "$tmp/write" | sed "s|/usr/bin/jq|$(command -v jq)|" >"$tmp/job-started"
event() { printf '{"repository":{"full_name":"home/repo"},"sender":{"login":"%s"},"pull_request":{"user":{"login":"%s"},"head":{"repo":{"full_name":"%s"}}}}' "$@" >"$tmp/event"; }
started() { GITHUB_EVENT_PATH="$tmp/event" bash "$tmp/job-started" >"$tmp/out"; }
event me me home/repo
started || fail "job-started refused the owner's pull request"
for who in "me me someone/repo" "me someone home/repo" "someone me home/repo"; do
  read -r -a args <<<"$who"
  event "${args[@]}"
  if started; then fail "job-started let through: $who"; fi
  grep -q '^::error' "$tmp/out" || fail "job-started gave no reason"
done
echo '{"ref":"refs/heads/main"}' >"$tmp/event"
if started; then fail "job-started let a push through"; fi

# The pins are the VM's: nothing to install. A changed pin installs once.
mkdir -p "$tmp/repo/scripts/ci" "$tmp/repo/ci"
cp "$here/vm-tools.sh" "$tmp/repo/scripts/ci/"
touch "$tmp/repo/rust-toolchain.toml" "$tmp/repo/ci/tools.txt" "$tmp/repo/ci/tools.sha256"
printf '#!/bin/sh\necho "$@" >>"%s/installs"\n' "$tmp" >"$tmp/repo/scripts/cloud-env-setup.sh"
chmod +x "$tmp/repo/scripts/cloud-env-setup.sh"
if command -v flock >/dev/null && command -v sha256sum >/dev/null; then
  tools() { VM_TOOLS_STAMP="$tmp/stamp" "$tmp/repo/scripts/ci/vm-tools.sh" "$@"; }
  tools --stamp && tools
  [[ ! -e "$tmp/installs" ]] || fail "vm-tools installed pins the VM has"
  echo new >"$tmp/repo/ci/tools.txt"
  tools && tools
  [[ "$(cat "$tmp/installs")" == "--strict --no-warm" ]] || fail "vm-tools: a changed pin should install once"
fi
echo "vm.py: ok"
