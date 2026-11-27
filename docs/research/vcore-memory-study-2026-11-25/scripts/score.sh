#!/bin/zsh
# score.sh <champion> <candidate> : paired comparison on the 3 sets (numbers only)
source ${0:A:h}/../env.sh
B=${M:h}/spec034-stage0
cd $M/scorecwd
for s in ascend_mixed ascend_test common_voice_zh_tw; do
  for e in $1 $2; do [ -f $M/score/$s/results/$e.jsonl ] || cp $M/out/ev/${e#ms-}-$s.txtjsonl $M/score/$s/results/$e.jsonl; done
  echo "== $s $1:$2 load $(sysctl -n vm.loadavg | awk '{print $2}')"
  $B/bin/taipo-asr-debug score --dir $M/score/$s --tier public_tier1 --verify-manifest $M/score/$s/manifest.json --compare $1:$2 --quiet 2>&1 | grep -v 'git repository' | cut -c1-400
done
