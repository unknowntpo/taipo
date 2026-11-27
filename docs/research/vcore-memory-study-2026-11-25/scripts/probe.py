import json,sys,statistics as st
names={0:'idle',1:'mel',2:'encConv',3:'encLayers',4:'encPost',5:'merge',6:'prefill',7:'firstTok',8:'decode',9:'detok'}
for f in sys.argv[1:]:
    R=[json.loads(l) for l in open(f)]; R=[r for r in R if 'probe' in r]
    print('==',f.split('/')[-1],'requests',len(R),'audio s med',round(st.median(r['samples']/16000 for r in R),1),'max',round(max(r['samples']/16000 for r in R),1))
    def q(xs,p): xs=sorted(xs); return xs[min(len(xs)-1,int(p*len(xs)))]
    mp=[r['probe']['mlxPeakReq'] for r in R]; print(' MLX peak per request MB: med',round(st.median(mp),1),'p95',round(q(mp,.95),1),'max',round(max(mp),1))
    sm=[r['probe']['s'] for r in R]
    fp=[s['maxFp'] for s in sm]; print(' sampled max footprint MB: med',round(st.median(fp),1),'p95',round(q(fp,.95),1),'max',round(max(fp),1))
    off=[s['gfx']-s['active']-s['cache'] for s in sm]; print(' off-accounting graphics at peak (gfx-active-cache) MB: med',round(st.median(off),1),'p95',round(q(off,.95),1),'max',round(max(off),1))
    act=[s['active'] for s in sm]; ca=[s['cache'] for s in sm]; print(' at peak: MLX active med',round(st.median(act),1),'max',round(max(act),1),' cache med',round(st.median(ca),1),'max',round(max(ca),1),' internal med',round(st.median(s['internal'] for s in sm),1))
    import collections; c=collections.Counter(names[s['stage']] for s in sm); print(' stage of sampled peak:',dict(c))
    # per-stage max footprint relative to request end footprint
    for st_ in ['2','3','4','6','7','8']:
        v=[r['probe']['stageMaxFp'].get(st_) for r in R]; v=[x for x in v if x]
        if v: print('  stage',names[int(st_)],'max fp MB med',round(st.median(v),1),'p95',round(q(v,.95),1),'max',round(max(v),1))
    print(' end-of-request fp med',round(st.median(r['probe']['fpEnd'] for r in R),1),' gen tokens max',max(r['gen'] for r in R),' audio tokens max',max(r['probe']['stats'].get('audioTokens',0) for r in R),'prompt tokens max',max(r['probe']['stats'].get('promptTokens',0) for r in R))
