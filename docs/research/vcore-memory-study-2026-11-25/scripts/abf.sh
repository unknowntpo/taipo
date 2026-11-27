#!/bin/zsh
# ab.sh <name> <rounds> <workloads "mem60 eval:ascend_test"> <cfg...> : interleaved rounds, order rotated each round, probes off.
# Waits up to 90 s for 1-minute load <= 10 before each run; records load at start and end either way.
source ${0:A:h}/../env.sh
P=$M/pkg/.build2/release/QParent
name=$1 rounds=$2 wls=(${=3}); shift 3; cfgs=($@)
out=$M/out/$name; mkdir -p $out; cd $out
typeset -A ENVS
ENVS[G]="QH_MODEL=$M/models/base QH_MEMLIMIT_MB=800"
ENVS[F]="QH_MODEL=$M/models/base QH_MEMLIMIT_MB=800 QH_PREFILL_NOLOGITS=1"
ENVS[E8]="QH_MODEL=$M/models/E8 QH_MEMLIMIT_MB=630"
ENVS[E8F]="QH_MODEL=$M/models/E8 QH_MEMLIMIT_MB=630 QH_PREFILL_NOLOGITS=1"
ENVS[E6]="QH_MODEL=$M/models/E6 QH_MEMLIMIT_MB=585"
ENVS[E4]="QH_MODEL=$M/models/E4 QH_MEMLIMIT_MB=540"
ENVS[E4F]="QH_MODEL=$M/models/E4 QH_MEMLIMIT_MB=540 QH_PREFILL_NOLOGITS=1"
ENVS[G8]="QH_MODEL=$M/models/base QH_MEMLIMIT_MB=800 QP_CHUNK_SAMPLES=128000"
ENVS[G6]="QH_MODEL=$M/models/base QH_MEMLIMIT_MB=800 QP_CHUNK_SAMPLES=96000"
ENVS[G5]="QH_MODEL=$M/models/base QH_MEMLIMIT_MB=800 QP_CHUNK_SAMPLES=80000"
ENVS[GCE]="QH_MODEL=$M/models/base QH_MEMLIMIT_MB=800 QH_CLEAR_AFTER_ENC=1"
ENVS[GMT]="QH_MODEL=$M/models/base QH_MEMLIMIT_MB=800 QH_MAXTOK_K=1.0 QH_MAXTOK_BASE=16"
ENVS[E6F]="QH_MODEL=$M/models/E6 QH_MEMLIMIT_MB=585 QH_PREFILL_NOLOGITS=1"
ENVS[E6FCB]="QH_MODEL=$M/models/E6 QH_MEMLIMIT_MB=585 QH_PREFILL_NOLOGITS=1 QH_CONV_BATCH=2"
ENVS[E6FCE]="QH_MODEL=$M/models/E6 QH_MEMLIMIT_MB=585 QH_PREFILL_NOLOGITS=1 QH_CLEAR_AFTER_ENC=1"
ENVS[E6FMT]="QH_MODEL=$M/models/E6 QH_MEMLIMIT_MB=585 QH_PREFILL_NOLOGITS=1 QH_MAXTOK_K=1.0 QH_MAXTOK_BASE=16"
ENVS[E6FL]="QH_MODEL=$M/models/E6 QH_MEMLIMIT_MB=545 QH_PREFILL_NOLOGITS=1"
l1() { sysctl -n vm.loadavg | awk '{print $2}' }
waitload() { local n=0; while (( $(l1) > 10.0 && n < 2 )); do /bin/sleep 10; n=$((n+1)); done }
for r in {${R0:-1}..$rounds}; do
  k=$(( (r-1) % ${#cfgs} ))
  order=(${cfgs[$((k+1)),-1]} ${cfgs[1,$k]})
  for wl in $wls; do for c in $order; do
    waitload; t=$(date -u +%TZ); l0=$(l1)
    if [[ $wl == mem60 ]]; then
      o=$(env QH_CACHE_MB=1000 QP_CLEAR=0 QP_MINSPEECH_MS=150 QH_AUDIO_QUANT=1 QP_TEXT_OUT=$out/text-$c-r$r.txtjsonl ${=ENVS[$c]} $P mem60 > mem60-$c-r$r.jsonl; tail -2 mem60-$c-r$r.jsonl | head -1)
    else
      o=$(env QH_CACHE_MB=1000 QP_CLEAR=0 QP_MINSPEECH_MS=150 QH_AUDIO_QUANT=1 ${=ENVS[$c]} $P eval ${wl#eval:} $out/eval-$c-${wl#eval:}-r$r.txtjsonl | tail -1)
    fi
    echo "{\"cfg\":\"$c\",\"r\":$r,\"wl\":\"$wl\",\"t\":\"$t\",\"l0\":$l0,\"l1\":$(l1),\"out\":$o}" >> summary.jsonl
  done; done
done
echo DONE
