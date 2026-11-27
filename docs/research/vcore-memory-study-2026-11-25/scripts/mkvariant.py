# Build a weight variant from the bf16 MLX checkpoint.
# usage: mkvariant.py <bf16_dir> <tok_dir> <out_dir> enc=<bits|0> dec=<bits> emb=<bits> [encattn=<bits>] [keep=<keep.bin>]
# bits 0 = keep bf16. Group size 64, affine (mx.quantize), scales/biases stored bf16 (same as mlx-community 4-bit).
import sys,os,json,struct,shutil
import mlx.core as mx
src,tok,out=sys.argv[1:4]; opt=dict(a.split('=') for a in sys.argv[4:])
enc=int(opt.get('enc',0)); dec=int(opt.get('dec',4)); emb=int(opt.get('emb',4)); encattn=int(opt.get('encattn',enc)); keep=opt.get('keep')
os.makedirs(out,exist_ok=False)
w=mx.load(src+'/model.safetensors')
cfg=json.load(open(src+'/config.json'))
q={'group_size':64,'bits':4,'mode':'affine'}
res={}; stat={}
rows=None
if keep:
    raw=open(keep,'rb').read(); rows=list(struct.unpack('<%di'%(len(raw)//4),raw))
for k,v in w.items():
    bits=0
    if k.endswith('.weight') and v.ndim==2 and v.shape[-1]%64==0:
        if k=='model.embed_tokens.weight': bits=emb
        elif k.startswith('model.'): bits=dec
        elif k.startswith('audio_tower.'): bits=encattn if '.self_attn.' in k else enc
    if k=='model.embed_tokens.weight' and rows is not None:
        v=v[mx.array(rows)]
    if bits:
        wq,sc,bi=mx.quantize(v.astype(mx.float32),group_size=64,bits=bits)
        base=k[:-7]
        res[k]=wq; res[base+'.scales']=sc.astype(mx.bfloat16); res[base+'.biases']=bi.astype(mx.bfloat16)
        if bits!=4: q[base]={'group_size':64,'bits':bits}
        grp=k.split('.')[0]+(':emb' if 'embed' in k else '')
        stat[grp]=stat.get(grp,0)+wq.nbytes+2*sc.astype(mx.bfloat16).nbytes
    else:
        res[k]=v; grp=k.split('.')[0]+':fp'; stat[grp]=stat.get(grp,0)+v.nbytes
mx.eval(list(res.values()))
mx.save_safetensors(out+'/model.safetensors',res,metadata={'format':'mlx'})
cfg['quantization']=q; cfg['quantization_config']=q
if rows is not None:
    cfg['thinker_config']['text_config']['vocab_size']=len(rows)
    shutil.copy(keep,out+'/vocab_map.bin')
json.dump(cfg,open(out+'/config.json','w'),indent=1)
for f in ['vocab.json','merges.txt','tokenizer_config.json','preprocessor_config.json','generation_config.json','chat_template.json','tokenizer.json']:
    if os.path.exists(tok+'/'+f): shutil.copy(tok+'/'+f,out+'/'+f)
print(os.path.basename(out),{k:round(v/1e6,1) for k,v in stat.items()},'file MB',round(os.path.getsize(out+'/model.safetensors')/1e6,1))
