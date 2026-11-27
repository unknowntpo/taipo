import json,sys,statistics as st,collections
g=collections.defaultdict(list)
for l in open(sys.argv[1]):
    d=json.loads(l); o=d['out']; g[(d['wl'],d['cfg'])].append((o['childMaxFp'],d['l0'],d['l1'],o.get('chunkMsP50',o.get('p50ms')),o.get('chunkMsP95',o.get('p95ms')),d['t']))
for k in sorted(g):
    v=g[k]; p=sorted(x[0] for x in v)
    print(k,'n',len(v),'peak med',round(st.median(p),1),'min',round(p[0],1),'max',round(p[-1],1),'mean',round(st.mean(p),1),
          'load',round(min(min(x[1],x[2]) for x in v),1),'-',round(max(max(x[1],x[2]) for x in v),1),'p50ms med',round(st.median(x[3] for x in v)),'p95ms med',round(st.median(x[4] for x in v)),v[0][5],'..',v[-1][5])
    if len(sys.argv)>2: print('   peaks',[round(x[0],1) for x in v],'load0',[round(x[1],1) for x in v])
