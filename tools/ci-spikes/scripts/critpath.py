"""A pull request's CI critical path, per workflow run, from the GitHub API (needs `gh`).

    critpath.py <run-id>...

For each run: its wall time (run created to its last job done, as wall.py counts it) and its
slowest job, started to done (`ci`, the aggregate, left out). Then n, median and range of both,
which job was slowest how often, and every job's median and range. Green jobs only; pass green
runs only. Pin a published sample by its run ids.
"""
import json, statistics, subprocess, sys
from collections import Counter
from datetime import datetime

REPO = "kaeawc/rust-build"


def api(path):
    return json.loads(subprocess.check_output(["gh", "api", path]))


def t(s):
    return datetime.fromisoformat(s.replace("Z", "+00:00"))


def summary(v):
    return f"n={len(v)} median {statistics.median(v):g} s ({min(v):g}-{max(v):g} s)"


def main():
    ids = sys.argv[1:]
    if not ids or any(not x.isdigit() for x in ids):
        sys.exit(__doc__)
    walls, slowest, per, which = [], [], {}, Counter()
    for rid in ids:
        run = api(f"repos/{REPO}/actions/runs/{rid}")
        jobs = api(f"repos/{REPO}/actions/runs/{rid}/jobs?per_page=100")["jobs"]
        done = [t(j["completed_at"]) for j in jobs if j.get("completed_at")]
        wall = (max(done) - t(run["created_at"])).total_seconds()
        took = [
            ((t(j["completed_at"]) - t(j["started_at"])).total_seconds(), j["name"])
            for j in jobs
            if j["conclusion"] == "success" and j["name"] != "ci"
        ]
        for d, name in took:
            per.setdefault(name, []).append(d)
        d, name = max(took)
        walls.append(wall)
        slowest.append(d)
        which[name] += 1
        print(f"{rid} {run['head_sha'][:7]} {run['created_at']} wall {wall:g} s, slowest {name} {d:g} s")
    print("wall:", summary(walls))
    print("slowest job:", summary(slowest), dict(which.most_common()))
    for name, v in sorted(per.items()):
        print(f"  {name}: {summary(v)}")


if __name__ == "__main__":
    main()
