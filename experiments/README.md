# GPUscout Experiments

This directory contains experimental results, application patches,
and measurement scripts accompanying the Master's thesis
*Unifying and Optimizing GPUscout Workflows for NVIDIA and AMD GPUs*.

The experiments evaluate how GPUscout supports the identification
and investigation of potential performance issues in real-world
applications and how changes to its analysis workflow and metric
selection affect profiling overhead.

## Experimental platforms

| Application | Platform | Workload |
| --- | --- | --- |
| hipSZ | AMD Instinct MI210 | FP64, 3D |
| TeaLeaf | AMD Instinct MI210 and NVIDIA GH200 | 2000 × 2000 grid, 10 time steps |
| cuSZp | NVIDIA GH200 | FP64, 3D |

## Directory structure

| Directory | Contents |
| --- | --- |
| `hipsz/` | Compression and decompression measurements, validation results, and source patches |
| `tealeaf/` | Solver and kernel timings, application inputs, build configurations, and source patches |
| `overhead/` | GPUscout execution times and profiling stage breakdowns |
| `profiling/` | Local GPUscout analysis reports for inspection in GPUscout-GUI |
| `scripts/run/` | Application measurement and profiling scripts |
| `scripts/plot/` | Scripts for generating the overhead figures |

## hipSZ

The hipSZ case study investigates register spilling in the
compression and decompression kernels.

The decompression experiment evaluates whether reducing the number
of simultaneously live intermediate values improves throughput.
The compression experiment compares processing 32 and 4 tiles
per work-item.

| Directory | Contents |
| --- | --- |
| `baseline/` | Original implementation |
| `decompression/` | Modified plain and fixed decompression kernels |
| `compression/tiles-32-vs-4/` | Compression throughput for both tile configurations |
| `compression/validation/` | Additional numerical validation results |
| `patches/` | Source modifications for both optimizations |

The compression comparison contains ten measurements per
configuration and encoding mode.

### Applying the patches

The original hipSZ revision is
`600018305fb3c1110fabb2d2c2cce3a736d66a98`.

1. Apply `01-decompression.patch` to the original implementation.
2. Apply `02-compression.patch` on top of the modified decompression
   implementation to obtain the compression changes.

The first patch includes both the plain and fixed decompression
modifications.

The additional validation results include nonfinite outputs for
some zero-tile test cases. The individual records in
`compression/validation/checks.csv` are retained for inspection.

## TeaLeaf

The TeaLeaf case study investigates floating-point conversions
associated with thread indexing and evaluates alternative memory
access strategies on AMD and NVIDIA GPUs.

The results are organized by platform.

| Directory | Experiment |
| --- | --- |
| `baseline/` | Original solver execution time |
| `block-width/` | Kernel execution times for block widths of 16, 32, 64, and 128 |
| `indexing/` | Comparison of the original and modified indexing implementations |
| `shared-memory/` | Shared memory implementation on AMD |
| `texture-memory/` | Texture memory implementation on NVIDIA |

The baseline measurements contain ten solver runs per platform.
The indexing comparison contains five unprofiled solver runs and
three kernel traces per implementation.

### Application inputs

Both platforms use the input files `inputs/tea.in` and
`inputs/tea.problems`. The corresponding CMake configurations are
stored in `inputs/amd/config.txt` and `inputs/nvidia/config.txt`.

Replace the source and build directory placeholders with the
appropriate local paths before configuring the application.

### Applying the patches

The original TeaLeaf revision is
`883b811fbd17888c5071e951776ede1ab8783542`.

Each block-width patch applies independently to the original
implementation.

For the indexing experiment, apply the platform-specific
`indexing/indexing.patch` to the original implementation.

For the subsequent memory experiments, apply `sharedP.patch`
on AMD or `texP.patch` on NVIDIA on top of the corresponding
indexing modification.

## GPUscout analysis overhead

The overhead evaluation compares four combinations of the
analysis workflow and metric set.

| Pipeline | Metric set |
| --- | --- |
| Legacy | Original |
| Legacy | Revised |
| Revised | Original |
| Revised | Revised |

Each configuration was measured four times.

| Directory | Application | Timing field |
| --- | --- | --- |
| `overhead/amd-hipsz/` | hipSZ | `logged_stage_total_s` |
| `overhead/nvidia-cuszp/` | cuSZp | `wall_s` |

The NVIDIA measurements use a PC sampling period of 10.
The additional `stage-timings.csv` file contains the stage
breakdown for the original metric set.

For the legacy AMD workflow with the revised metric set,
the sample standard deviation calculated from the archived
measurements is approximately 3.15 seconds. Direct rounding to
one decimal place gives 3.1 seconds, compared with 3.2 seconds
reported in Table 4.14.

## GPUscout profiling reports

Selected JSON reports can be opened in GPUscout-GUI to inspect
the analysis findings, runtime metrics, and available
instruction-level sampling information.

The local reports cover the following implementations.

- hipSZ on AMD before optimization, after the decompression
  modification, and after the compression modification.
- TeaLeaf on AMD and NVIDIA before and after the indexing
  modification.

The JSON reports are excluded from version control by default
because they contain application source code and machine-specific
paths.

## Running the experiments

The measurement scripts require the corresponding application
checkout, GPUscout installation, GPU toolchain, and profiling tools.
Review the installation paths and build settings before execution.

| Script | Purpose |
| --- | --- |
| `run-hipsz-compression.py` | Compare compression tile configurations |
| `profile-hipsz-compression.sh` | Profile the modified hipSZ implementation |
| `run-tealeaf-baseline.sh` | Measure baseline solver execution time |
| `run-tealeaf-indexing.py` | Evaluate the indexing modification |
| `run-tealeaf-shared-memory.py` | Evaluate shared memory on AMD |
| `run-tealeaf-texture.py` | Evaluate texture memory on NVIDIA |
| `run-overhead-amd.sh` | Measure GPUscout overhead on AMD |
| `run-overhead-nvidia.sh` | Measure GPUscout overhead on NVIDIA |

Run the hipSZ compression comparison from the hipSZ source
directory with the decompression patch applied. The comparison
script prepares the compression variants automatically.

For manual patch application, run `git apply --check` from
the application repository before applying each patch with
`git apply`. Avoid applying patches manually when the measurement
script already prepares the corresponding variants.

Some profiling scripts clear temporary profiler output.
Use separate GPUscout installations for independent measurements.

## Generating figures

The plotting scripts are located in `scripts/plot/` and require
Python and Matplotlib.

- `plot-overhead-amd.sh` generates the AMD overhead breakdown.
- `plot-overhead-nvidia.sh` generates the NVIDIA overhead breakdown.
- `plot-gui-export.py` generates the additional NVIDIA GUI export
  breakdown.

To regenerate the GUI export figure from the archived measurements,
run the following command from the `experiments/` directory.

```bash
python3 scripts/plot/plot-gui-export.py \
    overhead/nvidia-cuszp/stage-timings.csv \
    -o gui-export.pdf

```
