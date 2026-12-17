# Group-level MER on the mem60 workload (ascend_mixed concatenated into >= 60 s groups). Numbers only.
# usage: gscore.py <dir with text-<cfg>-r<r>.txtjsonl> <baseline cfg> <cfg...>
# Tokens: one CJK character or one lower-cased Latin/digit run; punctuation dropped; OpenCC s2twp on hypothesis and reference.
import sys,os,json,re,wave,random,glob
import opencc
cc=opencc.OpenCC('s2twp')
root=os.path.expanduser('~/Library/Application Support/Taipo/asr-eval-public/ascend_mixed')
def toks(s):
    s=cc.convert(s).lower()
    return re.findall(r"[\u3400-\u9fff]|[a-z0-9']+",s)
refs=[]; cur=[]; n=0
for line in open(root+'/sentences.tsv',encoding='utf-8'):
    p=line.rstrip('\n').split('\t')
    w=root+'/'+p[0]+'.wav'
    if not os.path.exists(w): continue
    with wave.open(w) as f: n+=f.getnframes()
    cur.append(p[1])
    if n>=960000: refs.append(toks(' '.join(cur))); cur=[]; n=0
def ed(a,b):
    d=list(range(len(b)+1))
    for i,x in enumerate(a,1):
        p=d[0]; d[0]=i
        for j,y in enumerate(b,1):
            q=d[j]; d[j]=min(d[j]+1,d[j-1]+1,p+(x!=y)); p=q
    return d[-1]
def load(cfg):
    out=[]
    for f in sorted(glob.glob(f'{sys.argv[1]}/text-{cfg}-r*.txtjsonl')):
        g={}
        for l in open(f,encoding='utf-8'):
            d=json.loads(l); g[d['g']]=toks(' '.join(d['parts']))
        if len(g)==len(refs): out.append([ed(refs[i],g[i+1]) for i in range(len(refs))])
    return out
N=[len(r) for r in refs]
base=load(sys.argv[2])
print('groups',len(refs),'ref tokens',sum(N),'baseline',sys.argv[2],'rounds',len(base),'MER %',[round(100*sum(e)/sum(N),2) for e in base])
for cfg in sys.argv[3:]:
    c=load(cfg)
    if not c: print(cfg,'no data'); continue
    same=sum(1 for e in c if e==c[0])
    b0,c0=base[0],c[0]
    rng=random.Random(2026); ds=[]
    for _ in range(10000):
        idx=[rng.randrange(len(N)) for _ in N]; t=sum(N[i] for i in idx)
        ds.append(100*(sum(c0[i] for i in idx)-sum(b0[i] for i in idx))/t)
    ds.sort()
    print(cfg,'rounds',len(c),'identical-error-rounds',same,'MER %',round(100*sum(c0)/sum(N),2),'delta pp (cfg-baseline, + = worse)',round(100*(sum(c0)-sum(b0))/sum(N),2),'CI95',[round(ds[250],2),round(ds[9749],2)])
