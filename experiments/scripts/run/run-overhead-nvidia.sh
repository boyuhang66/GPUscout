#!/usr/bin/env bash
# Run from a directory containing GPUscout/ and GPUscout-legacy/, or pass the
# installation paths explicitly. Prefer inst-dir-amd or inst-dir-nvidia.
# The active GPU/toolchain environment is reused.
exec python3 - "$@" <<'PYTHON'
import argparse
import csv
import os
from pathlib import Path
import re
import shlex
import shutil
import socket
import subprocess
import sys
import time
from datetime import datetime, timezone


STAGES = {
    "Static Code Analysis": "legacy_static_reported_s",
    "Static Preparation": "static_preparation_s",
    "Static Parsing": "static_parsing_s",
    "Static Detection": "static_parsing_s",
    "Live Register Analysis": "live_register_analysis_s",
    "PC Sampling": "pc_sampling_s",
    "Metrics Collection": "metric_collection_s",
    "Merging Analysis": "merging_analysis_reported_s",
}
SUMMARY = re.compile(
    r"^(?:Time for (.+?)|Total time):\s*"
    r"([0-9]+(?:\.[0-9]*)?(?:[eE][+-]?\d+)?)\s*s\s*$",
    re.IGNORECASE | re.MULTILINE,
)
JSON_EXPORT_START = re.compile(r"^.*generating (?:result JSON|JSON output).*$", re.IGNORECASE | re.MULTILINE)
JSON_EXPORT_WALL = re.compile(r"^real[ \t]+(\d+)m(\d+(?:\.\d+)?)s[ \t]*$", re.MULTILINE)
FIELDS = [
    "vendor", "hostname", "pipeline", "metric_set", "repetition", "order_in_repetition",
    "status", "exit_code", "wall_s", "logged_stage_total_s", *dict.fromkeys(STAGES.values()),
    "json_export_s", "json_pc_matching_s", "json_serialization_and_write_s",
    "started_utc", "working_directory", "workload", "workload_args", "kernel_filter", "command", "log_file",
    "pc_sample_records", "result_json",
]


def install_error(install, requested_vendor):
    launcher = install / "GPUscout"
    if not launcher.is_file() or not os.access(launcher, os.X_OK):
        return f"Missing or non-executable launcher: {launcher}"
    try:
        launcher_text = launcher.read_text(encoding="utf-8")
    except (OSError, UnicodeError) as error:
        return f"Cannot read GPUscout launcher {launcher}: {error}"
    configured = re.search(r'^vendor="([^"\r\n]+)"$', launcher_text, re.MULTILINE)
    if configured is None:
        return f"Could not identify CMake VENDOR in {launcher}"
    if configured[1] not in (requested_vendor, "all"):
        return f"{launcher} was built with VENDOR={configured[1]}, but this run needs VENDOR={requested_vendor}"
    measurements = install / f"analysis_{requested_vendor}" / "measurements.sh"
    if not measurements.is_file():
        return f"Missing measurements script: {measurements}"
    return None


def resolve_install(parser, repo, override, requested_vendor):
    if override is not None:
        install = override.resolve()
        if error := install_error(install, requested_vendor):
            parser.error(error)
        return install

    repo = repo.resolve()
    install = repo / f"inst-dir-{requested_vendor}"
    if install_error(install, requested_vendor) is None:
        return install.resolve()

    legacy_location = repo / "inst-dir"
    if install_error(legacy_location, requested_vendor) is None:
        return legacy_location.resolve()

    if not (repo / "CMakeLists.txt").is_file():
        parser.error(f"Cannot build GPUscout: missing {repo / 'CMakeLists.txt'}")
    build = repo / f"build-{requested_vendor}"
    if install.is_symlink() or build.is_symlink():
        parser.error(f"Cannot automatically build through a symlink: {build} or {install}")
    cmake = shutil.which("cmake")
    if cmake is None:
        parser.error(f"Cannot build {repo.name}: cmake is not in PATH")

    print(f"Preparing {repo.name} for {requested_vendor}: {install}", flush=True)
    try:
        subprocess.run(
            [cmake, "-S", str(repo), "-B", str(build), f"-DVENDOR={requested_vendor}",
             f"-DCMAKE_INSTALL_PREFIX={install}"],
            check=True,
        )
        subprocess.run([cmake, "--build", str(build), "--target", "install"], check=True)
    except subprocess.CalledProcessError as error:
        parser.error(f"CMake failed for {repo.name} ({requested_vendor}, exit {error.returncode}). "
                     "See the build output above and check the active toolchain environment.")
    except OSError as error:
        parser.error(f"Cannot launch CMake for {repo.name}: {error}")

    if error := install_error(install, requested_vendor):
        parser.error(f"GPUscout installation did not pass validation: {error}")
    return install


def configuration():
    parser = argparse.ArgumentParser(
        prog="run-overhead-nvidia.sh",
        description="Prepare GPUscout installs as needed, then run four configurations on one GPU platform."
    )
    parser.add_argument("vendor", choices=("nvidia", "amd"))
    parser.add_argument("workload", type=Path, help="One executable shared by all four configurations")
    parser.add_argument("--repetitions", type=int, default=1, help="Number of complete four-run blocks")
    parser.add_argument("--legacy-install", type=Path, help="Override GPUscout-legacy/inst-dir-<vendor>")
    parser.add_argument("--new-install", type=Path, help="Override GPUscout/inst-dir-<vendor>")
    parser.add_argument(
        "--rga", type=Path,
        help="Override automatic AMD RGA lookup: ~/rga-2.10.0.16/rga, workload directory, then PATH",
    )
    parser.add_argument("--cubin", type=Path, help="Optional NVIDIA cubin shared by all four runs")
    parser.add_argument("--kernels", help="Optional comma-separated NVIDIA kernel names shared by all four runs")
    parser.add_argument("--workload-args", default="", help="Argument string passed as GPUscout --args")
    parser.add_argument("--output", type=Path, help="New results directory; an existing path is never overwritten")
    parser.add_argument("--no-json", action="store_true", help="Disable GUI JSON export")
    args = parser.parse_args()
    if args.repetitions < 1:
        parser.error("--repetitions must be at least 1")
    if args.vendor == "amd" and (args.cubin is not None or args.kernels is not None):
        parser.error("--cubin and --kernels are for NVIDIA")
    if args.kernels is not None and not all(item.strip() for item in args.kernels.split(",")):
        parser.error("--kernels expects a comma-separated list of nonempty names")
    if args.vendor == "nvidia" and args.rga is not None:
        parser.error("--rga is for AMD")

    args.workload = args.workload.resolve()
    if args.vendor == "amd" and args.rga is None:
        candidates = [
            Path.home() / "rga-2.10.0.16" / "rga",
            args.workload.parent / "rga",
        ]
        if rga_on_path := shutil.which("rga"):
            candidates.append(Path(rga_on_path))
        args.rga = next((path for path in candidates if path.is_file() and os.access(path, os.X_OK)), None)
        if args.rga is None:
            parser.error("AMD needs RGA; pass --rga /path/to/rga or add rga to PATH. Checked: "
                         + ", ".join(str(path) for path in candidates))
    executables = [args.workload]
    if args.rga is not None:
        args.rga = args.rga.resolve()
        executables.append(args.rga)
    for executable in executables:
        if not executable.is_file() or not os.access(executable, os.X_OK):
            parser.error(f"Missing or non-executable file: {executable}")
    if args.cubin is not None:
        args.cubin = args.cubin.resolve()
        if not args.cubin.is_file():
            parser.error(f"Missing cubin: {args.cubin}")

    installs = {
        "old": resolve_install(parser, Path("GPUscout-legacy"), args.legacy_install, args.vendor),
        "new": resolve_install(parser, Path("GPUscout"), args.new_install, args.vendor),
    }
    if installs["old"] == installs["new"]:
        parser.error("The legacy and new install directories must be different")

    for install in installs.values():
        temporary = install / "tmp-gpuscout"
        for input_path in [*executables, args.cubin]:
            if input_path is not None and (input_path == temporary or temporary in input_path.parents):
                parser.error(f"Experiment input must be outside GPUscout temporary files: {input_path}")

    stamp = datetime.now(timezone.utc).strftime("%Y%m%dT%H%M%S%fZ")
    output = (args.output or Path("results") / f"{args.vendor}-{args.workload.name}-{stamp}").resolve()
    for install in installs.values():
        if output == install or install in output.parents:
            parser.error("--output must be outside the GPUscout install directories")
    try:
        output.mkdir(parents=True, exist_ok=False)
    except OSError as error:
        parser.error(f"Cannot create results directory {output}: {error}")
    return args, installs, output


def command_for(args, install, pipeline, metric_set):
    command = [str(install / "GPUscout"), "-t", args.vendor, "-e", str(args.workload), "-p"]
    if pipeline == "old" and not args.no_json:
        command.append("-j")
    elif pipeline == "new" and args.no_json:
        command.append("--no-json")
    if args.rga is not None:
        command.extend(["-r", str(args.rga)])
    if args.cubin is not None:
        command.extend(["-c", str(args.cubin)])
    if args.kernels is not None:
        command.extend(["--kernels", args.kernels])
    if args.workload_args:
        command.extend(["--args", args.workload_args])
    command.extend(["--benchmark-metric-set", metric_set])
    return command


def read_summary(log, pipeline):
    prefix = "Static Code Analysis" if pipeline == "old" else "Static Preparation"
    start = log.rfind(f"Time for {prefix}:")
    if start < 0:
        return {}
    values = {}
    export_markers = list(JSON_EXPORT_START.finditer(log, 0, start))
    if export_markers:
        export_log = log[export_markers[-1].end():start]
        if elapsed := JSON_EXPORT_WALL.search(export_log):
            values["json_export_s"] = f"{60 * int(elapsed[1]) + float(elapsed[2]):.6f}"
        for label, field in (
            (r"PC/SASS matching", "json_pc_matching_s"),
            (r"(?:serialization and write|write time)", "json_serialization_and_write_s"),
        ):
            if timing := re.search(rf"^JSON export {label}:[ \t]+(\S+)[ \t]+s[ \t]*$", export_log, re.MULTILINE):
                values[field] = timing[1]
    for label, amount in SUMMARY.findall(log[start:]):
        if not label:
            values["logged_stage_total_s"] = amount
            break
        if label in STAGES:
            values[STAGES[label]] = amount
    return values


def sampling_text(install, workload_name):
    return install / "sampling_utilities" / "sampling_utility" / f"pcsampling_{workload_name}.txt"


def clean_generated_files(install, vendor, workload_name):
    temporary = install / "tmp-gpuscout"
    if temporary.exists() or temporary.is_symlink():
        shutil.rmtree(temporary)

    if vendor == "nvidia":
        sampling_text(install, workload_name).unlink(missing_ok=True)
        continuous = install / "sampling_utilities" / "sampling_continuous"
        suffix = f"_pcsampling_{workload_name}.dat"
        for file in continuous.iterdir():
            if file.name.endswith(suffix) and file.name[:-len(suffix)].isdigit():
                file.unlink()


def run_case(args, install, output, pipeline, metric_set, repetition, order):
    command = command_for(args, install, pipeline, metric_set)
    path = output / f"{output.name}-r{repetition:02d}-{pipeline}-pipeline_{metric_set}-metrics.log"
    print(f"[{repetition}/{args.repetitions}, {order}/4] {pipeline} pipeline + {metric_set} metrics", flush=True)

    # Start clean even if an earlier GPUscout invocation was interrupted.
    clean_generated_files(install, args.vendor, args.workload.name)
    started = datetime.now(timezone.utc).isoformat()
    with path.open("wb") as stream:
        clock = time.perf_counter()
        try:
            completed = subprocess.run(
                command, cwd=install, stdin=subprocess.DEVNULL,
                stdout=stream, stderr=subprocess.STDOUT, check=False,
            )
        except OSError as error:
            wall_s = time.perf_counter() - clock
            stream.write(f"Runner could not launch GPUscout: {error}\n".encode())
            exit_code = None
        else:
            wall_s = time.perf_counter() - clock
            exit_code = completed.returncode

    log = path.read_text(encoding="utf-8", errors="replace")
    stages = read_summary(log, pipeline)
    expected_report = re.search(
        rf"^Benchmark metric set: {metric_set}(?:[ \t]+\([^\r\n]*\))?[ \t]*$",
        log, re.MULTILINE,
    )
    json_setting = re.search(
        r"^==== JSON Output: (true|false)[ \t]*$", log, re.MULTILINE
    )
    expected_json = "false" if args.no_json else "true"
    json_started = JSON_EXPORT_START.search(log) is not None
    required_stages = {"metric_collection_s", "pc_sampling_s", "merging_analysis_reported_s"}

    if exit_code is None:
        status = "launch_failed"
    elif exit_code != 0:
        status = "process_failed"
    elif not expected_report or json_setting is None or json_setting.group(1) != expected_json:
        status = "unexpected_configuration"
    elif (
        not required_stages.issubset(stages)
        or "Profiling complete!" not in log
        or json_started != (not args.no_json)
    ):
        status = "incomplete_log"
    else:
        status = "ok"

    pc_sample_records = None
    result_json = None
    try:
        if args.vendor == "nvidia":
            sample = install / "tmp-gpuscout" / f"pcsampling_{args.workload.name}.txt"
            if not sample.is_file():
                sample = sampling_text(install, args.workload.name)
            if sample.is_file():
                with sample.open("rb") as stream:
                    pc_sample_records = sum(line.startswith(b"functionName:") for line in stream)

        if not args.no_json:
            report = install / "tmp-gpuscout" / f"result-{args.workload.name}.json"
            if report.is_file() and report.stat().st_size:
                destination = path.with_suffix(".json")
                shutil.copyfile(report, destination)
                result_json = destination.name
            elif status == "ok":
                status = "missing_json"
    finally:
        # Keep all file handling outside the measured GPUscout invocation.
        clean_generated_files(install, args.vendor, args.workload.name)

    print(f"  {status}, wall {wall_s:.6f} s", flush=True)
    return {
        "vendor": args.vendor, "hostname": socket.gethostname(), "pipeline": pipeline,
        "metric_set": metric_set, "repetition": repetition, "order_in_repetition": order,
        "status": status, "exit_code": exit_code, "wall_s": f"{wall_s:.6f}",
        **stages, "started_utc": started, "working_directory": str(install),
        "workload": str(args.workload), "workload_args": args.workload_args,
        "kernel_filter": args.kernels, "command": shlex.join(command), "log_file": path.name,
        "pc_sample_records": pc_sample_records, "result_json": result_json,
    }


def write_timings(csv_path, rows):
    pending = csv_path.with_suffix(".csv.tmp")
    with pending.open("w", encoding="utf-8", newline="") as stream:
        writer = csv.DictWriter(stream, fieldnames=FIELDS)
        writer.writeheader()
        writer.writerows(rows)
    pending.replace(csv_path)


def main():
    args, installs, output = configuration()
    print(f"Legacy install: {installs['old']}", flush=True)
    print(f"New install:    {installs['new']}", flush=True)
    if args.rga is not None:
        print(f"RGA: {args.rga}", flush=True)
    cases = (("old", "old"), ("old", "new"), ("new", "old"), ("new", "new"))
    failed = False
    csv_path = output / f"{output.name}-timings.csv"
    rows = []
    write_timings(csv_path, rows)
    for repetition in range(1, args.repetitions + 1):
        # Rotate which configuration runs first on each repeated block.
        offset = (repetition - 1) % len(cases)
        ordered_cases = cases[offset:] + cases[:offset]
        for order, (pipeline, metric_set) in enumerate(ordered_cases, start=1):
            row = run_case(args, installs[pipeline], output, pipeline, metric_set, repetition, order)
            rows.append(row)
            write_timings(csv_path, rows)
            failed |= row["status"] != "ok"
    print(f"Results: {csv_path}", flush=True)
    return int(failed)


sys.exit(main())
PYTHON
