import json,sys
for l in open(sys.argv[1]):
    d=json.loads(l); o=d['out']; print(d['tag'],d['memLimit'],o['set'],'peakMB',round(o['childMaxFp'],1),'p50ms',round(o['p50ms']),'p95ms',round(o['p95ms']),'load',round(o['load1Start'],1),round(o['load1End'],1),o['start'][11:19],'empty',o['empty'])
