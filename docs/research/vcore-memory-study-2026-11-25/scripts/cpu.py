# MLX device comparison (Python mlx-qwen3-asr 0.4.4). Numbers only. usage: cpu.py <model_dir> <cpu|gpu> <n>
import sys, os, time, wave, json, resource
import numpy as np, mlx.core as mx
dev=sys.argv[2]
if dev=='cpu': mx.set_default_device(mx.cpu)
from mlx_qwen3_asr import Session
root=os.path.expanduser("~/Library/Application Support/Taipo/asr-eval-public/ascend_mixed")
ids=[l.split("\t",1)[0] for l in open(root+"/sentences.tsv",encoding="utf-8").read().splitlines() if l]
ids=[i for i in ids if os.path.exists(f"{root}/{i}.wav")][:int(sys.argv[3])]
def wav(i):
    with wave.open(f"{root}/{i}.wav") as w: return np.frombuffer(w.readframes(w.getnframes()),dtype=np.int16).astype(np.float32)/32768
t0=time.perf_counter(); s=Session(sys.argv[1],dtype=mx.float16); s.transcribe((wav(ids[0]),16000),language="Chinese"); warm=time.perf_counter()-t0
tot=0; aud=0; lat=[]; chars=0
for i in ids:
    x=wav(i); t=time.perf_counter(); r=s.transcribe((x,16000),language="Chinese"); dt=time.perf_counter()-t
    tot+=dt; aud+=len(x)/16000; lat.append(dt/(len(x)/16000)); chars+=len(r.text)
lat.sort()
print(json.dumps({"device":dev,"n":len(ids),"loadPlusFirstS":round(warm,2),"audioS":round(aud,1),"wallS":round(tot,1),"rtf":round(tot/aud,3),"rtfP50":round(lat[len(lat)//2],3),"rtfMax":round(lat[-1],3),
  "outChars":chars,"maxrssMB":round(resource.getrusage(resource.RUSAGE_SELF).ru_maxrss/1e6,1),"mlxPeakMB":round(mx.get_peak_memory()/1e6,1),"load1":round(os.getloadavg()[0],1)}))
