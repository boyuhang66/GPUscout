#!/usr/bin/env bash
exec python3 - "$@" <<'PYTHON'
import argparse
import csv
from pathlib import Path
from statistics import mean, stdev

import matplotlib
matplotlib.use("Agg")
import matplotlib.pyplot as plt

parser = argparse.ArgumentParser(description='Plot reported GPUscout stages')
parser.add_argument("csv", type=Path, help="Matrix timings CSV")

args = parser.parse_args()

configurations = (("old", "old"), ("old", "new"), ("new", "old"), ("new", "new"))

with args.csv.open(encoding="utf-8-sig", newline="") as stream:
    rows = [
        {key.strip(): value.strip() for key, value in row.items()}
        for row in csv.DictReader(stream, strict=True)
    ]

matrix = {
    (int(row["repetition"]), row["pipeline"], row["metric_set"]): row
    for row in rows
}

repetitions = sorted({int(row["repetition"]) for row in rows})
expected = {(rep, *config) for rep in repetitions for config in configurations}

if repetitions != [1, 2, 3, 4]:
    parser.error("Expected four repetitions.")

if len(rows) != len(expected) or matrix.keys() != expected:
    parser.error("Expected one row for each of the four configurations in every repetition.")

failed = [row["log_file"] for row in rows if row["status"] != "ok"]

if failed:
    parser.error("Check failed runs before plotting: " + ", ".join(failed))

# Check that JSON export was enabled.
if any(
    " --no-json" in row["command"]
    or not row["json_export_s"]
    or not 0 < float(row["json_export_s"])
        <= float(row["merging_analysis_reported_s"])
    for row in rows
):
    parser.error("Expected valid JSON-enabled measurements.")

# PC sampling is unavailable in this AMD experiment.
if any(float(row["pc_sampling_s"]) != 0 for row in rows):
    parser.error("Unexpected non-zero PC sampling time.")

positions = [0, 0.90, 2.65, 3.55]
fig, ax = plt.subplots(figsize=(7.1, 5.5))

ax.set_xticks(positions, ["Legacy metrics", "New metrics"] * 2)
ax.tick_params(axis="x", pad=6)

for left, right, label in ((0, 1, "Legacy pipeline"), (2, 3, "New pipeline")):
    center = (positions[left] + positions[right]) / 2
    ax.text(
        center, -0.10, label,
        transform=ax.get_xaxis_transform(),
        ha="center", va="top", fontweight="medium",
    )

ax.set_axisbelow(True)
ax.grid(axis="y", alpha=0.2)
ax.spines[["top", "right"]].set_visible(False)

def stage_values(row):
    # Legacy reports preparation and live registers under one timer.
    if row["pipeline"] == "old":
        static = float(row["legacy_static_reported_s"])
    else:
        static = (
            float(row["static_preparation_s"])
            + float(row["static_parsing_s"])
            + float(row["live_register_analysis_s"] or 0)
        )

    return (
        static,
        float(row["metric_collection_s"]),
        float(row["merging_analysis_reported_s"]),
    )


groups = [
    [stage_values(matrix[(rep, *config)]) for rep in repetitions]
    for config in configurations
]

totals = [mean(sum(run) for run in group) for group in groups]
bottoms = [0.0] * len(configurations)

labels = ["Static work", "Metric collection", "Merge"]
colors = ["#E8898B", "#77B7D7", "#A6AAB2"]

for index, (label, color) in enumerate(zip(labels, colors)):
    heights = [mean(run[index] for run in group) for group in groups]

    ax.bar(
        positions, heights, width=0.46, bottom=bottoms,
        color=color, label=label,
    )

    for x, bottom, height in zip(positions, bottoms, heights):
        if height >= 0.02 * max(totals):
            ax.text(
                x, bottom + height / 2, f"{height:.1f}",
                color="#202020", ha="center", va="center", fontsize=9,
            )

    bottoms = [
        bottom + height
        for bottom, height in zip(bottoms, heights)
    ]

ax.set_ylabel("Reported stage time (s)")
ax.set_ylim(0, max(totals) * 1.13)

ax.legend(
    loc="lower center",
    bbox_to_anchor=(0.5, 1.00),
    ncol=3,
    frameon=False,
)

for x, total in zip(positions, totals):
    ax.annotate(
        f"{total:.1f}", (x, total), xytext=(0, 4),
        textcoords="offset points", ha="center", va="bottom",
    )

stem = args.csv.name.removesuffix("-timings.csv").removesuffix(".csv")
output = args.csv.with_name(f"{stem}-stages.png")

fig.savefig(output, dpi=220, bbox_inches="tight")
plt.close(fig)

print(output)
PYTHON
