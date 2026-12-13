#!/usr/bin/env python3
"""Run your own pull requests' fast checks in throwaway Linux VMs on this Mac (docs/ci.md).

    scripts/ci/vm.py bake      build the base VM: tools, a runner per job, main's build (minutes)
    scripts/ci/vm.py serve     serve jobs until Ctrl-C: turns the pool on, and off when it ends
    scripts/ci/vm.py off       turn the pool off from anywhere; new runs use GitHub's machines
    scripts/ci/vm.py status    the base, the VMs, and whether the pool is on
    scripts/ci/vm.py bench     time the pull request jobs' commands in a clone, without GitHub
    scripts/ci/vm.py delete    delete every VM of the pool, the base included

One VM serves one run of ci.yml and is deleted when the run ends. A VM gets just-in-time runners,
each good for one job with a label that names the run, and only after the run passed `trusted`: a
pull request from a branch of this repository, started by you. The VM sees no file, port or network
of the Mac, and a job has no root in it. Needs Lima, and `gh` signed in as an admin of the repository.
"""

import argparse
import json
import os
import re
import signal
import subprocess
import sys
import threading
import time
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
WORKFLOW = ".github/workflows/ci.yml"
# ci.yml's jobs that run on pull requests; each has its directory in the base (ci/vm/warm.sh).
JOBS = ("fmt", "scripts", "lint", "deny", "semver", "test", "ci")
VARIABLE = "LINUX_VM_POOL"
MAX_RUNS = 2  # VMs running jobs at once, each 8 CPUs and 12 GiB; one more waits, booted.
POLL_SECONDS = 2
REFRESH_SECONDS = 600  # At most this often, the base catches up with main while nothing runs.
COMPILE_SLOT = ROOT / ".claude/skills/dogfood/compile-slot"


def log(message):
    print(time.strftime("%H:%M:%S"), message, flush=True)


def trusted(run, repo, login):
    """May this workflow run's code run on this Mac? Everything here is GitHub's word, not the run's."""
    return (
        run["event"] == "pull_request"
        and run["path"].split("@")[0] == WORKFLOW
        and run["repository"]["full_name"] == repo
        and (run["head_repository"] or {}).get("full_name") == repo
        and run["actor"]["login"] == login
        and run["triggering_actor"]["login"] == login
    )


def label(run, job):
    """ci.yml's `runs-on` builds the same string."""
    return f"vm-{run['id']}-{run['run_attempt']}-{job}"


def waits_for_us(run, jobs):
    """Does a job of this attempt wait for a runner of ours? Not if the pool was off when it started."""
    ours = {label(run, job) for job in JOBS}
    return any(job["status"] == "queued" and ours & set(job["labels"]) for job in jobs)


class GitHub:
    def __init__(self, repo):
        self.repo = repo
        self.seen = {}  # path -> (ETag, answer). An unchanged answer costs no rate limit.

    def get(self, path):
        etag, old = self.seen.get(path, (None, None))
        command = ["gh", "api", "-i", f"repos/{self.repo}/{path}"]
        if etag:
            command += ["-H", f"If-None-Match: {etag}"]
        # gh exits 1 on a 304, which is the usual answer here.
        done = subprocess.run(command, capture_output=True, text=True, timeout=30)
        head, _, body = done.stdout.replace("\r\n", "\n").partition("\n\n")
        status = head.split(" ", 2)[1] if head.startswith("HTTP/") else "none"
        if status == "304":
            return old
        if status != "200":
            raise RuntimeError(f"GET {path}: HTTP {status} {done.stderr.strip()}")
        answer = json.loads(body)
        found = re.search(r"(?im)^etag: *(.+)$", head)
        if found:
            self.seen[path] = (found.group(1), answer)
        return answer

    def runs(self):
        name = WORKFLOW.rsplit("/", 1)[1]
        return self.get(f"actions/workflows/{name}/runs?event=pull_request&per_page=30")["workflow_runs"]

    def jobs(self, run):
        return self.get(f"actions/runs/{run['id']}/attempts/{run['run_attempt']}/jobs?per_page=100")["jobs"]

    def run(self, run_id):
        return self.get(f"actions/runs/{run_id}")

    def main(self):
        return self.get("commits/main")["sha"]

    def runner(self, run, job):
        """A just-in-time runner: one job, then GitHub forgets it. Returns its id and its config."""
        name = label(run, job)
        body = {"name": name, "runner_group_id": 1, "labels": [name], "work_folder": "_work"}
        done = subprocess.run(
            ["gh", "api", f"repos/{self.repo}/actions/runners/generate-jitconfig", "--input", "-"],
            input=json.dumps(body), capture_output=True, text=True, timeout=30,
        )
        if done.returncode:
            raise RuntimeError(f"runner for {name}: {done.stderr.strip()}")
        answer = json.loads(done.stdout)
        return answer["runner"]["id"], answer["encoded_jit_config"]

    def forget(self, runner_id):
        """Remove a runner that got no job. One that ran its job is gone already."""
        subprocess.run(
            ["gh", "api", "-X", "DELETE", f"repos/{self.repo}/actions/runners/{runner_id}"],
            capture_output=True, timeout=30,
        )

    def switch(self, login):
        """Which login's pull requests ci.yml sends to the pool; None turns it off."""
        if login:
            subprocess.run(["gh", "variable", "set", VARIABLE, "-R", self.repo, "--body", login], check=True)
        else:
            subprocess.run(["gh", "variable", "delete", VARIABLE, "-R", self.repo], capture_output=True)

    def switched(self):
        done = subprocess.run(
            ["gh", "variable", "get", VARIABLE, "-R", self.repo], capture_output=True, text=True
        )
        return done.stdout.strip() if done.returncode == 0 else None


class Lima:
    """The pool's VMs: `<prefix>-base-<commit>` is stopped and never runs a job; the rest are clones."""

    def __init__(self, repo, login):
        self.repo, self.login = repo, login
        self.prefix = "ci-" + repo.rsplit("/", 1)[1]
        self.state = Path.home() / ".cache" / f"{self.prefix}-vm"
        self.count = 0

    def ctl(self, *args, **options):
        return subprocess.run(["limactl", *args], check=True, text=True, **{"capture_output": True, **options})

    def names(self):
        names = self.ctl("list", "--format", "{{.Name}}").stdout.split()
        return [name for name in names if name.startswith(self.prefix + "-")]

    def base(self):
        """The finished base, or None. The file is written last, so a half-built one is never used."""
        try:
            name = (self.state / "base").read_text().strip()
        except FileNotFoundError:
            return None
        return name if name in self.names() else None

    def commit(self):
        return (self.base() or "").rsplit("-", 1)[-1]

    def shell(self, name, *command, slot=False, **options):
        prefix = [sys.executable, str(COMPILE_SLOT)] if slot and COMPILE_SLOT.exists() else []
        return subprocess.run(
            [*prefix, "limactl", "shell", "--workdir", "/", name, *command], check=True, text=True, **options
        )

    def script(self, name, file, *args, user="root", **options):
        """Run one of ci/vm's scripts in the VM. Read whole first, so its commands can't eat it."""
        read = 'script=$(cat) && exec bash -c "$script" "$0" "$@"'
        text = (ROOT / "ci/vm" / file).read_text()
        self.shell(name, "sudo", "-u", user, "-H", "bash", "-c", read, file, *args, input=text, **options)

    def build(self, commit, fresh):
        """A base at this commit: from the Ubuntu image, or from the last base."""
        old, new = self.base(), f"{self.prefix}-base-{commit[:12]}"
        if new == old:
            (self.state / "base").unlink()
            old = None
        if new in self.names():
            self.ctl("delete", "-f", new)
        try:
            if fresh or not old:
                template = str(ROOT / "ci/vm/lima.yaml")
                self.ctl("start", "--tty=false", "--timeout=3m", "--name", new, template, capture_output=False)
                self.script(new, "provision.sh", self.repo, self.login)
            else:
                self.ctl("clone", "--tty=false", old, new)
                self.ctl("start", "--tty=false", new)
            self.script(new, "warm.sh", self.repo, commit, user="runner", slot=True)
            self.ctl("stop", new)
        except BaseException:  # Ctrl-C too.
            self.delete(new)
            raise
        self.state.mkdir(parents=True, exist_ok=True)
        (self.state / "base").write_text(new + "\n")
        if old:
            self.delete(old)

    def boot(self):
        self.count += 1
        name = f"{self.prefix}-job-{os.getpid()}-{self.count}"
        self.ctl("clone", "--tty=false", self.base(), name)
        self.ctl("start", "--tty=false", name)
        return name

    def start_jobs(self, name, configs):
        lines = "".join(f"{job} {config}\n" for job, config in configs.items())
        self.shell(
            name, "sudo", "-u", "runner", "-H", "/usr/local/lib/ci-vm/start-jobs", input=lines, capture_output=True
        )

    def delete(self, name):
        subprocess.run(["limactl", "delete", "-f", name], capture_output=True)

    def clear(self, base=False):
        """Delete what a cut-off `serve` or `bake` left; with `base`, the finished base too."""
        keep = None if base else self.base()
        for name in self.names():
            if name != keep:
                self.delete(name)


class Pool:
    """One step of `serve`, apart from the clock and the threads, so a test can drive it."""

    def __init__(self, github, lima, login, background):
        self.github, self.lima, self.login = github, lima, login
        self.background = background  # Runs a function now (tests) or on a thread.
        self.spare = None
        self.booting = False
        self.busy = {}  # run id -> (attempt, VM, runner ids)
        self.refreshed = float("-inf")
        self.building = False
        self.stale = False  # The base moved, so the spare is a clone of the old one.

    def refill(self):
        if self.spare or self.booting or len(self.busy) > MAX_RUNS:
            return
        self.booting = True

        def boot():
            try:
                self.spare = self.lima.boot()
            except Exception as error:  # The next step tries again.
                log(f"a VM didn't boot: {error}")
            finally:
                self.booting = False

        self.background(boot)

    def refresh(self, now):
        """Catch up with main in a clone of the base, while the old one still serves."""
        if self.building or self.busy or now - self.refreshed < REFRESH_SECONDS:
            return
        self.refreshed = now
        main = self.github.main()
        if main[:12] == self.lima.commit():
            return
        self.building = True

        def build():
            try:
                self.lima.build(main, fresh=False)
                self.stale = True
                log(f"the base is at main's {main[:12]}")
            except Exception as error:  # The old base still works.
                log(f"the base didn't move to {main[:12]}: {error}")
            finally:
                self.building = False

        self.background(build)

    def release(self, run_id):
        _, vm, runners = self.busy.pop(run_id)
        self.lima.delete(vm)
        for runner in runners:
            self.github.forget(runner)

    def step(self, now=0.0):
        runs = {run["id"]: run for run in self.github.runs()}
        for run_id, (attempt, _, _) in list(self.busy.items()):
            run = runs.get(run_id) or self.github.run(run_id)
            if run["status"] == "completed" or run["run_attempt"] != attempt:
                log(f"run {run_id}: {run['conclusion'] or 'run again'}")
                self.release(run_id)
        for run_id, run in runs.items():
            if run["status"] == "completed" or run_id in self.busy or not self.spare:
                continue
            if len(self.busy) >= MAX_RUNS:
                break
            if not trusted(run, self.github.repo, self.login) or not waits_for_us(run, self.github.jobs(run)):
                continue
            vm, self.spare = self.spare, None
            # Known from here on, so a failure below still deletes the VM and the runners.
            runners = []
            self.busy[run_id] = (run["run_attempt"], vm, runners)
            log(f"run {run_id} ({run['head_branch']}): {vm}")

            def register(job, run=run, runners=runners):
                runner, config = self.github.runner(run, job)
                runners.append(runner)
                return config

            try:
                with ThreadPoolExecutor(len(JOBS)) as pool:
                    configs = list(pool.map(register, JOBS))
                self.lima.start_jobs(vm, dict(zip(JOBS, configs)))
            except Exception as error:
                log(f"run {run_id}: {error}; trying again with another VM")
                self.release(run_id)
        if self.stale and self.spare:
            self.lima.delete(self.spare)
            self.spare, self.stale = None, False
        self.refresh(now)
        self.refill()


def serve(github, lima, login):
    if not lima.base():
        sys.exit("vm.py: no base VM yet: run `scripts/ci/vm.py bake`")
    lima.clear()
    stop = threading.Event()
    for number in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
        signal.signal(number, lambda *_: stop.set())
    pool = Pool(github, lima, login, lambda work: threading.Thread(target=work, daemon=True).start())
    try:
        pool.refill()
        while not pool.spare and not stop.wait(0.5):
            pool.refill()
        if not stop.is_set():
            github.switch(login)
            log(f"on: pull requests by {login} run here. Ctrl-C turns it off")
        while not stop.wait(POLL_SECONDS):
            try:
                pool.step(time.monotonic())
            except Exception as error:  # The network goes away when the Mac sleeps.
                log(f"{error}")
    finally:
        github.switch(None)
        log("off: new runs use GitHub's machines")
        for run_id in list(pool.busy):
            log(f"run {run_id} was cut off: run its failed jobs again")
            pool.release(run_id)
        while pool.booting or pool.building:
            time.sleep(0.5)
        lima.clear()


def bench(lima, runs=3):
    core = next((ROOT / "crates").glob("*-core")).relative_to(ROOT)
    for _ in range(runs):
        start = time.monotonic()
        name = lima.boot()
        try:
            log(f"boot {time.monotonic() - start:.1f} s")
            lima.script(name, "bench.sh", lima.repo, str(core), user="runner", slot=True)
        finally:
            lima.delete(name)


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("command", choices=["bake", "serve", "off", "status", "bench", "delete"])
    command = parser.parse_args().command
    repo = (ROOT / ".github/home-repository").read_text().strip()
    github = GitHub(repo)
    login = subprocess.run(
        ["gh", "api", "user", "--jq", ".login"], check=True, capture_output=True, text=True
    ).stdout.strip()
    lima = Lima(repo, login)
    if command == "bake":
        lima.build(github.main(), fresh=True)
    elif command == "serve":
        serve(github, lima, login)
    elif command == "off":
        github.switch(None)
    elif command == "bench":
        bench(lima)
    elif command == "delete":
        github.switch(None)
        lima.clear(base=True)
    else:
        print(f"pool: {github.switched() or 'off'}\nbase: {lima.base() or 'none'}")
        print("\n".join(lima.names()))


if __name__ == "__main__":
    main()
