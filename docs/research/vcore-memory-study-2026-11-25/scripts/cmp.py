import sys,mlx.core as mx
a=mx.load(sys.argv[1]); b=mx.load(sys.argv[2])
print('keys',len(a),len(b),'only a',len(set(a)-set(b)),'only b',len(set(b)-set(a)))
same=0; diff=[]
for k in a:
    if k in b:
        if a[k].shape==b[k].shape and a[k].dtype==b[k].dtype and mx.array_equal(a[k],b[k]).item(): same+=1
        else: diff.append((k,a[k].dtype,b[k].dtype,a[k].shape,b[k].shape))
print('identical',same,'different',len(diff)); print(diff[:6])
