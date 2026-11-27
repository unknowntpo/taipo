# paired-by-round differences with bootstrap CI (10,000 resamples, seed 2026). usage: abdiff.py summary.jsonl A:B ...
import json,sys,random,statistics as st,collections
d=collections.defaultdict(dict)
for l in open(sys.argv[1]):
    x=json.loads(l); d[x['cfg']][x['r']]=x['out']['childMaxFp']
for pair in sys.argv[2:]:
    a,b=pair.split(':'); rs=sorted(set(d[a])&set(d[b])); diff=[d[b][r]-d[a][r] for r in rs]
    rng=random.Random(2026); bs=sorted(st.mean(rng.choice(diff) for _ in diff) for _ in range(10000))
    print(f'{b} - {a}: n={len(diff)} mean {st.mean(diff):.1f} MB, median {st.median(diff):.1f}, CI95 [{bs[250]:.1f}, {bs[9749]:.1f}], rounds with {b} lower: {sum(x<0 for x in diff)}')
