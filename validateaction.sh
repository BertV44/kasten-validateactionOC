#!/usr/bin/env bash
# ------------------------------------------------------------
# Script: get-latest-restore-ocp.sh
# Works with OpenShift 4 clusters (oc CLI).
# Lists namespaces, randomly or interactively selects one,
# finds latest Kasten RestorePoint, creates ValidateAction,
# monitors progress, and outputs metrics/logs.
# ------------------------------------------------------------

set -euo pipefail

# ==== CONFIG ====
PROM_FILE="/var/lib/node_exporter/textfile_collector/kasten_validateaction.prom"
LOGFILE="/tmp/kasten-validateaction.log"
PARALLEL_JOBS=3  # used if --all mode is triggered

# ==== LOGGING ====
log() {
  echo "[$(date '+%Y-%m-%d %H:%M:%S')] $*" | tee -a "$LOGFILE"
}

# ==== CLI SELECTION ====
if command -v oc &>/dev/null; then
  KUBECTL="oc"
else
  KUBECTL="kubectl"
fi

# ==== RANDOM NAMESPACE SUPPORT ====
if [[ "${1:-}" == "--random" ]]; then
  NS=$($KUBECTL get ns --no-headers -o custom-columns=":metadata.name" | shuf -n 1)
  log "🎲 Randomly selected namespace: $NS"
else
  echo "=== Available namespaces ==="
  $KUBECTL get ns --no-headers -o custom-columns=":metadata.name"
  echo "============================"
  read -rp "Enter the concerned namespace: " NS
fi

# ==== VALIDATE NAMESPACE ====
if ! $KUBECTL get ns "$NS" &>/dev/null; then
  log "❌ Namespace '$NS' does not exist."
  exit 1
fi

log "🔍 Searching latest RestorePoint in namespace '$NS'..."

LATEST_RP=$(
  $KUBECTL get restorepoints.apps.kio.kasten.io -n "$NS" \
    --sort-by=.metadata.creationTimestamp \
    -o jsonpath='{.items[-1:].metadata.name}' 2>/dev/null || true
)

if [[ -z "${LATEST_RP:-}" ]]; then
  log "⚠️  No RestorePoint found in namespace '$NS'."
  exit 0
fi

log "✅ Found latest RestorePoint: $LATEST_RP"

read -rp "Enter percentage of files to verify (1–100): " PCT
if ! [[ "$PCT" =~ ^[0-9]+$ ]] || [ "$PCT" -lt 1 ] || [ "$PCT" -gt 100 ]; then
  log "❌ Invalid percentage value. Must be 1–100."
  exit 1
fi

TMP_FILE=$(mktemp)
cat > "$TMP_FILE" <<EOF
apiVersion: actions.kio.kasten.io/v1alpha1
kind: ValidateAction
metadata:
  generateName: validate-sample-app-
  namespace: kasten-io
spec:
  volumeDataCheckOptions:
    verifyFilesPercent: "$PCT"
    failFast: false
  subject:
    kind: RestorePoint
    name: $LATEST_RP
    namespace: $NS
EOF

log "✅ Creating ValidateAction for restore point '$LATEST_RP'..."
START_TIME=$(date +%s)

VALIDATE_NAME=$($KUBECTL create -f "$TMP_FILE" -n kasten-io -o jsonpath='{.metadata.name}')
rm -f "$TMP_FILE"
log "→ ValidateAction created: $VALIDATE_NAME"

log "⏳ Monitoring progress..."
while true; do
  STATUS=$($KUBECTL get validateaction.actions.kio.kasten.io "$VALIDATE_NAME" -n kasten-io -o jsonpath='{.status.state}' 2>/dev/null || echo "Unknown")
  [[ "$STATUS" == "Complete" || "$STATUS" == "Failed" ]] && break
  sleep 2
done

END_TIME=$(date +%s)
DURATION=$((END_TIME - START_TIME))
log "✅ ValidateAction finished with status: $STATUS (Duration ${DURATION}s)"

# ==== PROMETHEUS METRICS OUTPUT ====
mkdir -p "$(dirname "$PROM_FILE")"
cat <<EOF >"$PROM_FILE"
# HELP kasten_validateaction_status Last validation status (1=success,0=failure)
# TYPE kasten_validateaction_status gauge
kasten_validateaction_status{namespace="$NS"} $( [[ "$STATUS" == "Complete" ]] && echo 1 || echo 0 )
# HELP kasten_validateaction_duration_seconds Duration of last validation run
# TYPE kasten_validateaction_duration_seconds gauge
kasten_validateaction_duration_seconds{namespace="$NS"} $DURATION
EOF

log "📊 Prometheus metrics written to $PROM_FILE"

# ==== DETAILS OUTPUT ====
log "===== Action Details ====="
DETAILS_JSON=$($KUBECTL get --raw "/apis/actions.kio.kasten.io/v1alpha1/namespaces/kasten-io/validateactions/$VALIDATE_NAME/details")
ERROR_COUNT=$(jq -r '.status.actionDetails.errorCount // 0' <<<"$DETAILS_JSON")

if (( ERROR_COUNT > 0 )); then
  log "❌ Errors detected: $ERROR_COUNT"
  jq -r '
    (.status.actionDetails.volumeDataCheckResult // [])[]
    | select((.errCount // 0) > 0)
    | . as $v
    | ($v.errors // [])[]
    | "\($v.appName // "-")/\($v.volumeName // "-"): " + .
  ' <<<"$DETAILS_JSON"
else
  log "✅ No errors reported (errorCount=0). Cleaning up ValidateAction."
  $KUBECTL delete validateaction.actions.kio.kasten.io "$VALIDATE_NAME" -n kasten-io
fi

log "🎯 Validation complete for namespace '$NS'."
