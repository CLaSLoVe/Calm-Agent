"""Summarize verified tool deliveries from a local Ferrila diagnostics export.

Each completed trace with a tool call counts once. A resubmission is a new
request. A tool receipt is evidence for that call, not the entire request.
"""
import argparse
import json
import math
import statistics
from collections import Counter
from pathlib import Path


def summarize(events, tool="present_ui"):
    attempts = Counter()
    outcomes = {}
    pending = set()
    unknown = set()
    first = {}
    finished = {}
    for event in events:
        kind = event.get("event")
        key = event.get("requestID")
        if kind == "request_finished" and key:
            outcomes[key] = event
            if key not in attempts:
                continue
            if key in pending:
                unknown.add(key)
                pending.discard(key)
            finished[key] = event
            continue
        if event.get("name") != tool:
            continue
        if kind == "tool" and key:
            if key in pending:
                unknown.add(key)
            pending.add(key)
            attempts[key] += 1
        elif kind == "tool_error":
            pending.discard(key)
        elif kind == "effect_receipt":
            # Older builds lacked request IDs on receipts. Never guess under concurrency.
            if not key:
                if len(pending) != 1:
                    unknown.update(pending)
                    continue
                key = next(iter(pending))
            if key in pending:
                pending.remove(key)
                if event.get("verified") is True:
                    first.setdefault(key, (attempts[key], event.get("seconds")))

    eligible = finished.keys() - unknown
    verified = {key: value for key, value in first.items() if key in eligible}

    def mean(values):
        samples = [v for v in values if isinstance(v, (int, float)) and v >= 0]
        return round(statistics.fmean(samples), 3) if samples else None

    result = dict(tool=tool, requests=len(eligible), incompleteOrAmbiguous=len(attempts)-len(eligible),
                  attemptsObserved=dict(sorted(Counter(attempts[k] for k in eligible).items())),
                  firstVerifiedOn=dict(sorted(Counter(v[0] for v in verified.values()).items())))
    # Request outcomes include failures before the first tool and partial work
    # after a verified tool. A recorded completion is not a user satisfaction score.
    statuses = Counter(row.get("status") or "unknown" for row in outcomes.values())
    known = len(outcomes) - statuses["unknown"]
    durations = sorted(row["seconds"] for row in outcomes.values()
                       if isinstance(row.get("seconds"), (int, float)) and row["seconds"] >= 0)

    def percentile(q):
        return round(durations[math.ceil(q * len(durations)) - 1], 3) if durations else None

    result["allRequests"] = dict(finished=len(outcomes), statuses=dict(statuses), knownStatus=known,
        completionPercent=round(100 * statuses["completed"] / known, 2) if known else None,
        timingSamples=len(durations), medianSeconds=round(statistics.median(durations), 3) if durations else None,
        p95Seconds=percentile(.95))
    result["cumulative"] = []
    for limit in (1, 2, 5):
        hits = [key for key, (n, _) in verified.items() if n <= limit]
        result["cumulative"].append(dict(
            throughAttempt=limit, verified=len(hits),
            percent=round(len(hits)*100/len(eligible), 2) if eligible else None,
            meanRequestSeconds=mean(finished[k].get("seconds") for k in hits),
            meanTimeToReceiptSeconds=mean(verified[k][1] for k in hits)))
    return result


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("export", type=Path)
    parser.add_argument("--tool", default="present_ui")
    options = parser.parse_args()
    records = json.loads(options.export.read_text())
    print(json.dumps(summarize(records["events"] if isinstance(records, dict) else records,
                               options.tool), indent=2))
