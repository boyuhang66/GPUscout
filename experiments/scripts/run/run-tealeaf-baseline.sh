#!/usr/bin/env bash
set -euo pipefail

ROOT="$HOME/TeaLeaf"

case "$(uname -m)" in
    x86_64)
        VENDOR=amd
        EXE="$ROOT/build-hip/hip-tealeaf"
        INSTALL="$HOME/GPUscout/inst-dir-amd"
        RGA="$HOME/rga-2.10.0.16/rga"
        ;;
    aarch64)
        VENDOR=nvidia
        EXE="$ROOT/build-cuda/cuda-tealeaf"
        INSTALL="$HOME/GPUscout/inst-dir-nvidia-tealeaf"
        ;;
    *)
        echo "Unsupported architecture"
        exit 1
        ;;
esac

GPU_SCOUT="$INSTALL/GPUscout"

RESULT="$HOME/results/tealeaf-V0-${VENDOR}-2000-10-$(date +%Y%m%d-%H%M%S)"

mkdir -p "$RESULT"
cd "$RESULT"

echo "===== Experiment setup ====="
echo "Hostname: $(hostname)"
echo "Vendor: $VENDOR"
echo "Executable: $EXE"
echo "GPUscout: $GPU_SCOUT"
echo "Results: $RESULT"

test -x "$EXE"
test -x "$GPU_SCOUT"

cp "$ROOT/tea.problems" .

sed -E \
    -e 's/^x_cells=.*/x_cells=2000/' \
    -e 's/^y_cells=.*/y_cells=2000/' \
    -e 's/^end_step=.*/end_step=10/' \
    "$ROOT/tea.in" > tea.in

echo "===== Workload ====="
cat tea.in

git -C "$ROOT" rev-parse HEAD > tealeaf-commit.txt
git -C "$HOME/GPUscout" rev-parse HEAD > gpuscout-commit.txt

echo "===== Warm-up ====="

"$EXE" > warmup.log 2>&1

grep 'Outcome: PASSED' warmup.log

echo "===== Baseline performance ====="

echo "run,time_s,cg_iterations" > baseline.csv

for i in $(seq 1 10)
do
    LOG="baseline-run-${i}.log"

    "$EXE" > "$LOG" 2>&1

    if ! grep -q 'Outcome: PASSED' "$LOG"; then
        echo "Validation failed in run $i"
        tail -30 "$LOG"
        exit 1
    fi

    WALL=$(awk '/Wallclock:/ {
        t=$2
        gsub(/s/,"",t)
    } END {print t}' "$LOG")

    ITER=$(awk '/CG:.*iterations/ {
        total+=$2
    } END {print total}' "$LOG")

    STEPS=$(grep -c 'Wallclock:' "$LOG")

    if [[ "$STEPS" -ne 10 || -z "$WALL" ]]; then
        echo "Unexpected benchmark output"
        exit 1
    fi

    echo "$i,$WALL,$ITER" >> baseline.csv

    echo "Run $i/10: ${WALL}s, CG iterations: $ITER, PASS"
done

python3 - <<'PY' | tee baseline-summary.txt
import csv
import statistics as st

with open("baseline.csv") as f:
    rows = list(csv.DictReader(f))

times = [float(r["time_s"]) for r in rows]
iters = [int(r["cg_iterations"]) for r in rows]

print("\n===== V0 Baseline Summary =====")
print(f"Runs:          {len(times)}")
print(f"Mean:          {st.mean(times):.6f} s")
print(f"Stddev:        {st.stdev(times):.6f} s")
print(f"Median:        {st.median(times):.6f} s")
print(f"Minimum:       {min(times):.6f} s")
print(f"Maximum:       {max(times):.6f} s")
print(f"CV:            {100*st.stdev(times)/st.mean(times):.3f}%")
print(f"CG iterations: {sorted(set(iters))}")
print(f"Validation:    {len(times)}/10 PASSED")
PY

echo "===== GPUscout environment check ====="

CMD=("$GPU_SCOUT" -t "$VENDOR" -e "$EXE" -p)

if [[ "$VENDOR" == amd ]]; then

    command -v rocprofv3
    command -v rocprof-compute

    test -x "$RGA"

    grep -q 'workload_args' \
        "$INSTALL/analysis_amd/measurements.sh"

    CMD+=(-r "$RGA")

else

    command -v cuobjdump
    command -v nvdisasm
    command -v ncu

    grep -q 'combined_sass' "$GPU_SCOUT"

    test -s "$ROOT/build-cuda/combined-analysis/tealeaf-sass.txt"
    test -s "$ROOT/build-cuda/combined-analysis/tealeaf-registers-sass.txt"

fi

CMD+=(--args="--in $RESULT/tea.in --problems $RESULT/tea.problems")

echo "===== Backup previous JSON ====="

mkdir -p previous-json

if [[ -d "$INSTALL/tmp-gpuscout" ]]; then
    find "$INSTALL/tmp-gpuscout" \
        -maxdepth 1 -type f -name 'result-*.json' \
        -exec cp -p {} previous-json/ \;
fi

echo "===== Starting GPUscout ====="

printf '%q ' "${CMD[@]}" > profiling-command.txt
echo >> profiling-command.txt

touch profiling-start

set +e

{
    time "${CMD[@]}"
} 2>&1 | tee profiling.log

STATUS=${PIPESTATUS[0]}

set -e

echo "===== Saving profiling results ====="

mkdir -p profiling-results

find "$INSTALL/tmp-gpuscout" \
    -maxdepth 1 -type f -name 'result-*.json' \
    -newer profiling-start \
    -exec cp -p {} profiling-results/ \;

echo "===== Profiling time ====="

grep -Ei 'Time for|Total time|^real' profiling.log || true

echo "===== JSON validation ====="

python3 - <<'PY'
import json
from pathlib import Path

files = list(Path("profiling-results").glob("result-*.json"))

if not files:
    raise SystemExit("ERROR: No new JSON report found.")

for f in files:
    with f.open() as stream:
        d = json.load(stream)

    print("File:", f)
    print("Vendor:", d.get("vendor"))
    print("Static kernels:", len(d.get("kernels", {})))
    print("Runtime metrics:", len(d.get("metrics", {})))
    print("Analyses:", list(d.get("analyses", {})))
    print("JSON parsing: PASSED")
PY

echo "===== Experiment completed ====="
echo "GPUscout exit code: $STATUS"
echo "Result directory: $RESULT"

exit "$STATUS"
