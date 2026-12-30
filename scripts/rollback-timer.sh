#!/usr/bin/env bash
# Stopwatch for the GitOps rollback procedure (PROCEDURE.md, Rollback).
# The bad release must already be running; the argument is the last good version.
set -euo pipefail

VERSION="${1:?usage: $0 <good-version>}"
NS=app-gitops
DEPLOY=capstone-app
APP=capstone-app
REPO="$HOME/capstone/capstone-gitops"
CSV="$HOME/capstone/results/recovery-runs.csv"
RUN_ID="$(date +%Y%m%d-%H%M%S)"
LIMIT=600   # seconds to wait for Argo CD and the rollout

mkdir -p "$(dirname "$CSV")"
[ -f "$CSV" ] || echo "run_id,method,version,step,start,end,duration_s,status" > "$CSV"

AVAIL="$HOME/capstone/results/availability.csv"
[ -f "$AVAIL" ] || echo "run_id,method,version,requests,errors,mean_latency_s,max_latency_s" > "$AVAIL"
IP=$(kubectl get svc "$DEPLOY" -n "$NS" -o jsonpath='{.spec.clusterIP}')

# --- Measurement conditions -----------------------------------------------
[ -z "$(docker ps -q)" ] || { echo "Stop all Docker containers first (docker ps is not empty)"; exit 1; }
awk '{ exit !($1 > 300) }' /proc/uptime || { echo "Server booted less than 5 minutes ago, wait"; exit 1; }
CURRENT=$(curl -s -m 2 "http://$IP/" | grep -o '"version":"[^"]*"' | cut -d'"' -f4)
[ "$CURRENT" != "$VERSION" ] || { echo "Already running $VERSION: deploy the bad release first"; exit 1; }

now() { date +%s.%N; }

record() {  # step start end status
  local dur
  dur=$(awk "BEGIN {printf \"%.3f\", $3 - $2}")
  echo "$RUN_ID,gitops,$VERSION,$1,$2,$3,$dur,$4" >> "$CSV"
  printf '  %-12s %8.1f s  %s\n' "$1" "$dur" "$4"
}

manual_step() {  # name description
  local start
  start=$(now)
  read -rp "[$1] $2 -> press Enter when done "
  record "$1" "$start" "$(now)" ok
}

app() { kubectl get application "$APP" -n argocd -o jsonpath="$1"; }

echo "Run $RUN_ID: GitOps rollback from $CURRENT to $VERSION"
read -rp "Press Enter to START the clock "

WLOG=$(mktemp)
( while true; do
    r=$(curl -s -o /dev/null -m 1 -w '%{http_code} %{time_total}' "http://$IP/" || true)
    if [ "${r%% *}" = "200" ]; then echo "ok ${r#* }"; else echo err; fi >> "$WLOG"
    sleep 0.5
  done ) &
WPID=$!
trap 'kill $WPID 2>/dev/null || true; rm -f "$WLOG"' EXIT

T0=$(now)
manual_step revert "git pull, git revert <SHA>, git push in capstone-gitops"

HEAD=$(git -C "$REPO" rev-parse HEAD)
git -C "$REPO" log -1 --format=%s | grep -q "^Revert" || { echo "HEAD is not a revert commit: press Enter only after the revert was pushed"; exit 1; }
git -C "$REPO" fetch -q origin
[ "$HEAD" = "$(git -C "$REPO" rev-parse origin/main)" ] || { echo "HEAD is not on origin/main: was the revert pushed?"; exit 1; }

echo "[detect] waiting for Argo CD to sync ${HEAD:0:7}..."
S=$(now)
until [ "$(app '{.status.sync.revision}')" = "$HEAD" ] && [ "$(app '{.status.sync.status}')" = "Synced" ]; do
  awk "BEGIN {exit !($(now) - $T0 > $LIMIT)}" && { record detect "$S" "$(now)" timeout; exit 1; }
  sleep 1
done
record detect "$S" "$(now)" ok

echo "[wait_ready] waiting for rollout and the good version..."
S=$(now)
if ! kubectl rollout status "deployment/$DEPLOY" -n "$NS" --timeout=300s >/dev/null; then
  record wait_ready "$S" "$(now)" failed; exit 1
fi
until curl -s -m 1 "http://$IP/" | grep -q "\"version\":\"$VERSION\""; do sleep 0.2; done
record wait_ready "$S" "$(now)" ok
record restored "$T0" "$(now)" ok

kill $WPID 2>/dev/null || true
REQ=$(wc -l < "$WLOG")
ERR=$(grep -c '^err' "$WLOG" || true)
LAT=$(awk '$1=="ok"{n++; s+=$2; if($2>m) m=$2} END{if(n) printf "%.3f,%.3f", s/n, m; else printf ","}' "$WLOG")
echo "$RUN_ID,gitops-rollback,$VERSION,$REQ,$ERR,$LAT" >> "$AVAIL"
echo "  availability: $REQ requests, $ERR errors, latency mean,max: $LAT s"

STATE="$(app '{.status.sync.status}')/$(app '{.status.health.status}')"
[ "$STATE" = "Synced/Healthy" ] && DRIFT=no-drift || DRIFT="DRIFT:$STATE"
record consistent "$T0" "$(now)" "$DRIFT"

echo "Done. Results appended to $CSV"
