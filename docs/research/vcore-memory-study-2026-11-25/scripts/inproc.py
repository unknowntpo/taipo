import json,sys
for f in sys.argv[1:]:
    rows=[json.loads(l) for l in open(f)]
    print('==',f.split('/')[-1])
    s=rows[0]; print(' start fp',round(s['fp'],1),'gfx',round(s['gfx'],1),'load',round(s['load1'],1),s['t'])
    for m in ['inproc-loaded','inproc-recognized','inproc-unloaded','inproc-settled']:
        r=[x for x in rows if x['mode']==m]
        for k in ['fp','gfx','internal','mlxActive','mlxCache']:
            print(' ',m[7:],k,[round(x[k],1) for x in r])
    r=[x for x in rows if x['mode']=='inproc-settled']; print('  lifetime max',[round(x['childMaxFp'],1) for x in r],'load',[round(x['load1'],1) for x in r])
    r=[x for x in rows if x['mode']=='inproc-loaded']; print('  loadMs',[round(x['loadMs']) for x in r])
    r=[x for x in rows if x['mode']=='inproc-unloaded']; print('  beforeClear fp',[round(x['beforeClear']['fp'],1) for x in r],'mlxCache',[round(x['beforeClear']['mlxCache'],1) for x in r])
