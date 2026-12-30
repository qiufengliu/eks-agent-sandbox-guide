#!/usr/bin/env bash
# Measure Pod creationTimestamp -> Ready for one RuntimeClass (1 s resolution).
# Usage: measure-startup.sh <runtimeClass|runc> [runs]   env: NAMESPACE, IMAGE, TIMEOUT
set -euo pipefail

RUNTIME=${1:?usage: $0 <runtimeClass|runc> [runs]}
RUNS=${2:-5}
NAMESPACE=${NAMESPACE:-sandbox-test}
IMAGE=${IMAGE:-public.ecr.aws/docker/library/busybox:1.36}
TIMEOUT=${TIMEOUT:-600s}
POD="startup-${RUNTIME}-$$"
[[ $RUNS =~ ^[1-9][0-9]*$ ]] || { echo "runs must be a positive integer" >&2; exit 2; }

epoch() { date -u -d "$1" +%s 2>/dev/null || date -u -j -f %Y-%m-%dT%H:%M:%SZ "$1" +%s; }
cleanup() { kubectl -n "$NAMESPACE" delete pod "$POD" --ignore-not-found --grace-period=1 --wait=true >/dev/null; }
trap cleanup EXIT

run_once() {
  local rc=""
  [[ $RUNTIME == runc ]] || rc="runtimeClassName: $RUNTIME"
  kubectl -n "$NAMESPACE" apply -f - >/dev/null <<YAML
apiVersion: v1
kind: Pod
metadata:
  name: $POD
spec:
  $rc
  restartPolicy: Never
  automountServiceAccountToken: false
  containers:
    - name: main
      image: $IMAGE
      command: ["sleep", "3600"]
      resources:
        requests: { cpu: "2", memory: 512Mi }
        limits: { cpu: "2", memory: 512Mi }
YAML
  kubectl -n "$NAMESPACE" wait "pod/$POD" --for=condition=Ready --timeout="$TIMEOUT" >/dev/null
  local created ready
  created=$(kubectl -n "$NAMESPACE" get pod "$POD" -o jsonpath='{.metadata.creationTimestamp}')
  ready=$(kubectl -n "$NAMESPACE" get pod "$POD" -o jsonpath='{.status.conditions[?(@.type=="Ready")].lastTransitionTime}')
  SECONDS_TAKEN=$(( $(epoch "$ready") - $(epoch "$created") ))
  cleanup
}

run_once
echo "$RUNTIME warm-up (may include node launch and image pull): ${SECONDS_TAKEN}s"
results=()
for ((i = 1; i <= RUNS; i++)); do
  run_once
  results+=("$SECONDS_TAKEN")
  echo "$RUNTIME run $i: ${SECONDS_TAKEN}s"
done
printf '%s\n' "${results[@]}" | sort -n | awk -v r="$RUNTIME" \
  '{v[NR]=$1} END {m=(NR%2)?v[(NR+1)/2]:(v[NR/2]+v[NR/2+1])/2; printf "%s n=%d min=%ds median=%.1fs max=%ds\n", r, NR, v[1], m, v[NR]}'
