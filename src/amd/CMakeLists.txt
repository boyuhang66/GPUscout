set(CMAKE_INCLUDE_CURRENT_DIR ON)

find_package(rocm-core 7.1.0 CONFIG REQUIRED)
# Check the profiler separately because it can be installed outside the ROCm stack.
find_program(ROCPROF_COMPUTE_EXECUTABLE NAMES rocprof-compute REQUIRED)

execute_process(
    COMMAND "${ROCPROF_COMPUTE_EXECUTABLE}" --version
    RESULT_VARIABLE profiler_status
    OUTPUT_VARIABLE profiler_stdout
    ERROR_VARIABLE profiler_stderr
)
set(profiler_output "${profiler_stdout}\n${profiler_stderr}")

# Extract the numeric version from the CLI output, e.g. "version: 3.3.0".
string(REGEX MATCH "[Vv]ersion:[ \t]*([0-9]+\\.[0-9]+\\.[0-9]+)"
    profiler_version_match "${profiler_output}")
set(profiler_version "${CMAKE_MATCH_1}")

# GPUscout passes three-part metric IDs, such as 15.2.5, to profile -b.
if(NOT "${profiler_status}" STREQUAL "0"
   OR NOT profiler_version_match
   OR profiler_version VERSION_LESS "3.3.0")
    message(FATAL_ERROR
        "GPUscout AMD requires rocprof-compute >= 3.3.0. "
        "Checked ${ROCPROF_COMPUTE_EXECUTABLE}:\n${profiler_output}")
endif()
# Output the profiler version and path for debugging purposes.
message(STATUS "rocprof-compute ${profiler_version} (${ROCPROF_COMPUTE_EXECUTABLE})")

add_executable(parser_amdgcn_register_spilling parser_amdgcn_register_spilling.cpp)
add_executable(parser_amdgcn_restrict parser_amdgcn_restrict.cpp)
add_executable(parser_amdgcn_vectorized_load parser_amdgcn_vectorized_load.cpp)
add_executable(parser_amdgcn_atomic_instruction parser_amdgcn_atomic_instruction.cpp)
add_executable(parser_amdgcn_wavefront_divergence parser_amdgcn_wavefront_divergence.cpp)
add_executable(parser_amdgcn_shared_memory parser_amdgcn_shared_memory.cpp)
add_executable(parser_amdgcn_datatype_conversion parser_amdgcn_datatype_conversion.cpp)
add_executable(parser_amdgcn_deadlock_detection parser_amdgcn_deadlock_detection.cpp)
add_executable(analysis_register_spilling analysis_register_spilling.cpp)
add_executable(analysis_restrict analysis_restrict.cpp)
add_executable(analysis_vectorized_load analysis_vectorized_load.cpp)
add_executable(analysis_atomic_instruction analysis_atomic_instruction.cpp)
add_executable(analysis_wavefront_divergence analysis_wavefront_divergence.cpp)
add_executable(analysis_shared_memory analysis_shared_memory.cpp)
add_executable(analysis_datatype_conversion analysis_datatype_conversion.cpp)
add_executable(analysis_deadlock_detection analysis_deadlock_detection.cpp)
add_executable(amd_save_to_json save_to_json.cpp)
set_target_properties(amd_save_to_json PROPERTIES OUTPUT_NAME save_to_json)

install(TARGETS parser_amdgcn_register_spilling
                parser_amdgcn_restrict
                parser_amdgcn_vectorized_load
                parser_amdgcn_atomic_instruction
                parser_amdgcn_wavefront_divergence
                parser_amdgcn_shared_memory
                parser_amdgcn_datatype_conversion
                parser_amdgcn_deadlock_detection
                analysis_register_spilling
                analysis_restrict
                analysis_vectorized_load
                analysis_atomic_instruction
                analysis_wavefront_divergence
                analysis_shared_memory
                analysis_datatype_conversion
                analysis_deadlock_detection
                amd_save_to_json
                DESTINATION analysis_amd)

install(PROGRAMS measurements.sh DESTINATION analysis_amd)