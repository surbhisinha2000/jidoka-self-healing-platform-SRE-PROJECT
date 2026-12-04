#!/usr/bin/env bash
# Inject 6 failures into jidoka-app and measure how long each takes to recover (MTTR).
# MTTR = time from fault injection until all replicas are Ready again and the service returns HTTP 200.
# Usage: ./chaos/chaos.sh [scenario...]   (default: all)
set -uo pipefail

NS=jidoka
DEPLOY=jidoka-app
TIMEOUT=240
RESULTS=chaos/results.md

pods()      { kubectl -n $NS get pods -l app=$DEPLOY --field-selector=status.phase=Running -o name | cut -d/ -f2; }
first_pod() { pods | head -1; }
nodes()     { kubectl get nodes -o jsonpath='{.items[*].metadata.name}'; }
chaos()     { kubectl -n $NS exec "$1" -- python -c \
                "import urllib.request as u; u.urlopen(u.Request('http://localhost:8000/chaos/$2', method='POST'))" \
                >/dev/null 2>&1 || true; }

healthy() {
  local want ready
  want=$(kubectl -n $NS get deploy $DEPLOY -o jsonpath='{.spec.replicas}')
  ready=$(kubectl -n $NS get deploy $DEPLOY -o jsonpath='{.status.readyReplicas}')
  [[ "$ready" == "$want" ]] || return 1
  [[ $(kubectl -n $NS get pods -l app=$DEPLOY --no-headers | wc -l) == "$want" ]] || return 1
  # 20 requests through the Service must all succeed
  kubectl -n $NS exec "$(first_pod)" -- python -c "
import urllib.request as u
for _ in range(20): assert u.urlopen('http://$DEPLOY/', timeout=3).status == 200" >/dev/null 2>&1
}

wait_recovery() {   # prints seconds taken, or FAIL
  local start=$SECONDS
  sleep 5
  until healthy; do
    (( SECONDS - start > TIMEOUT )) && { echo FAIL; return; }
    sleep 2
  done
  echo $(( SECONDS - start ))
}

# ---------------- scenarios ----------------
pod-delete()  { kubectl -n $NS delete pod "$(first_pod)" --wait=false; }
crash-loop()  { local p; p=$(first_pod); for _ in 1 2 3; do chaos "$p" crash; sleep 15; done; }
oom()         { chaos "$(first_pod)"
