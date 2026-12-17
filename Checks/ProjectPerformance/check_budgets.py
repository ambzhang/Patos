"""Optional responsiveness targets for this benchmark. Exit 1 on an over-budget or missing test."""
from pathlib import Path
import json
import sys
data = [json.loads(line) for name in sys.argv[1:] for line in Path(name).read_text().splitlines() if line]
if not data:
    sys.exit("pass the measured JSONL file(s)")
limits = [(f"history-{n}", op, 100.0) for n in (10, 50, 100) for op in ("create", "switch", "delete")]
limits += [(f"window-{n}", "selection_to_target_text", 200.0) for n in (10, 100)]
failed = False
for workload, operation, budget in limits:
    matches = [row["p95_ms"] for row in data if (row.get("workload"), row.get("metric")) == (workload, operation)]
    worst = max(matches, default=None)
    passed = worst is not None and worst <= budget
    failed |= not passed
    value = "missing" if worst is None else f"{worst:.1f} ms"
    print(f"{'PASS' if passed else 'FAIL'} {workload} {operation}   p95 {value}   budget {budget:g} ms")
if any("error" in row for row in data): failed = True
sys.exit(1 if failed else 0)
