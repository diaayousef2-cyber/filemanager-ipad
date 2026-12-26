"""Release specific, non-reserved GitHub Actions jobs; preview is the default. Do not touch newer work."""
import argparse
import json
import subprocess
import time

REPO = "diaayousef2-cyber/filemanager-ipad"
ACTIVE = ("queued", "in_progress", "waiting", "pending", "requested")


def gh(*args):
    return subprocess.check_output(["gh", *map(str, args)], text=True)


def active(call):
    runs = {}
    for state in ACTIVE:
        pages = json.loads(call("api", "--paginate", "--slurp", f"repos/{REPO}/actions/runs?status={state}&per_page=100"))
        for page in pages:
            for run in page["workflow_runs"]:
                runs[int(run["id"])] = (run["name"], run.get("head_branch") or "")
    return runs


def main(argv=None, call=gh, sleep=time.sleep):
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--apply", action="store_true", help="cancel just the eligible runs identified at startup")
    p.add_argument("--include-benches", action="store_true", help="explicitly include reserved test benches")
    p.add_argument("keep", type=int, nargs="*", help="run IDs to leave untouched")
    args = p.parse_args(argv)
    selected = {k: v for k,v in active(call).items() if k not in args.keep and
                (args.include_benches or not (v[1].startswith("bench/") or v[0] == "Test bench"))}
    for run, (name, branch) in sorted(selected.items()):
        print(f"{run}: {name} ({branch})")
    if not selected:
        print("No eligible runs.")
        return 0
    if not args.apply:
        print("Preview only. Add --apply to cancel this scope; reserved benches are excluded by default.")
        return 0
    for run in selected:
        call("api", "-X", "POST", f"repos/{REPO}/actions/runs/{run}/cancel")
    for attempt in range(9):
        sleep(10)
        # The original snapshot bounds authority: a new run can never get force-cancelled.
        remaining = set(selected) & active(call).keys()
        if not remaining:
            print("Selected runs have ended.")
            return 0
        if attempt == 2:
            for run in remaining:
                call("api", "-X", "POST", f"repos/{REPO}/actions/runs/{run}/force-cancel")
    print("Still ending:", sorted(remaining))
    return 1


if __name__ == "__main__":
    raise SystemExit(main())
