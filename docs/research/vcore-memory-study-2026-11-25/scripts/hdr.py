import json,struct,sys,collections,re
p=sys.argv[1]
f=open(p,'rb'); n=struct.unpack('<Q',f.read(8))[0]; h=json.loads(f.read(n))
meta=h.pop('__metadata__',None)
tot=0; g=collections.Counter(); dt=collections.Counter(); rows=[]
for k,v in h.items():
    sz=v['data_offsets'][1]-v['data_offsets'][0]; tot+=sz; dt[v['dtype']]+=sz
    k2=re.sub(r'\.layers\.\d+\.','.layers.N.',k)
    parts=k2.split('.')
    grp='.'.join(parts[:2]) if not k2.startswith('model.layers') else 'model.layers'
    kind=parts[-1]
    g[(grp,kind,v['dtype'])]+=sz
    rows.append((sz,k,v['dtype'],v['shape']))
print('meta',meta,'tensors',len(h),'total MB',tot/1e6,'header',n)
print('dtype',{k:round(v/1e6,2) for k,v in dt.items()})
for (k,v) in sorted(g.items(),key=lambda x:-x[1]): print(round(v/1e6,2),k)
print('--top')
for r in sorted(rows,reverse=True)[:14]: print(round(r[0]/1e6,2),*r[1:])
if len(sys.argv)>2:
    for r in sorted(rows,key=lambda r:r[1]):
        if re.search(sys.argv[2],r[1]): print(r)
