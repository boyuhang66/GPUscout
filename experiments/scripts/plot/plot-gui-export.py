#!/usr/bin/env python3
"""Plot the cuSZp FP64 3D JSON-on pilots and expand the reported Merge stage."""

import argparse
import csv
import math
from pathlib import Path

import matplotlib

matplotlib.use("Agg")
import matplotlib.pyplot as plt


parser = argparse.ArgumentParser(description=__doc__)
parser.add_argument("csv_file", type=Path)
parser.add_argument("-o", "--output", type=Path, default=Path("cuszp-fp64-3d-json-stages.pdf"))
args = parser.parse_args()

with args.csv_file.open(encoding="utf-8-sig", newline="") as stream:
    rows = list(csv.DictReader(stream))
runs = {row["pipeline"]: row for row in rows}
if len(rows) != 2 or set(runs) != {"old", "new"} or any(
    row["metric_set"] != "old" for row in rows
):
    parser.error("Expected one legacy-metrics run for each pipeline.")

stages = (
    ("static_work_s", "Static work", "#E8898B"),
    ("pc_sampling_s", "PC sampling", "#A6C86A"),
    ("ncu_collection_s", "NCU collection", "#77B7D7"),
    ("merging_s", "Merge", "#A6AAB2"),
)
merge_color = stages[-1][2]
positions = (1, 0)
figure, (overview, detail) = plt.subplots(2, 1, figsize=(7.5, 5.25), layout="constrained")
totals = []
merge_times = []
for position, pipeline in zip(positions, ("old", "new")):
    row = runs[pipeline]
    widths = [float(row[key]) for key, _, _ in stages]
    total = float(row["reported_total_s"])
    merge = widths[-1]
    matching = float(row["pc_sass_matching_s"])
    if (
        not all(math.isfinite(width) and width >= 0 for width in widths)
        or not math.isclose(sum(widths), total, abs_tol=0.005)
        or not 0 < matching <= merge
    ):
        parser.error(f"Inconsistent stage times for the {pipeline} pipeline.")

    totals.append(total)
    merge_times.append(merge)
    left = 0.0
    for (_, label, color), width in zip(stages, widths):
        overview.barh(position, width, left=left, height=0.4, color=color,
                      label=label if pipeline == "old" else None)
        left += width
    overview.text(total - merge / 2, position,
                  f"{merge:.1f} s ({merge / total:.1%} of total)",
                  ha="center", va="center", fontsize=9)
    overview.annotate(f"{total:.1f} s", (total, position), xytext=(6, 0),
                      textcoords="offset points", va="center", fontsize=9)

    detail.barh(position, matching, height=0.4, color=merge_color,
                label="PC/SASS matching in GUI export" if pipeline == "old" else None)
    detail.barh(position, merge - matching, left=matching, height=0.4,
                facecolor="white", edgecolor=merge_color, hatch="///",
                label="Remaining merge time" if pipeline == "old" else None)
    detail.text(matching / 2, position, f"{matching:.1f} s ({matching / merge:.1%} of Merge)",
                ha="center", va="center", fontsize=9)
    detail.annotate(f"{merge:.1f} s", (merge, position), xytext=(6, 0),
                    textcoords="offset points", va="center", fontsize=9)

for axis, maximum in ((overview, max(totals)), (detail, max(merge_times))):
    axis.set_yticks(positions, ["Legacy pipeline", "New pipeline"])
    axis.tick_params(axis="y", length=0, pad=8)
    axis.set_xlim(0, maximum * 1.15)
    axis.set_ylim(-0.4, 1.4)
    axis.set_axisbelow(True)
    axis.grid(axis="x", alpha=0.2)
    axis.spines[["top", "right", "left"]].set_visible(False)

overview.set_xlabel("Reported total runtime (s)\n(a) Reported runtime by stage", linespacing=1.6)
detail.set_xlabel("Reported merging time (s)\n(b) PC/SASS matching within the reported merge stage",
                  linespacing=1.6)
overview.legend(loc="lower center", bbox_to_anchor=(0.5, 1.02), ncol=4, frameon=False, fontsize=8)
detail.legend(loc="lower center", bbox_to_anchor=(0.5, 1.02), ncol=2, frameon=False, fontsize=8)
figure.savefig(args.output, dpi=220)
print(args.output)
