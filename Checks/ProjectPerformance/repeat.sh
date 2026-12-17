#!/bin/bash
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
local_project=$(cd "$here/../.." && pwd)
project="${1:-$local_project}"
out="${2:-$PWD/patos-bench-$(date +%Y%m%d-%H%M%S)}"
mkdir -p "$out"
scratch=$(mktemp -d "${TMPDIR:-/tmp}/patos-project-benchmark.XXXXXXXX")
trap 'rm -rf "$scratch"' EXIT
mkdir -p "$scratch/src"
cp -R "$project/Sources" "$project/Checks" "$project/Relay" "$project/Resources" "$project/build.sh" "$project/LICENSE" "$scratch/src/"
PATOS_BUILD_DIR="$scratch/build" "$scratch/src/build.sh" --check > "$out/functional.log" 2>&1
PATOS_BUILD_DIR="$scratch/build" "$scratch/src/build.sh" --check-performance > "$out/stream-layout.log" 2>&1
cp "$here/ProjectLoad.swift" "$scratch/src/Checks/PatosPerformanceCheck.swift"
PATOS_BUILD_DIR="$scratch/build" PATOS_PREPARE_BENCH=1 "$scratch/src/build.sh" --check-performance > "$out/build.log" 2>&1
app="$scratch/Isolated.app/Contents"
mkdir -p "$app/MacOS" "$app/Resources/Relay"
cp "$scratch/build/PatosPerformanceCheck" "$app/MacOS/ProjectLoad"
printf '# PATOS_BENCH_NOOP\n' > "$app/Resources/Relay/patos"
run_case() {
    "$app/MacOS/ProjectLoad" "$scratch/src/Checks/stream-fixture.py" "$@"
}
{
    run_case empty
    for n in 1 4 10 50 100; do run_case history "$n"; done
} > "$out/multi.jsonl"
{
    for n in 1 100 4 1 100 1 100; do run_case task "$n"; done
} > "$out/task-repeat.jsonl"
{
    for n in 2 10 100; do run_case ui "$n"; done
} > "$out/window-repeat.jsonl"
printf 'Timing and functional results: %s\n' "$out"
python3 "$here/check_budgets.py" "$out/multi.jsonl" "$out/window-repeat.jsonl" | tee "$out/budgets.log"
