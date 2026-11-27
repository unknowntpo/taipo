# Classify Qwen byte-level BPE vocab by script; write keep list (sorted original ids) as int32 LE.
# usage: vocab.py <model_dir> <out.bin> [used_ids.json]
import json,sys,struct,collections,re,os
TIGHT_RE=re.compile(r"[A-Za-z0-9'.,?!\-:;%$&/\s]+")
TIGHT=os.environ.get('TIGHT')=='1'
d=sys.argv[1]
vocab=json.load(open(d+'/vocab.json',encoding='utf-8'))
tc=json.load(open(d+'/tokenizer_config.json',encoding='utf-8'))
added={int(k) for k in tc.get('added_tokens_decoder',{})}
# GPT-2 byte<->unicode table
bs=list(range(ord('!'),ord('~')+1))+list(range(0xA1,0xAD))+list(range(0xAE,0x100)); cs=bs[:]; n=0
for b in range(256):
    if b not in bs: bs.append(b); cs.append(256+n); n+=1
u2b={chr(c):b for b,c in zip(bs,cs)}
def allowed_cp(c):
    return (c<0x80 or 0x4E00<=c<=0x9FFF or 0x3400<=c<=0x4DBF or 0x3000<=c<=0x303F or 0xFF00<=c<=0xFFEF
            or 0x2000<=c<=0x206F or 0x00A0<=c<=0x00FF or 0x2100<=c<=0x214F or 0x2190<=c<=0x21FF or 0x2460<=c<=0x24FF or 0xFE30<=c<=0xFE4F)
def lead_ok(b):  # a dangling lead byte that can start an allowed code point
    return b in (0xC2,0xC3,0xE2,0xE3,0xE4,0xE5,0xE6,0xE7,0xE8,0xE9,0xEF)
def classify(tok):
    try: b=bytes(u2b[ch] for ch in tok)
    except KeyError: return 'other'
    i=0; n=len(b); kinds=set()
    while i<n and 0x80<=b[i]<0xC0: i+=1; kinds.add('frag')   # leading continuation bytes
    while i<n:
        x=b[i]; L=1 if x<0x80 else 2 if x>>5==6 else 3 if x>>4==14 else 4 if x>>3==30 else 0
        if L==0: return 'other'
        if i+L>n:
            if not lead_ok(x): return 'other'
            if L==3 and n-i==2:   # two of three bytes known: range check
                lo=((x&15)<<12)|((b[i+1]&63)<<6); hi=lo|63
                if not any(allowed_cp(c) for c in (lo,hi)): return 'other'
            kinds.add('frag'); break
        try: c=ord(b[i:i+L].decode('utf-8'))
        except UnicodeDecodeError: return 'other'
        if not allowed_cp(c): return 'other'
        kinds.add('ascii' if c<0x80 else 'cjk' if (0x4E00<=c<=0x9FFF or 0x3400<=c<=0x4DBF) else 'punct')
        i+=L
    if kinds=={'ascii'}:
        t=b.decode('ascii')
        return 'ascii' if TIGHT_RE.fullmatch(t) else 'asciicode'
    if 'cjk' in kinds: return 'cjk'
    return 'frag' if kinds=={'frag'} else 'mixed'
cnt=collections.Counter(); keep=set(added); kind={}
for tok,i in vocab.items():
    k=classify(tok); cnt[k]+=1; kind[i]=k
    if k!='other' and not (TIGHT and k=='asciicode'): keep.add(i)
maxid=max(max(vocab.values()),max(added))
keep|=set(range(max(vocab.values())+1,151936))   # all special / reserved rows
keep=sorted(keep)
print('vocab.json',len(vocab),'added',len(added),'maxid',maxid,'classes',dict(cnt),'keep',len(keep))
open(sys.argv[2],'wb').write(struct.pack('<%di'%len(keep),*keep))
if len(sys.argv)>3:
    used=json.load(open(sys.argv[3]))['ids']; ks=set(keep)
    miss=[i for i in used if i not in ks]
    uc=collections.Counter(kind.get(i,'special') for i in used)
    print('used ids',len(used),'by class',dict(uc),'missing from keep',len(miss))
