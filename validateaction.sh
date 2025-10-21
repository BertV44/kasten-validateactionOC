#!/bin/bash
# ------------------------------------------------------------
# Script: validateaction-ocp.sh
# Purpose: Automate validation of latest Kasten RestorePoint
# Compatible with OpenShift 4.x
# ------------------------------------------------------------

set -euo pipefail

log() { echo "[$(date +'%Y-%m-%d %H:%M:%S')] $*" >&2; }

CMD=$(command -v oc || command -v kubectl)

# Randomly pick a namespace if none is given
if [[ $# -eq 0 ]]; then
  NS_LIST=($($CMD get ns --no-headers -o custom-columns=":metadata.name"))
  COUNT=${#NS_LIST[@]}
  RAND=$((RANDOM % COUNT))
  NS="${NS_LIST[$RAND]}"
  log "🎲 Randomly selected namespace: $NS"
else
  NS=$1
  log "📦 Using namespace: $NS"
fi

if ! $CMD get ns "$NS" &>/dev/null; then
  log "❌ Namespace '$NS' does not exist."
  exit 1
fi

LATEST_RP=$(
  $CMD get restorepoints.apps.kio.kasten.io -n "$NS" \
    --sort-by=.metadata.creationTimestamp \
    -o jsonpath='{.items[-1:].metadata.name}'
)

if [[ -z "${LATEST_RP:-}" ]]; then
  log "⚠️  No RestorePoint found in namespace '$NS'."
  exit 0
fi

log "✅ Latest RestorePoint: $LATEST_RP"

PCT="${VERIFY_PERCENT:-100}"
log "🔍 Verifying $PCT% of files."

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

VALIDATE_NAME=$($CMD create -f "$TMP_FILE" -n kasten-io -o jsonpath='{.metadata.name}')
rm -f "$TMP_FILE"

log "🚀 ValidateAction created: $VALIDATE_NAME"

while true; do
  STATUS=$($CMD get validateaction.actions.kio.kasten.io "$VALIDATE_NAME" -n kasten-io \
    -o jsonpath='{.status.state}' 2>/dev/null || echo "Unknown")
  [[ -z "$STATUS" ]] && STATUS="Pending"
  printf "\r%-40s %-12s" "$VALIDATE_NAME" "$STATUS"
  if [[ "$STATUS" == "Complete" || "$STATUS" == "Failed" ]]; then
    echo
    break
  fi
  sleep 2
done

log "📊 Validation completed with status: $STATUS"

DETAILS_JSON=$($CMD get --raw "/apis/actions.kio.kasten.io/v1alpha1/namespaces/kasten-io/validateactions/$VALIDATE_NAME/details")
ERROR_COUNT=$(jq -r '.status.actionDetails.errorCount // 0' <<<"$DETAILS_JSON")

log "===== Validation Results ====="
jq -r '
  (.status.actionDetails.volumeDataCheckResult // [])
  | map([.appName, .volumeName, .errCount, .stats.readFileCount, .stats.readBytes])
  | (["APP","VOLUME","ERRCOUNT","READ_FILES","READ_BYTES"], (.[] | @tsv))
  | @tsv
' <<<"$DETAILS_JSON" | column -t -s $'\t'

if (( ERROR_COUNT > 0 )); then
  log "❌ Validation FAILED with $ERROR_COUNT errors."
  jq -r '
    (.status.actionDetails.volumeDataCheckResult // [])[]
    | select((.errCount // 0) > 0)
    | . as $v
    | ($v.errors // [])[]
    | "\($v.appName // "-")/\($v.volumeName // "-"): " + .
  ' <<<"$DETAILS_JSON"
  # keep pod logs and fail the job
  exit 1
else
  log "✅ Validation succeeded (no errors). Cleaning up..."
  $CMD delete validateaction.actions.kio.kasten.io "$VALIDATE_NAME" -n kasten-io --ignore-not-found
fi
