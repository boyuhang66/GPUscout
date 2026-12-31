"""Run from the V2 hipSZ root. No edits to that tree and no install."""
import argparse,csv,math,re,shutil,statistics,subprocess,tempfile
from pathlib import Path
p=argparse.ArgumentParser(description=__doc__)
p.add_argument('--runs',type=int,default=1)
p.add_argument('--prepare-only',action='store_true')
p.add_argument('--cmake',action='append',default=[],help='e.g. --cmake=-DCMAKE_HIP_FLAGS=-g')
a=p.parse_args()
if a.runs<1:p.error('runs must be positive')
root=Path.cwd()
if not (root/'tests/hipSZ_test_f64_3D.cpp').is_file():p.error('Run in the V2 hipSZ root')
out=Path(tempfile.mkdtemp(prefix='hipsz-v3-',dir=root.parent))
print('Results',out,flush=True)
target='hipSZ_test_f64_3D'
bins={}
for n in (32,4):
 src=out/f'src-{n}'
 build=out/f'build-{n}'
 shutil.copytree(root,src,ignore=shutil.ignore_patterns('.git','build','build-*','install','cmake-build-*','*.o','*.so','*.a'))
 if n!=32:
  subprocess.run(['git','apply','--whitespace=nowarn',str((Path(__file__).resolve().parents[2] / 'hipsz/patches/02-compression.patch').resolve())],cwd=src,check=True)
  h=src/'include/hipSZ/hipSZ_kernels_3D_f64.h'
  key='#define HIPSZ_ENCODE_TILES_3D_F64 4'
  if h.read_text().count(key)!=1:raise RuntimeError('Unexpected header')
  h.write_text(h.read_text().replace(key,key[:-1]+str(n)))
 if a.prepare_only:continue
 subprocess.run(['cmake','-S',src,'-B',build,'-DCMAKE_HIP_ARCHITECTURES=gfx90a','-DCMAKE_BUILD_TYPE=Release','-DhipSZ_BUILD_TESTS=ON','-DhipSZ_BUILD_EXAMPLES=OFF',*a.cmake],check=True)
 subprocess.run(['cmake','--build',build,'--target',target,'-j','4'],check=True)
 bins[n]=build/'tests/bin'/target
if a.prepare_only:quit()
ref={}
data={}
with (out/'results.csv').open('w',newline='') as f:
 w=csv.writer(f)
 w.writerow(['run','tiles','mode','compression_GBs','decompression_GBs','ratio'])
 for r in range(a.runs):
  order=list(bins)
  for n in order[r%len(order):]+order[:r%len(order)]:
   log=out/f'run-{r+1}-{n}.log'
   print('Running',log,flush=True)
   with log.open('w') as stream:
    subprocess.run([bins[n]],cwd=out,stdout=stream,stderr=subprocess.STDOUT,check=True,timeout=240)
   s=log.read_text()
   if s.count('Pass error check!')!=3 or 'Fail error check' in s:raise RuntimeError(log)
   for letter,mode in zip('fpo',('fixed','plain','outlier')):
    vals=[]
    for field in [r'compression\s+end-to-end speed',r'decompression\s+end-to-end speed','compression ratio']:
     value,=re.findall('hipSZ-'+letter+r'\s+'+field+r':\s*(\S+)',s)
     vals.append(float(value))
    if not all(math.isfinite(x) and x>0 for x in vals) or vals[-1]!=ref.setdefault(mode,vals[-1]):raise RuntimeError(log)
    w.writerow([r+1,n,mode,*vals]);f.flush()
    data.setdefault((mode,n),[]).append(vals[0])
with (out/'summary.csv').open('w',newline='') as f:
 w=csv.writer(f)
 w.writerow(['mode','tiles','mean_GBs','median_GBs','sd_GBs','speedup_mean'])
 for (mode,n),v in data.items():
  avg=statistics.mean(v)
  row=[mode,n,avg,statistics.median(v),statistics.stdev(v) if len(v)>1 else '',avg/statistics.mean(data[mode,32])]
  w.writerow(row);print(*row)
print('Results',out)
