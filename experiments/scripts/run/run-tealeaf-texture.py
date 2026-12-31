#!/usr/bin/env python3
"""Compare V1 against three CUDA cg_calc_w memory variants on a single GPU."""
import argparse, csv, difflib, os, re, shutil, statistics, subprocess, tempfile
from pathlib import Path
p=argparse.ArgumentParser(description=__doc__)
p.add_argument('model',choices=['cuda'],nargs='?',default='cuda')
p.add_argument('--prepare-only',action='store_true')
p.add_argument('--root',type=Path,default=Path.home()/'TeaLeaf')
p.add_argument("--trace", action="store_true",help="also collect separate kernel traces")
p.add_argument('--runs',type=int,default=5)
p.add_argument('--traces',type=int,default=3)
args=p.parse_args()
if min(args.runs,args.traces)<2: p.error('Use at least two repetitions')
model=args.model
root=args.root.resolve()
res=Path.home()/'results'
res.mkdir(exist_ok=True)
out=Path(tempfile.mkdtemp(prefix='tealeaf-memory-'+model+'-',dir=str(res)))
print('Results:',out,flush=True)
src=out/'source'
src.mkdir()
for name in ['src','driver','cmake','include','Benchmarks']:
    if (root/name).is_dir(): shutil.copytree(root/name,src/name)
for f in root.iterdir():
    if f.is_file() and (f.name in ('CMakeLists.txt','tea.in','tea.problems') or f.suffix=='.cmake'): shutil.copy2(f,src)
rel='src/cuda/cg.cpp'
file=src/rel
old=file.read_text()
a=old.index('__global__ void cg_calc_w(')
b=old.index('\n}',a)+2
body=old[a:b]
assert 'cg_block_sum(' in body and 'pw_shared[tid]' in body
assert 'const dim3 block(128, BLOCK_SIZE / 128)' in old
helper=r"""
#include <cuda_runtime.h>
#include <cstdio>
#include <cstdlib>
struct TeaFetch {
  cudaTextureObject_t obj;
  __device__ __forceinline__ double operator[](int i) const {
    const int2 z = tex1Dfetch<int2>(obj, i);
    return __hiloint2double(z.y,z.x);
  }
};
struct TeaBinding {
  double *ptr = nullptr;
  cudaTextureObject_t obj = 0;
  TeaFetch bind(double *v, size_t count) {
    if (ptr && ptr != v) { std::fprintf(stderr,"Expected a single chunk\n"); std::abort(); }
    if (!obj) {
      cudaResourceDesc r = {};
      r.resType = cudaResourceTypeLinear;
      r.res.linear.devPtr = v;
      r.res.linear.desc = cudaCreateChannelDesc<int2>();
      r.res.linear.sizeInBytes = count * sizeof(double);
      cudaTextureDesc t = {};
      t.readMode = cudaReadModeElementType;
      cudaError_t e = cudaCreateTextureObject(&obj,&r,&t,nullptr);
      if (e != cudaSuccess) { std::fprintf(stderr,"%s\n",cudaGetErrorString(e)); std::abort(); }
      ptr = v;
    }
    return TeaFetch{obj};
  }
  ~TeaBinding(){ if(obj) cudaDestroyTextureObject(obj); }
};
"""
def texture(names):
    z=body
    for name in names:
        z=z.replace('const double *'+name+',','TeaFetch '+name+',')
        assert 'TeaFetch '+name+',' in z
    s=old[:a]+helper+z+old[b:]
    i=s.index('  cg_calc_w<<<grid, block>>>')
    j=s.index(');',i)
    launch=s[i:j]
    decl=''
    for name in names:
        decl+=f'  static TeaBinding tex_{name};\n  const TeaFetch fetch_{name} = tex_{name}.bind(chunk->{name}, size_t(chunk->x)*chunk->y);\n'
        assert 'chunk->'+name+',' in launch
        launch=launch.replace('chunk->'+name+',','fetch_'+name+',')
    return s[:i]+decl+launch+s[j:]
tile="""
  // 128 x 2 interior, width-one halo. All threads reach the barrier.
  static_assert(BLOCK_SIZE == 256, "Expected CUDA V1 128x2");
  __shared__ double tile[4][130];
  const int tx = threadIdx.x + 1, ty = threadIdx.y + 1;
  const int pitch = x_inner + 2 * halo_depth;
  if (col < x_inner && row < y_inner) {
    const int g = (row+halo_depth)*pitch + col + halo_depth;
    tile[ty][tx] = p[g];
    if (tx == 1) tile[ty][0] = p[g-1];
    if (tx == 128 || col+1 == x_inner) tile[ty][tx+1] = p[g+1];
    if (ty == 1) tile[0][tx] = p[g-pitch];
    if (ty == 2 || row+1 == y_inner) tile[ty+1][tx] = p[g+pitch];
  }
  __syncthreads();
"""
smvp="""const double smvp =
        (1.0 + (kx[index+1]+kx[index]) + (ky[index+x]+ky[index])) * tile[ty][tx]
        - (kx[index+1]*tile[ty][tx+1] + kx[index]*tile[ty][tx-1])
        - (ky[index+x]*tile[ty+1][tx] + ky[index]*tile[ty-1][tx]);"""
assert 'const double smvp = tealeaf_SMVP(p);' in body
z=body.replace('pw_shared[tid] = 0.0;', 'pw_shared[tid] = 0.0;'+tile).replace('const double smvp = tealeaf_SMVP(p);',smvp).replace('w[index] * p[index]','w[index] * tile[ty][tx]')
variants={'V1':old,'texP':texture(['p']),'texK':texture(['kx','ky']),'sharedP':old[:a]+z+old[b:]}
for tag,s in variants.items():
    (out/(tag+'.patch')).write_text(''.join(difflib.unified_diff(old.splitlines(True),s.splitlines(True),'a/'+rel,'b/'+rel)))
deck=(root/'tea.in').read_text()
for key,val in [('x_cells',2000),('y_cells',2000),('end_step',10)]:
    deck,n=re.subn('^'+key+'=.*',key+'='+str(val),deck,flags=re.M)
    assert n==1
assert 'use_cg' in deck.splitlines()
(out/'tea.in').write_text(deck)
shutil.copy2(root/'tea.problems',out)
if args.prepare_only: raise SystemExit(0)
base=root/'build-cuda-v1'
if not (base/'CMakeCache.txt').exists(): base=root/'build-cuda'
cache=dict(re.findall(r'^([A-Za-z0-9_]+):[^=\n]+=(.*)$',(base/'CMakeCache.txt').read_text(),re.M))
assert cache['MODEL'].lower()==model and cache['CMAKE_BUILD_TYPE'].lower()=='release' and cache['ENABLE_MPI'].upper() in ['OFF','FALSE','0']
keys='ENABLE_PROFILING RELEASE_FLAGS MODEL ENABLE_MPI CMAKE_BUILD_TYPE CMAKE_CXX_COMPILER CMAKE_CXX_FLAGS CMAKE_CUDA_COMPILER CUDA_ARCH CUDA_EXTRA_FLAGS CMAKE_CUDA_FLAGS CXX_EXTRA_FLAGS RELEASE_CXX_FLAGS SYNC_ALL_KERNELS MANAGED_ALLOC'.split()
opts=['-D'+k+'='+cache[k] for k in keys if k in cache]
build=out/'build'
cmd=['cmake','-S',str(src),'-B',str(build),'-DCMAKE_EXPORT_COMPILE_COMMANDS=ON']+opts
(out/'config.txt').write_text('\n'.join(cmd))
subprocess.run(cmd,check=True)

def binary(tag): return out/(model+'-tealeaf-'+tag)
for tag,code in variants.items():
    print('Building',tag,flush=True)
    file.write_text(code)
    subprocess.run(['cmake','--build',str(build),'-j','8'],check=True)
    shutil.copy2(build/(model+'-tealeaf'),binary(tag))
def run(version,i):
    exe=binary(version)
    log=out/('%s-%02d.log'%(version,i))
    with log.open('w') as stream:
        subprocess.run([str(exe)],cwd=out,stdout=stream,stderr=subprocess.STDOUT,check=True)
    s=log.read_text()
    times=re.findall(r'Wallclock:\s*([0-9.]+)s',s)
    it=re.findall(r'CG:\s*(\d+) iterations',s)
    if 'Outcome: PASSED' not in s or '2000x2000@10' not in s or len(times)!=10 or len(it)!=10:
        raise RuntimeError('Check '+str(log))
    return float(times[-1]),it
import sqlite3,random
def trace(tag,i):
    d=out/f'trace-{tag}-{i}'
    d.mkdir()
    with (d/'run.log').open('w') as f:
        subprocess.run(['nsys','profile','--trace=cuda','--sample=none','--cpuctxsw=none','--export=sqlite','-o','run',str(binary(tag)),'--in',str(out/'tea.in'),'--problems',str(out/'tea.problems')],cwd=d,stdout=f,stderr=subprocess.STDOUT,check=True)
    s=(d/'run.log').read_text()
    it=re.findall(r'CG:\s*(\d+) iterations',s)
    if 'Outcome: PASSED' not in s or len(it)!=10: raise RuntimeError(str(d))
    db=sqlite3.connect(str(next(d.glob('*.sqlite'))))
    v=[n/1000 for n, in db.execute("SELECT k.end-k.start FROM CUPTI_ACTIVITY_KIND_KERNEL k JOIN StringIds s ON k.shortName=s.id WHERE instr(s.value,'cg_calc_w')>0 AND instr(s.value,'ppcg')=0")]
    db.close()
    if not v:raise RuntimeError('No cg_calc_w '+str(d))
    return statistics.mean(v),it,len(v)
ref=run('V1',0)[1]
for tag in list(variants)[1:]:run(tag,0)
summary=[]
rng=random.Random(26)
for mode,n in [('wall_s',args.runs),('cg_calc_w_us',args.traces if args.trace else 0)]:
    if not n:continue
    values={tag:[] for tag in variants}
    with (out/(mode+'.csv')).open('w',newline='') as f:
        w=csv.writer(f); w.writerow(['round','tag',mode,'launches','iterations','same_CG'])
        for i in range(1,n+1):
            if i%2:order=rng.sample(list(variants),len(variants))
            else:order.reverse()
            for tag in order:
                print(mode,i,tag,flush=True)
                if mode=='wall_s':
                    x,it=run(tag,i); count=''
                else:x,it,count=trace(tag,i)
                if it!=ref:summary.append(f'CG changed {mode} {i} {tag}: {it}')
                w.writerow([i,tag,x,count,' '.join(it),it==ref]);f.flush()
                values[tag].append(x)
    summary.append(mode+' mean +/- SD, speedup, faster pairs')
    for tag,v in values.items():
        a=values['V1']
        summary.append('%-8s %.5f +/- %.5f   %.5fx   %d/%d'%(tag,statistics.mean(v),statistics.stdev(v),statistics.mean(a)/statistics.mean(v),sum(x<y for x,y in zip(v,a)),n))
    print(*summary,'Results: '+str(out),sep='\n',flush=True)
    (out/'summary.txt').write_text('\n'.join(summary)+'\n')
