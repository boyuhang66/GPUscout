export GPUSCOUT_PLOT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/../../overhead/nvidia-cuszp" && pwd)"
python3 - <<'PY'
import csv
from pathlib import Path
from statistics import mean

import matplotlib
matplotlib.use("Agg")
import matplotlib.pyplot as plt

root = Path(
    __import__("os").environ["GPUSCOUT_PLOT_DIR"]
)

with (root / f"{root.name}-timings.csv").open(
    encoding="utf-8-sig", newline=""
) as file:
    rows = [
        {key.strip(): value.strip() for key, value in row.items()}
        for row in csv.DictReader(file, strict=True)
    ]

cases = (("old", "old"), ("old", "new"), ("new", "old"), ("new", "new"))
positions = [0, 0.90, 2.65, 3.55]
totals = []

for pipeline, metrics in cases:
    group = [
        row for row in rows
        if row["pipeline"] == pipeline and row["metric_set"] == metrics
    ]
    if (
        len(group) != 4
        or {row["repetition"] for row in group} != {"1", "2", "3", "4"}
        or any(row["status"] != "ok" for row in group)
    ):
        raise ValueError(f"Expected four successful runs for {pipeline}/{metrics}.")

    if any(
        not 0 < float(row["json_export_s"])
        <= float(row["merging_analysis_reported_s"])
        for row in group
    ):
        raise ValueError(f"Invalid JSON export timing for {pipeline}/{metrics}.")

    static = mean(
        float(row["legacy_static_reported_s"]) if pipeline == "old"
        else float(row["static_preparation_s"]) + float(row["static_parsing_s"])
        for row in group
    )

    totals.append([
        static,
        mean(float(row["pc_sampling_s"]) for row in group),
        mean(float(row["metric_collection_s"]) for row in group),
        mean(
            float(row["merging_analysis_reported_s"])
            - float(row["json_export_s"])
            for row in group
        ),
    ])

fig, ax = plt.subplots(figsize=(7.1, 5.5))
bottom = [0.0] * len(cases)

for i, (label, color, size) in enumerate((
    ("Static work", "#E8898B", 7.5),
    ("PC sampling", "#A6C86A", 7),
    ("NCU collection", "#77B7D7", 10),
    ("Merge (excl. GUI export)", "#A6AAB2", 9),
)):
    heights = [phases[i] for phases in totals]
    bars = ax.bar(
        positions, heights, bottom=bottom, width=0.46,
        color=color, label=label,
    )
    ax.bar_label(
        bars, fmt="%.1f", label_type="center",
        fontsize=size, color="#202020",
    )
    bottom = [base + height for base, height in zip(bottom, heights)]

ax.set_xticks(positions, ["Legacy metrics", "New metrics"] * 2)
ax.tick_params(axis="x", pad=6)

for left, right, label in (
    (0, 1, "Legacy pipeline"),
    (2, 3, "New pipeline"),
):
    center = (positions[left] + positions[right]) / 2
    ax.text(
        center, -0.10, label,
        transform=ax.get_xaxis_transform(),
        ha="center", va="top", fontweight="medium",
    )

ax.set_ylabel("Reported phase time (s)")
ax.set_ylim(0, 250)
ax.set_axisbelow(True)
ax.grid(axis="y", alpha=0.2)
ax.spines["top"].set_visible(False)
ax.spines["right"].set_visible(False)
ax.legend(
    loc="upper center", bbox_to_anchor=(0.5, 1.10),
    ncol=4, frameon=False, fontsize=9,
)

for x, total in zip(positions, bottom):
    ax.annotate(
        f"{total:.1f}", (x, total), xytext=(0, 4),
        textcoords="offset points", ha="center", va="bottom",
    )

output = root / "cuszp-fp64-3d-stages-labeled.png"
fig.savefig(output, dpi=220, bbox_inches="tight")
plt.close(fig)
print(output)
PY