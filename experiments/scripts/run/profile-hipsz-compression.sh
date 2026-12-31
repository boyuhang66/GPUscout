#!/usr/bin/env bash
set -euo pipefail
repo="$HOME/GPUscout"
base="${1:-$HOME/hipsz-compression}"
src="$base/src-4"
rga="${RGA:-$HOME/rga-2.10.0.16/rga}"
target=hipSZ_test_f64_3D
mkdir -p "$HOME/results"
out=$(mktemp -d "$HOME/results/amd-hipsz-v3-$(date +%Y%m%d-%H%M%S)-XXXXXX")
echo "Results: $out"
exec > >(tee "$out/session.log") 2>&1
trap 'echo "Stopped at line $LINENO. See $out/session.log"' ERR
for t in cmake python3 rocprof-compute hipcc; do command -v "$t"; done
test -x "$rga"
grep -E '^#define HIPSZ_ENCODE_TILES_3D_F64 +4[[:space:]]*$' "$src/include/hipSZ/hipSZ_kernels_3D_f64.h"
prefix="$out/inst-dir-amd"
cd "$repo"
git rev-parse HEAD >"$out/gpuscout-commit.txt" || true
echo '1. Build and install GPUscout (AMD)'
cmake -S "$repo" -B "$out/scout-build" -DVENDOR=amd -DCMAKE_INSTALL_PREFIX="$prefix"
cmake --build "$out/scout-build" --target install -j "${JOBS:-4}"
echo '2. Test installed severity writer'
mkdir "$out/probe"
cat > "$out/probe/test.s" <<'ASM'

module-001.co:	file format elf64-amdgpu

Disassembly of section .text:

0000000000004200 <_Z39hipSZ_compress_kernel_3D_fixed_vec4_f64PKdPhPVjS3_PVij15HIP_vector_typeIjLj3EEd>:
; _Z39hipSZ_compress_kernel_3D_fixed_vec4_f64PKdPhPVjS3_PVij15HIP_vector_typeIjLj3EEd():
	buffer_store_byte v2, v6, s[0:3], 0 offen                  // 0000000043A4: E0601000 80000206
ASM
"$prefix/analysis_amd/parser_amdgcn_register_spilling" "$out/probe/test.s"
python3 - "$out/probe/static_results/register_spilling.json" <<'PY'
import sys,json
v=json.load(open(sys.argv[1]))['result']
o=[i for k in v.values() for i in k['occurrences']]
if not o or any(i.get('severity')!='WARNING' for i in o):
    sys.exit('Installed parser did not emit WARNING. Check src/amd/parser_amdgcn_register_spilling.cpp before profiling.')
print('Installed register_spilling parser: WARNING verified')
PY
echo '3. Create independent V3 profiling build'
python3 - "$HOME/hipSZ/build-mi210-debug-info/CMakeCache.txt" "$src" "$out" <<'PY'
import sys,re,subprocess,pathlib
cache,src,out=map(pathlib.Path,sys.argv[1:])
opts={}
if cache.exists():
 for line in cache.read_text().splitlines():
  m=re.match(r'(CMAKE_BUILD_TYPE|CMAKE_(?:HIP|CXX)_FLAGS(?:_RELEASE|_RELWITHDEBINFO|_DEBUG|_MINSIZEREL)?|HIPSZ_FP_CONTRACT):[^=]+=(.*)',line)
  if m:opts[m[1]]=m[2]
else:
 print('V2 cache unavailable. Using Release plus debug info. Check comparability before reporting.')
 opts['CMAKE_BUILD_TYPE']='Release'
flags=opts.get('CMAKE_HIP_FLAGS','')+' '+opts.get('CMAKE_HIP_FLAGS_'+opts.get('CMAKE_BUILD_TYPE','').upper(),'')
if not re.search(r'(?:^|\s)-g(?:[123]|line-tables-only)?(?:\s|$)',flags):
 opts['CMAKE_HIP_FLAGS']=opts.get('CMAKE_HIP_FLAGS','')+' -g'
print('Profile settings:',opts,flush=True)
subprocess.run(['cmake','-S',src,'-B',out/'hip-build','-DCMAKE_HIP_ARCHITECTURES=gfx90a','-DhipSZ_BUILD_TESTS=ON','-DhipSZ_BUILD_EXAMPLES=OFF','-DCMAKE_EXPORT_COMPILE_COMMANDS=ON']+['-D'+k+'='+v for k,v in opts.items()],check=True)
PY
cmake --build "$out/hip-build" --target "$target" -j "${JOBS:-4}"
exe="$out/hip-build/tests/bin/$target"
cd "$out"
"$exe" 2>&1 | tee smoke.log
test "$(grep -c 'Pass error check!' smoke.log)" = 3
echo '4. Profile with JSON, data-flow metrics and parallel analyses'
"$prefix/GPUscout" -t amd -e "$exe" -r "$rga" -p 2>&1 | tee GPUscout.log
tmp="$prefix/tmp-gpuscout"
report="result-$target.json"
cp "$tmp/$report" .
cp -r "$tmp/static_results" .
python3 - "$report" <<'PY'
import json,sys,re
d=json.load(open(sys.argv[1]))
ks=[k for k,m in d['metrics'].items() if m and re.search(r'hipSZ_(?:de)?compress_kernel_3D_(fixed|plain|outlier)_vec4_f64',k)]
ok=len(ks)==6
for k in ks:
 m=d['metrics'][k]
 o=d['analyses']['register_spilling'].get(k,{}).get('occurrences',[])
 w=sum(i.get('severity')=='WARNING' for i in o)
 lines=sum(int(i.get('line_number') or 0)>0 and 'hipSZ_kernels_3D_f64.hip' in str(i.get('file_name')) for i in o)
 print(k.split('_vec4')[0], 'warnings',w,'/',len(o),'source lines',lines,'private',m.get('private'),'regs',m.get('registers'))
 ok &= w==len(o) and (not o or lines>0)
if not ok:sys.exit('Review report: runtime kernel count, severity or source mapping unexpected.')
PY
echo "GUI report: $out/$report"
