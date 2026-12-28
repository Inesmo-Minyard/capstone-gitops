#!/usr/bin/env bash
# Measures a fully automated GitOps deployment:
# git tag -> GitHub Actions (test, build, deploy) -> commit in capstone-gitops
# -> Argo CD sync -> rolling update -> Service answers with the new version.
set -euo pipefail

VERSION="${1:?usage: $0 <version>   e.g. $0 0.3.5}"
TAG="v$VERSION"
APP_DIR="$HOME/capstone/capstone-app"
GITOPS_DIR="$HOME/capstone/capstone-gitops"
GITOPS_URL="https://github.com/Inesmo-Minyard/capstone-gitops.git"
NS=app-gitops
DEPLOY=capstone-app
TIMEOUT=600
CSV="$HOME/capstone/results/gitops-runs.csv"
AVAIL="$HOME/capstone/results/availability.csv"
RUN_ID="$(date +%Y%m%d-%H%M%S)"

mkdir -p "$(dirname "$CSV")"
[ -f "$CSV" ]   || echo "run_id,method,version,step,start,end,duration_s,status" > "$CSV"
[ -f "$AVAIL" ] || echo "run_id,method,version,requests,errors,mean_latency_s,max_latency_s" > "$AVAIL"

now() { date +%s.%N; }

record() {  # step start end status
  local dur
  dur=$(awk "BEGIN {printf \"%.3f\", $3 - $2}")
  echo "$RUN_ID,gitops,$VERSION,$1,$2,$3,$dur,$4" >> "$CSV"
  printf '  %-10s %8.1f s  %s\n' "$1" "$dur" "$4"
}

fail() {  # step start
  record "$1" "$2" "$(now)" failed
  echo "Run $RUN_ID FAILED at step $1"
  exit 1
}

check_timeout() {  # step start
  if (( $(date +%s) - ${T0%.*} > TIMEOUT )); then fail "$1" "$2"; fi
}

remote_head() { local h; until h=$(git ls-remote "$GITOPS_URL" refs/heads/main 2>/dev/null | cut -f1) && [ -n "$h" ]; do sleep 2; done; echo "$h"; }
argo_revision() { kubectl get application capstone-app -n argocd -o jsonpath='{.status.history[-1:].revision}'; }

# --- Preconditions ---------------------------------------------------------
cd "$APP_DIR"
[ -z "$(git status --porcelain)" ] || { echo "capstone-app has uncommitted changes"; exit 1; }
if git rev-parse -q --verify "refs/tags/$TAG" >/dev/null; then echo "tag $TAG already exists"; exit 1; fi
OLD_HEAD=$(remote_head)
IP=$(kubectl get svc "$DEPLOY" -n "$NS" -o jsonpath='{.spec.clusterIP}')
# --- Measurement conditions -----------------------------------------------
[ -z "$(docker ps -q)" ] || { echo "Stop all Docker containers first (docker ps is not empty)"; exit 1; }
awk '{ exit !($1 > 300) }' /proc/uptime || { echo "Server booted less than 5 minutes ago, wait"; exit 1; }
# --- Background availability probe ----------------------------------------
WLOG=$(mktemp)
( while true; do
    r=$(curl -s -o /dev/null -m 1 -w '%{http_code} %{time_total}' "http://$IP/" || true)
    if [ "${r%% *}" = "200" ]; then echo "ok ${r#* }"; else echo err; fi >> "$WLOG"
    sleep 0.5
  done ) &
WPID=$!
trap 'kill $WPID 2>/dev/null || true; rm -f "$WLOG"' EXIT

echo "Run $RUN_ID: GitOps deployment of $TAG"

# --- 1. push ---------------------------------------------------------------
T0=$(now)
git tag "$TAG"
git push -q origin "$TAG"
T1=$(now)
record push "$T0" "$T1" ok

# --- 2. ci: wait for the CI commit in capstone-gitops ----------------------
echo "  waiting for CI to commit to capstone-gitops..."
while NEW_HEAD=$(remote_head); [ "$NEW_HEAD" = "$OLD_HEAD" ]; do
  check_timeout ci "$T1"
  sleep 2
done
until git -C "$GITOPS_DIR" fetch -q origin 2>/dev/null; do sleep 2; done
T_COMMIT=$(git -C "$GITOPS_DIR" log -1 --format=%ct "$NEW_HEAD")
record ci "$T1" "$T_COMMIT" ok

# --- 3. detect: wait until Argo CD starts deploying that commit -----------
echo "  waiting for Argo CD..."
while [ "$(argo_revision)" != "$NEW_HEAD" ]; do
  check_timeout detect "$T_COMMIT"
  sleep 1
done
START_ISO=$(kubectl get application capstone-app -n argocd -o jsonpath='{.status.history[-1:].deployStartedAt}')
T_START=$(date -d "$START_ISO" +%s)
record detect "$T_COMMIT" "$T_START" ok

# --- 4. rollout: same definition of done as the manual method --------------
echo "  waiting for rollout and new version..."
kubectl rollout status "deployment/$DEPLOY" -n "$NS" --timeout=300s >/dev/null || fail rollout "$T_START"
until curl -s -m 1 "http://$IP/" | grep -q "\"version\":\"$VERSION\""; do
  check_timeout rollout "$T_START"
  sleep 0.2
done
T_END=$(now)
record rollout "$T_START" "$T_END" ok

# --- Availability ----------------------------------------------------------
kill $WPID 2>/dev/null || true
REQ=$(wc -l < "$WLOG")
ERR=$(grep -c '^err' "$WLOG" || true)
LAT=$(awk '$1=="ok"{n++; s+=$2; if($2>m) m=$2} END{if(n) printf "%.3f,%.3f", s/n, m; else printf ","}' "$WLOG")
echo "$RUN_ID,gitops,$VERSION,$REQ,$ERR,$LAT" >> "$AVAIL"

printf 'End-to-end: %.1f s, requests during run: %s, errors: %s\n' \
  "$(awk "BEGIN {print $T_END - $T0}")" "$REQ" "$ERR"
