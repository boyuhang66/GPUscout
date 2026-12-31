#!/usr/bin/env python3
"""TeaLeaf CG indexing experiment. Usage: python3 tealeaf-cg-joint.py hip|cuda [--prepare-only]"""
import argparse, csv, difflib, os, re, shutil, statistics, subprocess, tempfile
from pathlib import Path
p=argparse.ArgumentParser(description=__doc__)
p.add_argument('model',choices=['hip','cuda'])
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
out=Path(tempfile.mkdtemp(prefix='tealeaf-joint-'+model+'-',dir=str(res)))
print('Results:',out,flush=True)
src=out/'source'
src.mkdir()
for name in ['src','driver','cmake','include','Benchmarks']:
    if (root/name).is_dir(): shutil.copytree(root/name,src/name)
for f in root.iterdir():
    if f.is_file() and (f.name in ('CMakeLists.txt','tea.in','tea.problems') or f.suffix=='.cmake'): shutil.copy2(f,src)
rel=f'src/{model}/cg.cpp'
file=src/rel
old=file.read_text()
kernels=['cg_calc_p','cg_calc_ur','cg_calc_w']
helper="""
__device__ inline void cg_block_sum(double *a, double *out, int tid, int bid) {
  static_assert((BLOCK_SIZE & (BLOCK_SIZE-1)) == 0, "power of two required");
  #pragma unroll
  for (int step = BLOCK_SIZE / 2; step; step >>= 1) {
    __syncthreads();
    if (tid < step) a[tid] += a[tid + step];
  }
  if (tid == 0) out[bid] = a[0];
}

"""
def replace(s,a,b,n=1):
    if s.count(a)!=n: raise ValueError('Unexpected TeaLeaf source: '+a)
    return s.replace(a,b)
def make(tag):
    s=old
    two=tag=='x128'
    for k in kernels:
        i=s.index('__global__ void '+k+'(')
        j=s.index('\n}',i)
        b=s[i:j]
        start=b.index('const int col = gid % x_inner;')
        end=b.index('const int index = off0 + col + row * x;',start)+len('const int index = off0 + col + row * x;')
        indent='  ' if k=='cg_calc_p' else '    '
        if tag=='linear':
            b=b[:start]+'const int row = gid / x_inner;\n'+indent+'const int index = gid + halo_depth * (x + 1 + 2 * row);'+b[end:]
        if two:
            b=b[:start]+'const int index = halo_depth * (x + 1) + col + row * x;'+b[end:]
            b=replace(b,'const int gid = threadIdx.x + blockIdx.x * blockDim.x;',"""const int col = blockIdx.x * blockDim.x + threadIdx.x;
  const int row = blockIdx.y * blockDim.y + threadIdx.y;""")
            if k=='cg_calc_p':
                b=replace(b,'gid >= x_inner * y_inner','col >= x_inner || row >= y_inner')
            else:
                b=replace(b,'gid < x_inner * y_inner','col < x_inner && row < y_inner')
        if k!='cg_calc_p' and tag in ('control','x128'):
            a='pw' if k=='cg_calc_w' else 'rrn'
            b=replace(b,a+'_shared[threadIdx.x]',a+'_shared[tid]',2)
            b=replace(b,'__shared__ double '+a+'_shared',"""const int tid = threadIdx.x + threadIdx.y * blockDim.x;
  const int bid = blockIdx.x + blockIdx.y * gridDim.x;
  __shared__ double """+a+'_shared')
            b=replace(b,f'reduce<double, BLOCK_SIZE / 2>::run({a}_shared, {a}, SUM);',f'cg_block_sum({a}_shared, {a}, tid, bid);')
        s=s[:i]+b+s[j:]
        if two:
            launch="""static_assert(BLOCK_SIZE % 128 == 0, "block size");
  const dim3 block(128, BLOCK_SIZE / 128);
  const dim3 grid((x_inner + 127) / 128, (y_inner + block.y - 1) / block.y);
  """
            launch+=('(void)num_blocks;' if k=='cg_calc_p' else 'num_blocks = grid.x * grid.y;')
            s=replace(s,k+'<<<num_blocks, BLOCK_SIZE>>>',launch+'\n  '+k+'<<<grid, block>>>')
    if tag in ('x128','control'):
        i=s.index('__global__ void cg_calc_w(')
        s=s[:i]+helper+s[i:]
    return s
variants={'V0':old}
for tag in ('linear','control','x128'): variants[tag]=make(tag)
for tag,code in variants.items():
    (out/(tag+'.patch')).write_text(''.join(difflib.unified_diff(old.splitlines(True),code.splitlines(True),'a/'+rel,'b/'+rel)))
deck=(root/'tea.in').read_text()
for key,val in [('x_cells',2000),('y_cells',2000),('end_step',10)]:
    deck,n=re.subn('^'+key+'=.*',key+'='+str(val),deck,flags=re.M)
    assert n==1
assert 'use_cg' in deck.splitlines()
(out/'tea.in').write_text(deck)
shutil.copy2(root/'tea.problems',out)
if args.prepare_only: raise SystemExit(0)
base=root/('build-'+model)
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
def trace(version,i):
    import sqlite3
    d=out/('trace-%s-%d'%(version,i))
    d.mkdir()
    exe=str(binary(version))
    cmd=(['nsys','profile','--trace=cuda','--sample=none','--cpuctxsw=none','--export=sqlite','-o','run'] if model=='cuda'
         else ['rocprofv3','--kernel-trace','--output-format','csv','--output-directory',str(d),'--'])
    with (d/'run.log').open('w') as f:
        subprocess.run(cmd+[exe,'--in',str(out/'tea.in'),'--problems',str(out/'tea.problems')],cwd=d,stdout=f,stderr=subprocess.STDOUT,check=True)
    if 'Outcome: PASSED' not in (d/'run.log').read_text(): raise RuntimeError(str(d))
    if model=='cuda':
        db=sqlite3.connect(str(next(d.glob('*.sqlite'))))
        rows=db.execute("SELECT s.value,k.end-k.start FROM CUPTI_ACTIVITY_KIND_KERNEL k JOIN StringIds s ON k.shortName=s.id WHERE instr(s.value,'cg_calc_')>0")
    else:
        def records():
            for path in d.rglob('*kernel_trace*.csv'):
                with path.open() as f:
                    for r in csv.DictReader(f):
                        yield r['Kernel_Name'],int(r['End_Timestamp'])-int(r['Start_Timestamp'])
        rows=records()
    ns={k:[] for k in kernels}
    for name,t in rows:
        for k in kernels:
            if k in name: ns[k].append(t)
    if model=='cuda': db.close()
    it=re.findall(r'CG:\s*(\d+) iterations',(d/'run.log').read_text())
    if len(it)!=10 or any(not a for a in ns.values()): raise RuntimeError(str(d))
    return ns,it
import random
rng=random.Random(2026)
tags=list(variants)
ref=run('V0',0)[1]
for tag in tags[1:]: run(tag,0)
summary=[model+' 2000x2000 10 steps, V0 iterations '+str(ref)]
def phase(tracing):
    name='trace' if tracing else 'wall'
    count=args.traces if tracing else args.runs
    metrics=kernels+['three_total_s'] if tracing else ['wall_s']
    vals={m:{tag:[] for tag in tags} for m in metrics}
    with (out/(name+'.csv')).open('w',newline='') as f:
        writer=csv.writer(f)
        writer.writerow(['round','variant','iterations','same_sequence','launches_p_ur_w']+metrics)
        for i in range(1,count+1):
            if i%2: order=rng.sample(tags,len(tags))
            else: order.reverse()
            for tag in order:
                print(name,i,tag,flush=True)
                launches=[]
                if tracing:
                    ns,it=trace(tag,i)
                    launches=[len(ns[k]) for k in kernels]
                    values=[statistics.mean(ns[k])/1000 for k in kernels]+[sum(map(sum,ns.values()))/1e9]
                else:
                    x,it=run(tag,i)
                    values=[x]
                writer.writerow([i,tag,' '.join(it),it==ref,str(launches)]+values)
                f.flush()
                if it!=ref: summary.append(f'{name} {tag} round {i} CG changed: {it}')
                if tracing: summary.append(f'{tag} trace {i} launches {launches}')
                for m,x in zip(metrics,values): vals[m][tag].append(x)
    for m,v in vals.items():
        summary.append(m+(' (us per launch)' if m in kernels else '')+' mean +/- SD, speedup vs V0, faster pairs')
        for tag,a in v.items():
            b=v['V0']
            summary.append('%-7s %.5f +/- %.5f   %.5fx   %d/%d'%(tag,statistics.mean(a),statistics.stdev(a),statistics.mean(b)/statistics.mean(a),sum(x<y for x,y in zip(a,b)),count))
        summary.append('control/x128 %.5fx'%(statistics.mean(v['control'])/statistics.mean(v['x128'])))
    (out/'summary.txt').write_text('\n'.join(summary)+'\n')
    print(*summary,'Results: '+str(out),sep='\n',flush=True)
phase(False)
if args.trace: phase(True)
