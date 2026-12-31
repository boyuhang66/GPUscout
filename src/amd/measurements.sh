#!/bin/bash

# Split workload arguments before forwarding them to ROCm profilers.
workload_args=()
read -r -a workload_args <<< "${args:-}"

# This script is used to collect dynamic profiling data for AMD GPUs using rocprof-compute and perform various analyses on the collected data.
echo "======================================================================================================"
########################################################################
# Static parsing and analysis selection 
########################################################################
echo "==== Static parsing and analysis selection"
if [ ! -s "$assembly" ]; then
    echo "ERROR: AMD assembly file was not created or is empty: $assembly" >&2
    exit 2
fi

automatic_mode=false
if [ -z "${analysis_arg:-}" ]; then # if no analyses were specified, use automatic mode
  #### Automatic mode ####
  # enable analyses only when their static bottleneck occurrence has been detected.
  automatic_mode=true
  echo "==== AMD analysis selection mode: automatic (static-triggered)"
   requested_analyses=(
    register_spilling
    atomic_instruction
    datatype_conversion
    deadlock_detection
    restrict
    shared_memory
    vectorized_load
    wavefront_divergence
  )
else 
  #### Manual mode ####
  # only do the selected bottlenecks parser.
  automatic_mode=false
  parse_csv_list "${analysis_arg}" "analysis"
  requested_analyses=("${parsed_csv_list[@]}")
  echo "AMD analysis selection mode: manual"
fi 
echo "Requested AMD analyses: $(join_by_comma "${requested_analyses[@]}")"

start_static_parser=$(date +%s.%N)
enabled_analyses=()
# Store parser output separately so that terminal output remains ordered even when the parsers are executed in parallel.
static_parser_logs_dir="${gpuscout_tmp_dir}/static_parser_tmp_outputs"
mkdir -p "$static_parser_logs_dir"
declare -a parser_rcs=()
declare -a parser_pids=()

run_static_parser()
{
  local analysis="$1"
  local private_log="$2"

  local parser="${gpuscout_dir}/analysis_amd/parser_amdgcn_${analysis}"
  local parser_start
  local parser_end
  local parser_time
  local parser_rc

  parser_start=$(date +%s.%N)
  # Store the parser's own terminal output in a private log.
  if "$parser" "$assembly" >"$private_log" 2>&1; then
      parser_rc=0
  else
      parser_rc=$?
  fi

  parser_end=$(date +%s.%N)
  parser_time=$(awk "BEGIN {print $parser_end - $parser_start}")
  # The function may run in a background process. Therefore, write the measured time to a file instead of trying to modify a parent-shell variable.
  echo "==== Static parser time for $analysis: ${parser_time}s" >> "$private_log"
  return "$parser_rc"
}

for analysis in "${requested_analyses[@]}"; do
  parser="${gpuscout_dir}/analysis_amd/parser_amdgcn_${analysis}"
  if [ ! -x "$parser" ]; then
    echo "ERROR: Static parser not found or not executable: $parser" >&2
    exit 1
  fi
done

# Run static parsers in parallel
if [ "$performance_mode" = true ]; then
  echo "==== Running AMD static parsers in parallel"
  for i in "${!requested_analyses[@]}"; do
    analysis="${requested_analyses[$i]}"

    private_log="${static_parser_logs_dir}/${analysis}.log"
    : > "$private_log"
    run_static_parser "$analysis" "$private_log" &
    parser_pids[$i]=$!
  done

  # Wait for every parser and store its exit code.  
  for i in "${!requested_analyses[@]}"; do
    if wait "${parser_pids[$i]}"; then
      parser_rcs[$i]=0
    else
      parser_rcs[$i]=$?
    fi
  done
else
  echo "==== Running AMD static parsers sequentially"
  for i in "${!requested_analyses[@]}"; do
    analysis="${requested_analyses[$i]}"

    private_log="${static_parser_logs_dir}/${analysis}.log"
    : > "$private_log"

    if run_static_parser "$analysis" "$private_log"; then
      parser_rcs[$i]=0
    else
      parser_rcs[$i]=$?
    fi
  done
fi

parser_failed=false
for i in "${!requested_analyses[@]}"; do
  analysis="${requested_analyses[$i]}"
  parser_rc="${parser_rcs[$i]}"
  private_log="${static_parser_logs_dir}/${analysis}.log"
  # Print the parser output together with its execution time.
  if [ -s "$private_log" ]; then
    cat "$private_log"
  fi

  if [ "$parser_rc" -eq 0 ]; then
    # A static bottleneck candidate was detected.
    # Only these analyses continue to dynamic profiling and merge analysis.
    enabled_analyses+=("$analysis")
    echo "     Result: candidate detected"
  elif [ "$parser_rc" -eq 1 ]; then
    # No static candidate means that no dynamic profiling is required for this analysis, even when it was manually selected.
    echo "     Result: no candidate detected - skipping analysis"
  else
    parser_failed=true
    echo "ERROR: Static parser '$analysis' failed with exit code $parser_rc." >&2
  fi
done
if [ "$parser_failed" = true ]; then
  echo "ERROR: One or more AMD static parsers failed." >&2
  exit 1
fi

end_static_parser=$(date +%s.%N)
static_parser_time=$(awk "BEGIN {print $end_static_parser - $start_static_parser}")
echo "Enabled AMD analyses: $(join_by_comma "${enabled_analyses[@]}")"
 
#### Build candidate kernel->analyses mapping ####
candidate_kernels=()
declare -A kernel_analyses=()
declare -A kernel_symbols=()
if ! command -v jq >/dev/null 2>&1; then
  echo "ERROR: jq is required to read AMD static analysis results." >&2
  exit 1
fi

for analysis in "${enabled_analyses[@]}"; do
  static_result_file="${gpuscout_tmp_dir}/static_results/${analysis}.json"
  if [ ! -s "$static_result_file" ]; then
    echo "ERROR: Missing static result for analysis: $analysis" >&2
    exit 1
  fi


  while IFS=$'\t' read -r kernel symbol; do
    [ -z "$kernel" ] && continue
    kernel_symbols["$kernel"]="$symbol"
    # First time this candidate kernel is encountered.
    if [ -z "${kernel_analyses[$kernel]+x}" ]; then
      candidate_kernels+=("$kernel")
      kernel_analyses["$kernel"]="$analysis"
    else
      kernel_analyses["$kernel"]+=" $analysis"
    fi
  done < <( jq -r '.candidate_kernels[] | [.demangled, .name] | @tsv' "$static_result_file")
done

########################################################################
# Live Register
########################################################################
#### Check if any of the selected analyses require register pressure information ####
livereg_required=false
_livereg_analyses=(
  register_spilling
  restrict
  vectorized_load
)

for analysis in "${enabled_analyses[@]}"; do
  if array_contains "$analysis" "${_livereg_analyses[@]}"; then
    livereg_required=true
    break
  fi
done

# creating file containing register pressure information
mkdir -p "$livereg_dir"
livereg_time=0
if [ "$livereg_required" = true ]; then
  echo "======================================================================================================"
  echo "==== Creating file containing register pressure information "
  start_livereg=$(date +%s.%N)
  for co in "${object_files[@]}"; do
    module="${co##*/}"
    # 9_73_23_42 makes kernel name extraction easier.
    # Include the module name so each code object has its own output files.
    prefix="${livereg_dir}/9_73_23_42_${executable_filename}-${module%.co}"
    "$rga" -s bin --livereg "${prefix}-vgpr.txt" --co "$co" || exit 1
    "$rga" -s bin --livereg-sgpr "${prefix}-sgpr.txt" --co "$co" || exit 1
  done
  end_livereg=$(date +%s.%N)
  livereg_time=$(awk "BEGIN {print $end_livereg - $start_livereg}")
else
  echo "Skipping register pressure information collection: selected analyses do not require it."
fi

########################################################################
# Build metric requirements && Metric profiling
########################################################################
if [ "$dry_run" = false ]; then
  # Collect the inputs needed by each GUI analysis.
  _metrics_register_spilling=(
    15.2.0  # Address processor total instructions
    15.2.5  # Spill/stack instructions
    15.3.0  # Spill/stack processing cycles
    16.2.0  # vL1D stalled on L2 data
    16.2.1  # vL1D stalled on L2 request
    6.2.3   # Scratch stall rate
    2.1.15  # Wavefront occupancy (percent of peak)
    7.2.4   # Wavefront dependency wait cycles per cycle
  )
  _metrics_restrict=(
    15.2.2  # Global/generic read instructions
    7.1.5   # VGPRs
    7.1.7   # SGPRs
    2.1.15  # Wavefront occupancy (percent of peak)
  )
  _metrics_vectorized_load=(
    15.2.2  # Global/generic read instructions
    15.1.0  # Address processing unit busy
    2.1.15  # Wavefront occupancy (percent of peak)
    7.2.4   # Wavefront dependency wait cycles per cycle
  )
  _metrics_atomic_instruction=(
    15.2.1  # Global/generic instructions
    15.2.4  # Global/generic atomic instructions
    12.2.5  # LDS atomic return cycles
    16.3.3  # Incoming vL1D atomic requests
    16.2.4  # vL1D tag RAM atomic stalls
    16.3.12 # vL1D-L2 atomic requests
    17.2.7  # L2-Fabric atomic traffic share
    17.6.10 # L2-Fabric atomic requests
    7.2.4   # Wavefront dependency wait cycles per cycle
  )
  _metrics_wavefront_divergence=(
    11.2.6  # VALU active threads
  )
  _metrics_shared_memory=(
    15.2.2  # Global/generic read instructions
    16.3.5  # vL1D hit rate
    16.3.13 # vL1D access latency
    12.1.0  # LDS utilization
    12.1.3  # LDS bank conflict rate
    7.2.4   # Wavefront dependency wait cycles per cycle
  )
  _metrics_datatype_conversion=(
    10.2.14 # Conversion instructions
    10.1.0  # VALU instructions
    11.2.3  # VALU utilization
  )
  _metrics_deadlock_detection=()
  
  # Raw inputs for the complete memory graph. The GUI sums the Fabric size pairs.
  _metrics_data_flow_graph=(
    12.2.0  # LDS instructions
    15.2.2  # Global/generic read instructions
    15.2.3  # Global/generic write instructions
    15.2.4  # Global/generic atomic instructions
    15.2.6  # Spill/stack read instructions
    15.2.7  # Spill/stack write instructions
    10.1.5  # Scalar memory instructions
    14.2.5  # Incoming sL1D read requests
    14.2.4  # sL1D hit rate
    14.2.0  # Total incoming sL1D requests
    14.3.1  # sL1D-L2 read requests
    14.3.2  # sL1D-L2 write requests
    14.3.3  # sL1D-L2 atomic requests
    16.3.5  # vL1D hit rate
    16.3.10 # vL1D-L2 read requests
    16.3.11 # vL1D-L2 write requests
    16.3.12 # vL1D-L2 atomic requests
    17.3.7  # L2 hit rate
    # 17.6.0  # Fabric 32-byte read requests
    # 17.6.1  # Fabric 64-byte read requests
    # 17.6.5  # Fabric 32-byte write and atomic requests
    # 17.6.7  # Fabric 64-byte write and atomic requests
    17.6.3  # Local HBM read requests
    17.6.8  # Local HBM write and atomic requests
    17.6.4  # Remote read requests
    17.6.9  # Remote write and atomic requests
  )
  # Replace only the per-analysis requests for the alternate experiment.
  if [ "$benchmark_metric_set" = old ]; then
      _metrics_register_spilling=(
        7.2.4   # Wavefront dependency wait cycles per cycle
        15.1.9  # Spill/stack instructions per kernel
        15.1.13 # Spill/stack processing cycles per kernel
        16.3.5  # VL1D cache line hit rate
        17.3.1  # Total incoming requests to L2 cache per kernel
      )
      _metrics_restrict=()
      _metrics_vectorized_load=(
        7.2.4  # Wavefront dependency wait cycles per kernel
      )
      _metrics_atomic_instruction=(
        7.2.4   # Wavefront dependency wait cycles per kernel
        12.2.5  # LDS atomic return cycles per cycles
        16.3.3  # VL1D Cache Atomic Requests per kernel
        17.2.7  # Percentage of atomic write requests in write requests generated by the L2 cache to Infinity Fabric
        17.3.4  # L2 Cache Atomic Requests per kernel
        17.5.10 # Atomic requests towards Infinity Fabric per kernel
      )
      _metrics_wavefront_divergence=(
        10.1.6  # Branch instruction count per kernel
        11.2.5  # Branch unit utilization percentage
      )
      _metrics_shared_memory=(
        7.2.4   # Wavefront dependency wait cycles per kernel
        12.1.0  # Percentage of the kernel's execution time during which the LDS was actively processing operations, including loads, stores, atomics, and shuffle operations.
        12.1.1  # Percentage of CU cycles during which the schedulers issued LDS instructions, averaged across the SIMDs over the lifetime of the kernel.
        12.1.3  # Percentage of LDS service cycles spent resolving bank conflicts relative to the cycles required to serve the same accesses without bank conflicts.
      )
      _metrics_datatype_conversion=(
        10.2.14 # Type conversion instructions issued to the VALU per kernel
      )
  fi

  if [ "$benchmark_metric_set" = old ]; then
      _metrics_data_flow_graph=(
        7.2.4
        10.1.6
        10.2.14
        11.2.5
        12.1.0
        12.1.1
        12.1.3
        12.2.5
        15.1.9
        15.1.13
        16.3.3
        16.3.5
        17.2.7
        17.3.1
        17.3.4
        17.5.10
      )
  fi

  declare -A kernel_metrics=()
  _add_kernel_metric()
  {
    local kernel="$1"
    local metric="$2"
    local current_metrics="${kernel_metrics[$kernel]:-}"

    # Metric IDs contain no spaces, therefore a space-separated list is sufficient here.
    case " $current_metrics " in
      *" $metric "*)
        ;;
      *)
        if [ -n "$current_metrics" ]; then
          kernel_metrics["$kernel"]+=" $metric"
        else
          kernel_metrics["$kernel"]="$metric"
        fi
        ;;
    esac
  }
  # Add all metrics required by one analysis to the metric set of one kernel.
  # target_array_name contains the NAME of an analysis-specific metric array,
  # e.g. "_metrics_register_spilling".
  _add_analysis_metrics_to_kernel()
  {
    local target_kernel="$1"
    local target_array_name="$2"
    # target_array_name="_metrics_register_spilling"
    # metrics_ref -> _metrics_register_spilling
    local -n metrics_ref="$target_array_name"
    local metric

    for metric in "${metrics_ref[@]}"; do
      _add_kernel_metric "$target_kernel" "$metric"
    done
  }

  for kernel in "${candidate_kernels[@]}"; do
    for analysis in ${kernel_analyses[$kernel]}; do
      array_name="_metrics_${analysis}"
      _add_analysis_metrics_to_kernel "$kernel" "$array_name"
    done
    # Add data-flow graph metrics to the existing per-kernel metric set.
    if [ -n "$benchmark_metric_set" ] || { [ "$json" = true ] && [ "$data_flow_graph" = true ]; }; then
      for metric in "${_metrics_data_flow_graph[@]}"; do
        _add_kernel_metric "$kernel" "$metric"
      done
    fi
  done

  amd_metrics_required=false
  for kernel in "${candidate_kernels[@]}"; do
    if [ -n "${kernel_metrics[$kernel]:-}" ]; then
      amd_metrics_required=true
    fi
  done

echo "======================================================================================================"
  mkdir -p metrics
  if [ "$amd_metrics_required" = true ]; then
    echo "==== Collecting kernel profiling data"
    start_metrics=$(date +%s.%N)
    rm -rf workloads
    rm -rf metrics/workloads
    # Trace the workload once before collecting counters for individual kernels.
    # This run is included in Metrics Collection time.
    declare -A dispatched_kernels=()
    trace_dir=$(mktemp -d "$gpuscout_tmp_dir/kernel-trace.XXXXXX") || exit 1
    echo "==== Tracing AMD kernel dispatches before metric collection"
    if ! rocprofv3 --kernel-trace --mangled-kernels --output-format csv \
        --output-directory "$trace_dir" -- "$executable" "${workload_args[@]}" \
        > "$trace_dir/trace.log" 2>&1; then
      cat "$trace_dir/trace.log" >&2
      echo "ERROR: AMD kernel trace failed." >&2
      exit 1
    fi

    # Read all trace CSVs because rocprofv3 can write into subdirectories.
    dispatched_symbols=$(python3 - "$trace_dir" <<'PYTHON'
import csv
import sys
from pathlib import Path

symbols = set()
for path in Path(sys.argv[1]).rglob("*kernel_trace.csv"):
    with path.open(encoding="utf-8-sig", newline="") as stream:
        rows = csv.DictReader(stream)
        if "Kernel_Name" not in (rows.fieldnames or ()):
            sys.exit(f"ERROR: Missing Kernel_Name column in {path}")
        for row in rows:
            name = (row["Kernel_Name"] or "").strip()
            if name:
                symbols.add(name[:-3] if name.endswith(".kd") else name)

if not symbols:
    sys.exit("ERROR: No kernel dispatches found in AMD kernel trace.")

for symbol in sorted(symbols):
    print(symbol)
PYTHON
    ) || exit 1

    while IFS= read -r symbol; do
      dispatched_kernels["$symbol"]=1
    done <<< "$dispatched_symbols"

    declare -A kernel_profile_name=()
    profile_index=0
    # profile each candidate kernel given by the correspponding metrics
    for kernel in "${candidate_kernels[@]}"; do
      metrics_string="${kernel_metrics[$kernel]:-}"
      # Analyses such as deadlock detection or restrict may not require any dynamic hardware metrics.
      if [ -z "$metrics_string" ]; then
        echo  "Skipping metric collection for kernel '$kernel': no metrics required."
        continue
      fi
      # Collect counters only for static candidates dispatched by this workload.
      symbol="${kernel_symbols[$kernel]:-}"
      if [ -z "$symbol" ]; then
        echo "ERROR: Missing static kernel symbol for '$kernel'." >&2
        exit 1
      fi
      symbol="${symbol%.kd}"
      if [ -z "${dispatched_kernels[$symbol]:-}" ]; then
        echo "Skipping metric collection for '$kernel': no matching AMD dispatch."
        continue
      fi

      read -r -a current_kernel_metrics <<< "$metrics_string"
      profile_name="${executable_filename}_candidate_${profile_index}"
      # kernel_profile_name["$kernel"]="$profile_name"

      # Use only the function name for rocprof-compute kernel filtering.
      # The complete demangled signature may contain regex-special characters such as '(', ')' and '*', which can prevent the kernel from matching.
      # spillingKernel(float*) -> spillingKernel
      kernel_filter="${kernel%%(*}" 
      echo "Profiling candidate kernel:"
      echo "Kernel:  $kernel"
      echo "Kernel filter: $kernel_filter"
      echo "Kernel analyses: ${kernel_analyses[$kernel]}"
      echo "Metrics: ${current_kernel_metrics[*]}"
      # creating profiling data
      profile_index=$((profile_index + 1))
      profile_log="$gpuscout_tmp_dir/${profile_name}.log"

      profile_rc=0
      rocprof-compute profile --name "$profile_name" -k "$kernel_filter" \
          --no-roof -b "${current_kernel_metrics[@]}" -- "$executable" "${workload_args[@]}" \
          >"$profile_log" 2>&1 || profile_rc=$?

      # Check for the specific case where no counter CSV files were generated, which indicates that the kernel did not produce any metric data. In this case, skip the metric analysis for this kernel.
      if grep -Fq 'due to no counter csv files generated' "$profile_log" &&
          grep -Fq 'No data available after processing all files' "$profile_log"; then
          echo "WARNING: No counter data for '$kernel'. Skipping metric analysis." >&2
          continue
      fi

      if [ "$profile_rc" -ne 0 ]; then
          cat "$profile_log" >&2
          exit "$profile_rc"
      fi

      kernel_profile_name["$kernel"]="$profile_name"
    done

    # Analyze the already kernel-filtered workloads
    if [ "$profile_index" -gt 0 ]; then
      mv workloads metrics/workloads
      cd metrics || exit
      for kernel in "${candidate_kernels[@]}"; do
        profile_name="${kernel_profile_name[$kernel]:-}"
        # Skip metrics anaylze when analysis for kernel does not require any metrics
        if [ -z "$profile_name" ]; then
          continue
        fi
        metrics_string="${kernel_metrics[$kernel]}"
        read -r -a current_kernel_metrics <<< "$metrics_string"

        if [ ! -d "workloads/$profile_name" ]; then
          echo "ERROR: Can not find metrics directory."
          exit 1
        fi
        gpu_name=$(ls "workloads/$profile_name/")
        workload_path="workloads/$profile_name/$gpu_name"

        sanitized_kernel_name=$(printf '%s' "$kernel" | tr -c 'a-zA-Z0-9' '_' | tr -s '_' | sed 's/^_*//;s/_*$//')
        output_file="${executable_filename}_${sanitized_kernel_name}_metrics"

        analyze_arguments=(
          analyze
          -p "$workload_path"
          -b
          "${current_kernel_metrics[@]}"
          -n per_kernel
          -k 0
        )
        if ! rocprof-compute "${analyze_arguments[@]}" --output-name "$output_file" --output-format txt > /dev/null; then
          echo "ERROR: Metric analysis failed for kernel: $kernel" >&2
          exit 1
        fi
        if [ -n "$benchmark_metric_set" ] && [ ! -s "${output_file}.txt" ]; then
            echo "ERROR: No AMD metric report was produced: ${output_file}.txt" >&2
            exit 1
        fi

        if [ -s "${output_file}.txt" ]; then
          # Record the exact kernel symbol because the profiler can truncate its displayed name.
          printf '\nGPUscout kernel: %s\n' "${kernel_symbols[$kernel]}" >> "${output_file}.txt" || exit 1
        fi
      done
      cd .. || exit
    fi

    end_metrics=$(date +%s.%N)
    metrics_time=$(awk "BEGIN {print $end_metrics - $start_metrics}")
  else 
    echo "Skipping AMD metrics collection: selected analyses do not require AMD metrics."
    metrics_time=0
  fi
  ########################################################################
  # Legacy metric profiling implementation - disabled
  ########################################################################
  # Previously, metrics were collected for all kernels in one profiling run.
  # --list-stats was then used to enumerate kernels for per-kernel analysis.
  #
  # Implementation: Build a de-duplicated list of metric IDs required by the enabled analyses.
  # _metrics_set=()
  # _add_metrics()
  # {
  #   local metric
  #   for metric in "$@"; do
  #     if ! array_contains "$metric" "${_metrics_set[@]}"; then
  #       _metrics_set+=("$metric")
  #     fi
  #   done
  # }

  # for analysis in "${enabled_analyses[@]}"; do
  #   if ! array_contains "${analysis}" "${valid_analyses[@]}"; then
  #     echo "ERROR: Unknown analysis name in enabled_analyses: $analysis"
  #     exit 1
  #   fi

  #   array_name="_metrics_${analysis}"
  #   declare -n current_metrics="${array_name}"

  #   _add_metrics "${current_metrics[@]}"
  # done

  # if [ "$data_flow_graph" = true ]; then
  #     _add_metrics "${_metrics_data_flow_graph[@]}"
  # fi

  # amd_metrics_required=false
  # if [ "${#_metrics_set[@]}" -gt 0 ]; then
  #   amd_metrics_required=true
  # fi
  # if ! _build_profile_filter_arguments "${_metrics_set[@]}"; then
  #   exit 1
  # fi
  # # creating profiling data
  # rm -rf "workloads/$executable_filename" # Clear possible previous workloads folder TODO: Can be uncommented when not debugging
  # rocprof-compute profile --name "$executable_filename" --no-roof --quiet "${profile_filter_arguments[@]}" -- "$executable" "$args"
  # gpu_name=$(ls "workloads/$executable_filename/")
  # # get the number of kernels and their respective kernel names in the executable
  # analysis_output=$(rocprof-compute analyze -p "workloads/$executable_filename/$gpu_name/" --list-stats)

  # # Depending on the ROCm compiler/profiler version, rocprof-compute --list-stats may report an AMDHSA kernel-descriptor symbol whose demangled name ends with"[clone .kd]". 
  # # Parse the complete Kernel_Name table cell instead of assuming that the kernel name ends with ")". see https://llvm.org/docs/AMDGPUUsage.html?#amdhsa-kernel-name
  # printf '%s\n' "$analysis_output" |
  #   perl -ne '
  #       if (/^\s*Detected Kernels\b/) {
  #         $in_kernel_table = 1;
  #         next;
  #       }

  #       if ($in_kernel_table && /^\s*╘/) {
  #         $in_kernel_table = 0;
  #         next;
  #       }

  #       if ($in_kernel_table && /^\s*│\s*(\d+)\s*│\s*([^│]+?)\s*│\s*$/) {
  #         print "$1,$2\n";
  #       } 
  #       ' > metrics/kernel_list.csv

  # if [ ! -s metrics/kernel_list.csv ]; then
  #   echo "ERROR: Failed to extract kernels from rocprof-compute --list-stats."
  #   exit 1
  # fi

  # rm -rf metrics/workloads
  # # Need to move everything into metrics folder because the analyze mode cant save the result in a directory
  # # and also cant access parent directories
  # mv workloads metrics/workloads
  # cd metrics || exit

  # # Use different file descriptor (3) for the loop because rocprof-compute consumes/reads stdin resulting in only one kernel analyzed
  # exec 3< kernel_list.csv
  # # analyze each kernel separately
  # while IFS=, read -r -u 3 kernel_number raw_kernel_name; do
  #   # Remove an optional AMDHSA descriptor suffix from the user-facing name.
  #   display_kernel_name=$( printf '%s' "$raw_kernel_name" | sed 's/[[:space:]]*\[clone \.kd\][[:space:]]*$//')
  #   # Replace spaces and special characters with underscores.
  #   sanitized_kernel_name=$(printf '%s' "$display_kernel_name" | tr -c 'a-zA-Z0-9' '_' | tr -s '_' | sed 's/^_*//;s/_*$//')
  #   output_file="${executable_filename}_${sanitized_kernel_name}_metrics"

  #   analyze_arguments=(
  #     analyze
  #     -p "workloads/$executable_filename/$gpu_name"
  #     -b
  #     "${_metrics_set[@]}"
  #     -n per_kernel
  #     -k "$kernel_number"
  #   )
  #     # Newer versions can create and name the text report themselves.
  #     rocprof-compute "${analyze_arguments[@]}" --output-name "$output_file" --output-format txt > /dev/null
  #   fi
  # done
  # exec 3<&- # release file descriptor 3

########################################################################
# PC Stall Sampling
########################################################################
  echo "======================================================================================================"
  echo "==== Collecting PC sampling data"
  ##### Creating file containing PC sampling data when supported by the gpu TODO Could be moved into metrics collection when pc sampling works without problems #####
  stochastic_gpus=$(rocprofv3 -L | grep -A 7 "GPU\s*:" | grep  "Method\s*:\s*stochastic")
  stochastic_gpus="" # TODO remove when rocprof-compute bug is fixed - doesnt collect data right now and data fields are just empty
  if [ -n "$stochastic_gpus" ]; then
      start_pcsampling=$(date +%s.%N)
      mkdir pc_samples
      # Collect pc sampling data with the command from the docs - 128 cycles because nvidia version uses the same amount
      rocprof-compute profile -n pc_test -b 21 --no-roof --pc-sampling-method stochastic --pc-sampling-interval 128 -VVV -- "$executable" "${workload_args[@]}"
      mv "workloads" "pc_samples/workloads"
      cd pc_samples || exit

      # Use different file descriptor (3) for the loop because rocprof-compute consumes/reads stdin resulting in only one kernel analyzed
      exec 3< ../metrics/kernel_list.csv
      # analyze each kernel separately
      while IFS=, read -r -u 3 kernel_number kernel_name; do
          # replace spaces and special characters in kernel_name for the output filename
          sanitized_kernel_name=$(printf '%s' "$kernel_name" | tr -c 'a-zA-Z0-9' '_' | sed 's/^_//;s/_$//')
          output_file="${executable_filename}_${sanitized_kernel_name}_pc_samples"

          # execute the per-kernel analysis
          rocprof-compute analyze -p "workloads/$executable_filename/$gpu_name" -b 21 -k "$kernel_number" \
          --output-name "$output_file" --output-format txt --pc-sampling-sorting-type offset
      done
      exec 3<&- # release file descriptor 3
      end_pcsampling=$(date +%s.%N)
      pcsampling_time=$(awk "BEGIN {print $end_pcsampling - $start_pcsampling}")
      cd .. || exit
  else
      pcsampling_time=0
      echo "==== no GPU on this system supports hardware-based (stochastic) PC sampling"
  fi
fi

########################################################################
# Merge Analysis
########################################################################
if [ "$benchmark_collection_only" = true ]; then
    echo "Time for PC Sampling:          ${pcsampling_time:-0}s"
    echo "Time for Metrics Collection:   ${metrics_time:-0}s"
    return 0
fi

#### Perform analysis on the collected data ####
cd "${gpuscout_dir}"/analysis_amd || exit

args_register_spilling=("${assembly}" "${metrics_dir}" "${livereg_dir}" "${json}" "${gpuscout_output_dir}")
args_restrict=("${assembly}" "${metrics_dir}" "${livereg_dir}" "${json}" "${gpuscout_output_dir}")
args_vectorized_load=("${assembly}" "${metrics_dir}" "${livereg_dir}" "${json}" "${gpuscout_output_dir}")
args_atomic_instruction=("${assembly}" "${metrics_dir}" "${json}" "${gpuscout_output_dir}")
args_wavefront_divergence=("${assembly}" "${metrics_dir}" "${json}" "${gpuscout_output_dir}")
args_shared_memory=("${assembly}" "${metrics_dir}" "${json}" "${gpuscout_output_dir}")
args_datatype_conversion=("${assembly}" "${metrics_dir}" "${json}" "${gpuscout_output_dir}")
args_deadlock_detection=("${assembly}" "${json}" "${gpuscout_output_dir}")

start_analysis=$(date +%s.%N)
echo "======================================================================================================"
echo "==== Performing AMD merge analyses"

if [ "$performance_mode" = false ]; then
  # Time a command (wall clock) and print duration.
  # Usage: timed_run "<label>" <command> [args...]
  timed_run() {
    local analysis="$1"
    local binary="./analysis_${analysis}"
    local array_name="args_${analysis}"

    if [ ! -x "$binary" ]; then
        echo "ERROR: Unknown or unavailable AMD analysis binary: $binary" >&2
        return 1
    fi

    if ! declare -p "$array_name" &>/dev/null; then
        echo "ERROR: No argument array defined for AMD analysis: $analysis" >&2
        return 1
    fi

    local -n current_args="$array_name"

    t0=$(date +%s.%N)
    if "$binary" "${current_args[@]}"; then # Execute the analysis binary with its arguments
      analysis_rc=0
    else
      analysis_rc=$?
    fi
    t1=$(date +%s.%N)
    dt=$(awk "BEGIN {print $t1 - $t0}")
    echo "Time for $analysis: ${dt}s"
    return "$analysis_rc"
  }
  for analysis in "${enabled_analyses[@]}"; do
    if ! timed_run "$analysis"; then
            echo "ERROR: AMD analysis failed: $analysis" >&2
            exit 1
        fi
    done
else
  # Use Multi-Threading for faster analysis -> each analysis within its own thread
  analysis_logs_dir="${gpuscout_tmp_dir}/analysis_tmp_outputs"
  mkdir -p "$analysis_logs_dir"
  declare -a names=() pids=() rc=()

  for analysis in "${enabled_analyses[@]}"; do 
    binary="./analysis_${analysis}"
    array_name="args_${analysis}"

    if [ ! -x "$binary" ]; then
        echo "ERROR: Unknown or unavailable AMD analysis binary: $binary" >&2
        exit 1
    fi

    if ! declare -p "$array_name" &>/dev/null; then
        echo "ERROR: No argument array defined for AMD analysis: $analysis" >&2
        exit 1
    fi
  done

  timed_run() {
    local analysis="$1"
    local binary="./analysis_${analysis}"
    local array_name="args_${analysis}"
    local private_log="${analysis_logs_dir}/${analysis}.log"

    local -n current_args="$array_name"

    : > "$private_log" # Clear the private log file
    (
        local t0 t1 dt analysis_rc
        t0=$(date +%s.%N)

        if "$binary" "${current_args[@]}"; then
            analysis_rc=0
        else
            analysis_rc=$?
        fi

        t1=$(date +%s.%N)
        dt=$(awk "BEGIN {print $t1 - $t0}")

        echo "Time for $analysis: ${dt}s" 
        exit "$analysis_rc"
    ) >>"$private_log" 2>&1 &

    names+=("$analysis")
    pids+=("$!")
  }
  
  # Launch all selected analyses in parallel
  for analysis in "${enabled_analyses[@]}"; do
    timed_run "$analysis"
  done
  
  analysis_failed=false
  # Wait and collect exit codes
  for i in "${!pids[@]}"; do
    if wait "${pids[$i]}"; then
      rc[$i]=0
    else
      rc[$i]=$?
    fi
  done

  # Print each analysis output separately and in launch order.
  for i in "${!names[@]}"; do
    cat "${analysis_logs_dir}/${names[$i]}.log"

    if [ "${rc[$i]}" -ne 0 ]; then
      analysis_failed=true
      echo \
        "ERROR: AMD analysis '${names[$i]}' failed with exit code ${rc[$i]}." \
        >&2
    fi
  done

  if [ "$analysis_failed" = true ]; then
    echo "ERROR: One or more AMD analyses failed." >&2
    exit 1
  fi
fi
echo "All AMD analyses completed successfully."

# output all used files in JSON format
if [ "$json" = true ]; then
    echo "======================================================================================================"
    echo "==== Generating JSON output"
    # ./save_to_json ${gpuscout_output_dir} ${gpuscout_tmp_dir}/result-${run_prefix} ${gpuscout_tmp_dir}/nvdisasm-executable-${executable_filename}-sass.txt ${gpuscout_tmp_dir}/nvdisasm-registers-executable-${executable_filename}-sass.txt ${gpuscout_tmp_dir}/nvdisasm-executable-${executable_filename}-ptx.txt ${gpuscout_tmp_dir}/pcsampling_${executable_filename}.txt
    time ./save_to_json ${gpuscout_output_dir} ${gpuscout_tmp_dir}/result-${run_prefix} "${assembly}" "${metrics_dir}" "$livereg_dir"
fi

end_analysis=$(date +%s.%N)
analysis_time=$(awk "BEGIN {print $end_analysis - $start_analysis}")

echo "======================================================================================================"
echo "Time for Static Preparation:     ${static_prep_time}s"
echo "Time for Static Parsing:       ${static_parser_time}s"
echo "Time for Live Register Analysis: ${livereg_time}s"
if [ "$dry_run" = false ]; then
    echo "Time for PC Sampling:          ${pcsampling_time}s"
    echo "Time for Metrics Collection:   ${metrics_time}s"
fi
echo "Time for Merging Analysis:     ${analysis_time}s"
echo "Total Time:                    $(awk "BEGIN {print $static_prep_time + $static_parser_time + $livereg_time + $pcsampling_time + $metrics_time + $analysis_time}")s"
echo "======================================================================================================"

cd ..
