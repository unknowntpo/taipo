#!/bin/zsh
# ev.sh <variant> <memLimitMB> <tag> [extra env...] : whole-utterance eval on the 3 Tier 1 sets under setting G (cache 1000 MB, no clear)
source ${0:A:h}/../env.sh
P=$M/pkg/.build2/release/QParent
v=$1 ml=$2 tag=$3; shift 3
mkdir -p $M/out/ev; cd $M/out/ev
for s in ascend_mixed ascend_test common_voice_zh_tw; do
  o=$(env QH_MEMLIMIT_MB=$ml QH_CACHE_MB=1000 QP_CLEAR=0 QP_MINSPEECH_MS=150 QH_AUDIO_QUANT=1 QH_MODEL=$M/models/$v QP_ENGINE=ms-$tag "$@" $P eval $s $PWD/$tag-$s.txtjsonl | tail -1)
  echo "{\"tag\":\"$tag\",\"variant\":\"$v\",\"memLimit\":$ml,\"extra\":\"$*\",\"out\":$o}" >> summary.jsonl
done
