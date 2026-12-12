"""Seconds a job step takes across workflow runs, from the GitHub API (needs `gh`).

    steps.py <job> <step> --sha <head-sha>...           the CI/Web runs of these commits
    steps.py <job> <step> --workflow ci.yml [--branch main] [--last 15]

<job> and <step> match by substring (step names as the job page shows them, e.g. "toolchain",
"rustup", "Playwright"); a step that matches several names in one job is summed, so a stage split
into steps ("Playwright browser" + "Playwright system packages", "restore" + ...) counts once.
Green steps only. Prints one line per job, then n, median and range.
"""
import json, statistics, subprocess, sys
from datetime import datetime

REPO = "kaeawc/rust-build"


def api(path):
    return json.loads(subprocess.check_output(["gh", "api", path]))


def t(s):
    return datetime.fromisoformat(s.replace("Z", "+00:00"))


def main():
    a = sys.argv[1:]
    if len(a) < 4:
        sys.exit(__doc__)
    job, steps, mode, rest = a[0], a[1].split(","), a[2], a[3:]
    if mode == "--sha":
        runs = [r for sha in rest for r in api(f"repos/{REPO}/actions/runs?head_sha={sha}&per_page=50")["workflow_runs"]]
    elif mode == "--workflow":
        opts = dict(zip(rest[1::2], rest[2::2]))
        q = f"repos/{REPO}/actions/workflows/{rest[0]}/runs?status=completed&per_page={opts.get('--last', '15')}"
        if "--branch" in opts:
            q += f"&branch={opts['--branch']}"
        runs = api(q)["workflow_runs"]
    else:
        sys.exit(__doc__)
    vals = []
    for r in runs:
        for j in api(f"repos/{REPO}/actions/runs/{r['id']}/jobs?per_page=100")["jobs"]:
            if job not in j["name"]:
                continue
            got = [
                (t(s["completed_at"]) - t(s["started_at"])).total_seconds()
                for s in j.get("steps") or []
                if s.get("conclusion") == "success" and s.get("completed_at")
                and any(x.lower() in s["name"].lower() for x in steps)
            ]
            if got:
                vals.append(sum(got))
                print(f"{r['head_sha'][:7]} {r['event']:12} {j['name']:24} {sum(got):4.0f} s")
    if vals:
        print(f"n={len(vals)} median={statistics.median(vals):.1f} s range={min(vals):.0f}-{max(vals):.0f} s")


if __name__ == "__main__":
    main()
