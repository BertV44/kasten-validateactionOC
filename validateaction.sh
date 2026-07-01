#!/usr/bin/env bash
# ------------------------------------------------------------
# Script: validateaction.sh
# Purpose: Automate validation of Kasten K10 RestorePoints at scale
# Compatible with OpenShift 4.x and Kubernetes (requires bash 4.3+)
# Version: 3.0.0
# ------------------------------------------------------------
#
# ValidateAction (actions.kio.kasten.io/v1alpha1) validates the backup data
# and metadata of a RestorePoint. Only RestorePoints exported in Filesystem
# mode can be validated; validating any other RestorePoint produces a
# "found 0 of the N requested snapshot IDs to verify" error. See --skip-non-validatable.
#
# Docs: https://docs.kasten.io/latest/api/actions/
# ------------------------------------------------------------

set -euo pipefail

# =============================================================================
# CONFIGURATION (can be overridden via environment variables)
# =============================================================================
readonly VERSION="3.0.0"
readonly SCRIPT_NAME="${0##*/}"

# Defaults
: "${KUBE_CLI:=}"                   # force a specific CLI (oc|kubectl); auto-detect if empty
: "${KASTEN_NAMESPACE:=kasten-io}"
: "${VERIFY_PERCENT:=100}"
: "${TIMEOUT_SECONDS:=3600}"        # 1 hour default timeout
: "${POLL_INTERVAL:=5}"             # seconds between status checks
: "${EXCLUDE_NS_PATTERN:=^(kube-|openshift-|default$|kasten-io$)}"
: "${RETRY_ATTEMPTS:=3}"
: "${RETRY_DELAY:=5}"
: "${MAX_CONCURRENCY:=4}"           # parallel validations in --all mode
: "${SKIP_NON_VALIDATABLE:=false}"  # reclassify "no snapshot IDs" failures as Skipped

# Runtime variables
VERBOSE=false
DRY_RUN=false
CLEANUP_ON_EXIT=true
SPECIFIED_RESTOREPOINT=""
CMD=""
OUTPUT_FORMAT="text"                # text | json
REPORT_FILE=""
WORK_DIR=""
readonly MAIN_PID=$$                 # guards cleanup against background workers

# =============================================================================
# LOGGING FUNCTIONS (all logs go to stderr; stdout is reserved for JSON output)
# =============================================================================
log() {
    echo "[$(date +'%Y-%m-%d %H:%M:%S')] $*" >&2
}

log_info()    { log "INFO: $*"; }
log_warn()    { log "WARN: $*"; }
log_error()   { log "ERROR: $*"; }
log_success() { log "✅ $*"; }
log_failure() { log "❌ $*"; }
log_debug()   { [[ "$VERBOSE" == "true" ]] && log "DEBUG: $*" || true; }

# =============================================================================
# UTILITY FUNCTIONS
# =============================================================================
usage() {
    cat <<EOF
Usage: $SCRIPT_NAME [OPTIONS] [NAMESPACE]

Automate validation of Kasten K10 RestorePoints in Kubernetes/OpenShift, at scale.

OPTIONS:
    -h, --help              Show this help message
    -v, --verbose           Enable verbose/debug output
    -V, --version           Show version information
    -n, --dry-run           Show what would be done without executing
    -r, --restorepoint RP   Validate a specific RestorePoint (by name)
    -p, --percent PCT       Percentage of files to verify (1-100, default: $VERIFY_PERCENT)
    -t, --timeout SECS      Timeout in seconds per validation (default: $TIMEOUT_SECONDS)
    -k, --kasten-ns NS      Kasten namespace (default: $KASTEN_NAMESPACE)
    -c, --concurrency N     Max parallel validations in --all mode (default: $MAX_CONCURRENCY)
    -o, --output FORMAT     Output format: text or json (default: $OUTPUT_FORMAT)
        --report FILE       Write aggregated JSON report to FILE
        --skip-non-validatable  Report non-Filesystem RestorePoints as Skipped, not Failed
        --no-cleanup        Don't delete ValidateAction on success
        --all               Validate the latest RestorePoint of every namespace

ENVIRONMENT VARIABLES:
    KASTEN_NAMESPACE        Kasten installation namespace (default: kasten-io)
    VERIFY_PERCENT          Percentage of files to verify (default: 100)
    TIMEOUT_SECONDS         Maximum time to wait per validation (default: 3600)
    POLL_INTERVAL           Seconds between status checks (default: 5)
    MAX_CONCURRENCY         Parallel validations in --all mode (default: 4)
    EXCLUDE_NS_PATTERN      Regex of namespaces to exclude from --all / random selection
    RETRY_ATTEMPTS          Number of API retry attempts (default: 3)
    RETRY_DELAY             Seconds between retries (default: 5)
    SKIP_NON_VALIDATABLE    true/false: treat non-Filesystem RPs as Skipped (default: false)

EXAMPLES:
    $SCRIPT_NAME                                  # Random namespace (smoke test)
    $SCRIPT_NAME wordpress                        # Specific namespace
    $SCRIPT_NAME -r rp-abc123 wordpress           # Specific RestorePoint
    $SCRIPT_NAME --all -c 8                        # All namespaces, 8 in parallel
    $SCRIPT_NAME --all -o json --report /tmp/r.json   # Machine-readable report
    VERIFY_PERCENT=50 $SCRIPT_NAME --all          # Verify 50% of files

EXIT CODES:
    0   Success (all validations passed)
    1   One or more validations failed
    2   Invalid arguments or missing dependencies
    3   Timeout exceeded
    4   No RestorePoints found

EOF
}

version() { echo "$SCRIPT_NAME version $VERSION"; }

# Retry wrapper for transient API failures. Does not retry on RBAC/NotFound.
retry() {
    local attempts=$RETRY_ATTEMPTS
    local delay=$RETRY_DELAY
    local count=0
    local exit_code=0

    until "$@"; do
        exit_code=$?
        count=$((count + 1))
        if [[ $count -lt $attempts ]]; then
            log_warn "Command failed (attempt $count/$attempts). Retrying in ${delay}s..."
            sleep "$delay"
        else
            log_error "Command failed after $attempts attempts"
            return "$exit_code"
        fi
    done
    return 0
}

# =============================================================================
# DEPENDENCY CHECKS
# =============================================================================
check_dependencies() {
    local missing=()

    # bash 4.3+ is required for `mapfile` and `wait -n`.
    if (( BASH_VERSINFO[0] < 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] < 3) )); then
        log_error "bash 4.3+ is required (found ${BASH_VERSION}). Use a newer shell/image."
        exit 2
    fi

    # CLI selection. On OpenShift, `kubectl` may be restricted by policy, so `oc`
    # is preferred. Set KUBE_CLI=oc (or kubectl) to force a specific client.
    if [[ -n "$KUBE_CLI" ]]; then
        if ! command -v "$KUBE_CLI" &>/dev/null; then
            log_error "KUBE_CLI='$KUBE_CLI' was requested but is not on PATH"
            exit 2
        fi
        CMD="$KUBE_CLI"
    elif command -v oc &>/dev/null; then
        CMD="oc"
    elif command -v kubectl &>/dev/null; then
        CMD="kubectl"
    else
        missing+=("oc or kubectl")
    fi

    command -v jq &>/dev/null || missing+=("jq")

    if ! command -v column &>/dev/null; then
        log_warn "'column' command not found. Text output formatting may be degraded."
    fi

    if [[ ${#missing[@]} -gt 0 ]]; then
        log_error "Missing required dependencies: ${missing[*]}"
        exit 2
    fi

    # Auto-selection already prefers oc, so CMD is only kubectl when oc is absent
    # or KUBE_CLI=kubectl was forced. On OpenShift, kubectl may be blocked by
    # policy, so warn if we detect an OpenShift cluster while using kubectl.
    if [[ "$CMD" == "kubectl" ]] && $CMD api-versions 2>/dev/null | grep -q '\.openshift\.io'; then
        log_warn "OpenShift detected while using 'kubectl'. kubectl may be unauthorized on this cluster; 'oc' is the supported client. Install oc or set KUBE_CLI=oc if commands fail with authorization errors."
    fi

    log_debug "Using CLI: $CMD | jq: $(jq --version 2>/dev/null || echo unknown)"
}

# =============================================================================
# INPUT VALIDATION
# =============================================================================
validate_inputs() {
    local n
    for n in VERIFY_PERCENT TIMEOUT_SECONDS POLL_INTERVAL MAX_CONCURRENCY RETRY_ATTEMPTS; do
        if ! [[ "${!n}" =~ ^[0-9]+$ ]]; then
            log_error "$n must be a non-negative integer (got: ${!n})"
            exit 2
        fi
    done

    if [[ "$VERIFY_PERCENT" -lt 1 || "$VERIFY_PERCENT" -gt 100 ]]; then
        log_error "VERIFY_PERCENT must be between 1 and 100 (got: $VERIFY_PERCENT)"
        exit 2
    fi
    if [[ "$TIMEOUT_SECONDS" -lt 1 || "$POLL_INTERVAL" -lt 1 || "$MAX_CONCURRENCY" -lt 1 ]]; then
        log_error "TIMEOUT_SECONDS, POLL_INTERVAL and MAX_CONCURRENCY must be >= 1"
        exit 2
    fi
    if [[ "$OUTPUT_FORMAT" != "text" && "$OUTPUT_FORMAT" != "json" ]]; then
        log_error "--output must be 'text' or 'json' (got: $OUTPUT_FORMAT)"
        exit 2
    fi

    log_debug "Inputs OK: pct=$VERIFY_PERCENT timeout=$TIMEOUT_SECONDS poll=$POLL_INTERVAL concurrency=$MAX_CONCURRENCY output=$OUTPUT_FORMAT"
}

# =============================================================================
# SIGNAL HANDLING & CLEANUP
# =============================================================================
cleanup() {
    local exit_code=$?
    # Only the main process removes the work dir; background workers must not
    # wipe it (and their results) if they ever inherit this trap.
    if [[ "${BASHPID:-$MAIN_PID}" != "$MAIN_PID" ]]; then
        return
    fi
    if [[ -n "$WORK_DIR" && -d "$WORK_DIR" ]]; then
        rm -rf "$WORK_DIR"
        log_debug "Cleaned up work dir: $WORK_DIR"
    fi
    exit "$exit_code"
}

trap cleanup EXIT
trap 'log_warn "Received SIGINT, cleaning up..."; exit 130' INT
trap 'log_warn "Received SIGTERM, cleaning up..."; exit 143' TERM

# =============================================================================
# NAMESPACE / RESTOREPOINT DISCOVERY
# =============================================================================
get_namespaces_with_restorepoints() {
    $CMD get restorepoints.apps.kio.kasten.io --all-namespaces \
        --no-headers -o custom-columns=":metadata.namespace" 2>/dev/null \
        | sort -u \
        | grep -vE "$EXCLUDE_NS_PATTERN" || true
}

select_random_namespace() {
    local namespaces
    namespaces=$(get_namespaces_with_restorepoints)

    if [[ -z "$namespaces" ]]; then
        log_error "No namespaces found with RestorePoints (excluding system namespaces)"
        exit 4
    fi

    local ns_array
    mapfile -t ns_array <<< "$namespaces"
    echo "${ns_array[$((RANDOM % ${#ns_array[@]}))]}"
}

get_latest_restorepoint() {
    local ns="$1"
    $CMD get restorepoints.apps.kio.kasten.io -n "$ns" \
        --sort-by=.metadata.creationTimestamp \
        -o jsonpath='{.items[-1:].metadata.name}' 2>/dev/null || true
}

# =============================================================================
# VALIDATEACTION LIFECYCLE
# =============================================================================
# Build the ValidateAction manifest. verifyFilesPercent is emitted as an
# integer (per the Kasten API schema), not a quoted string.
render_validate_action() {
    local ns="$1"
    local rp="$2"
    local safe_ns
    safe_ns=$(echo "$ns" | tr '[:upper:]' '[:lower:]' | tr -c 'a-z0-9-' '-' | head -c 20)

    cat <<EOF
apiVersion: actions.kio.kasten.io/v1alpha1
kind: ValidateAction
metadata:
  generateName: validate-${safe_ns}-
  namespace: ${KASTEN_NAMESPACE}
  labels:
    app.kubernetes.io/managed-by: validateaction-script
    validateaction.kasten.io/source-namespace: ${ns}
spec:
  volumeDataCheckOptions:
    verifyFilesPercent: ${VERIFY_PERCENT}
    failFast: false
  subject:
    kind: RestorePoint
    name: ${rp}
    namespace: ${ns}
EOF
}

create_validate_action() {
    local ns="$1"
    local rp="$2"
    local manifest_file
    manifest_file=$(mktemp "$WORK_DIR/va-XXXXXX.yaml")
    render_validate_action "$ns" "$rp" > "$manifest_file"

    local name
    name=$(retry $CMD create -f "$manifest_file" -n "$KASTEN_NAMESPACE" -o jsonpath='{.metadata.name}')
    rm -f "$manifest_file"
    echo "$name"
}

# Poll a ValidateAction. Echoes the final state on stdout; returns:
#   0 Complete | 1 Failed | 3 Timeout
wait_for_validation() {
    local name="$1"
    local start_time
    start_time=$(date +%s)

    while true; do
        local elapsed=$(( $(date +%s) - start_time ))
        if [[ $elapsed -ge $TIMEOUT_SECONDS ]]; then
            echo "Timeout"
            return 3
        fi

        local state
        state=$($CMD get validateaction.actions.kio.kasten.io "$name" -n "$KASTEN_NAMESPACE" \
            -o jsonpath='{.status.state}' 2>/dev/null || echo "")
        [[ -z "$state" ]] && state="Pending"

        log_debug "[$name] state=$state elapsed=${elapsed}s"

        case "$state" in
            Complete)
                echo "Complete"; return 0 ;;
            Failed|Cancelled)
                echo "$state"; return 1 ;;
            Pending|Running)
                : ;;  # keep polling
            *)
                log_debug "[$name] unexpected state '$state', continuing to poll" ;;
        esac

        sleep "$POLL_INTERVAL"
    done
}

get_validation_details() {
    local name="$1"
    retry $CMD get --raw \
        "/apis/actions.kio.kasten.io/v1alpha1/namespaces/$KASTEN_NAMESPACE/validateactions/$name/details" \
        2>/dev/null || echo '{}'
}

delete_validate_action() {
    local name="$1"
    log_info "Cleaning up ValidateAction: $name"
    retry $CMD delete validateaction.actions.kio.kasten.io "$name" \
        -n "$KASTEN_NAMESPACE" --ignore-not-found >/dev/null
}

# =============================================================================
# RESULT MODELLING (one JSON object per namespace, written to $WORK_DIR)
# =============================================================================
# Emit a normalized result JSON object and append it to the results dir.
emit_result() {
    local ns="$1" rp="$2" va="$3" state="$4" duration="$5" details_json="$6"
    local out
    out="$WORK_DIR/results/$(echo "$ns" | tr -c 'a-zA-Z0-9-' '_').json"

    jq -n \
        --arg ns "$ns" --arg rp "$rp" --arg va "$va" --arg state "$state" \
        --argjson dur "${duration:-0}" --argjson pct "$VERIFY_PERCENT" \
        --argjson details "${details_json:-null}" '
        ($details.status.actionDetails // {}) as $ad
        | {
            namespace: $ns,
            restorePoint: $rp,
            validateAction: $va,
            state: $state,
            verifyFilesPercent: $pct,
            durationSeconds: $dur,
            errorCount: ($ad.errorCount // 0),
            volumes: [ ($ad.volumeDataCheckResult // [])[] | {
                appName: (.appName // "-"),
                volumeName: (.volumeName // "-"),
                errCount: (.errCount // 0),
                readFileCount: (.stats.readFileCount // 0),
                readBytes: (.stats.readBytes // 0)
            } ],
            errors: [ ($ad.volumeDataCheckResult // [])[]
                      | select((.errCount // 0) > 0) as $v
                      | ($v.errors // [])[]
                      | "[\($v.appName // "-")/\($v.volumeName // "-")] \(.)" ]
        }' > "$out"
}

# Heuristic: a RestorePoint that was not exported in Filesystem mode fails with
# "found 0 of the N requested snapshot IDs to verify". Optionally reclassify.
is_non_validatable() {
    local result_file="$1"
    jq -e '
        (.errors | length) > 0 and
        (all(.errors[]; test("requested snapshot IDs to verify")))
    ' "$result_file" >/dev/null 2>&1
}

# =============================================================================
# CORE: validate a single namespace / restore point.
# Always writes a result JSON to $WORK_DIR/results and returns 0 so it is safe
# to run in a background worker pool.
# =============================================================================
process_one_ns() {
    local ns="$1"
    local rp="${2:-}"
    local va="" state="" duration=0
    local start_time; start_time=$(date +%s)

    log_info "[$ns] Processing namespace"

    # Resolve RestorePoint
    if [[ -n "$rp" ]]; then
        if ! $CMD get restorepoints.apps.kio.kasten.io "$rp" -n "$ns" &>/dev/null; then
            log_error "[$ns] RestorePoint '$rp' not found"
            emit_result "$ns" "$rp" "" "NotFound" 0 'null'
            return 0
        fi
    else
        rp=$(get_latest_restorepoint "$ns")
        if [[ -z "$rp" ]]; then
            log_warn "[$ns] No RestorePoint found"
            emit_result "$ns" "" "" "NoRestorePoint" 0 'null'
            return 0
        fi
    fi
    log_info "[$ns] RestorePoint: $rp | verifying ${VERIFY_PERCENT}% of files"

    if [[ "$DRY_RUN" == "true" ]]; then
        log_info "[$ns] [DRY-RUN] Would create ValidateAction:"
        render_validate_action "$ns" "$rp" >&2
        emit_result "$ns" "$rp" "" "DryRun" 0 'null'
        return 0
    fi

    # Create + wait
    if ! va=$(create_validate_action "$ns" "$rp"); then
        log_failure "[$ns] Failed to create ValidateAction"
        emit_result "$ns" "$rp" "" "Error" 0 'null'
        return 0
    fi
    log_success "[$ns] ValidateAction created: $va"

    local wait_state wait_rc=0
    wait_state=$(wait_for_validation "$va") || wait_rc=$?
    duration=$(( $(date +%s) - start_time ))

    local details_json
    details_json=$(get_validation_details "$va")
    if ! jq -e . >/dev/null 2>&1 <<< "$details_json"; then
        log_warn "[$ns] details endpoint returned a non-JSON body; treating as empty"
        details_json='{}'
    fi

    # Determine final state. A "Complete" verdict is only trusted when the
    # details payload actually contains status.actionDetails; otherwise the
    # result could not be confirmed (unreadable/empty body) and, since a false
    # "pass" is the worst outcome for a backup tool, we conservatively fail.
    local error_count details_confirmed
    error_count=$(jq -r '.status.actionDetails.errorCount // 0' <<< "$details_json" 2>/dev/null || echo 0)
    details_confirmed=$(jq -r 'if (.status.actionDetails) then "true" else "false" end' <<< "$details_json" 2>/dev/null || echo "false")

    local final_state
    if [[ $wait_rc -eq 3 ]]; then
        final_state="Timeout"
    elif [[ "$wait_state" == "Complete" && "$error_count" -eq 0 && "$details_confirmed" == "true" ]]; then
        final_state="Complete"
    else
        final_state="Failed"
        if [[ "$wait_state" == "Complete" && "$details_confirmed" != "true" ]]; then
            log_warn "[$ns] state=Complete but validation details were unreadable; verdict could not be confirmed -> Failed"
        fi
    fi

    emit_result "$ns" "$rp" "$va" "$final_state" "$duration" "$details_json"
    local result_file
    result_file="$WORK_DIR/results/$(echo "$ns" | tr -c 'a-zA-Z0-9-' '_').json"

    # Optional reclassification of non-Filesystem RestorePoints
    if [[ "$final_state" == "Failed" && "$SKIP_NON_VALIDATABLE" == "true" ]] \
       && is_non_validatable "$result_file"; then
        log_warn "[$ns] RestorePoint not validatable (not Filesystem-exported) -> Skipped"
        final_state="Skipped"
        jq '.state = "Skipped"' "$result_file" > "$result_file.tmp" && mv "$result_file.tmp" "$result_file"
    fi

    # Cleanup policy: keep the VA around on failure/timeout for investigation.
    case "$final_state" in
        Complete|Skipped)
            if [[ "$CLEANUP_ON_EXIT" == "true" ]]; then
                delete_validate_action "$va"
            else
                log_info "[$ns] Keeping ValidateAction $va (--no-cleanup)"
            fi
            log_success "[$ns] Validation $final_state ($va)" ;;
        Timeout)
            log_failure "[$ns] Validation timed out after ${duration}s (kept $va for review)" ;;
        *)
            log_failure "[$ns] Validation FAILED with ${error_count} error(s) (kept $va for review)" ;;
    esac
    return 0
}

# =============================================================================
# REPORTING
# =============================================================================
# Aggregate all per-namespace result files into a single JSON document.
build_report() {
    jq -s '
        {
            timestamp: (now | todate),
            summary: {
                total:   length,
                passed:  ([.[] | select(.state == "Complete")] | length),
                failed:  ([.[] | select(.state == "Failed" or .state == "Timeout" or .state == "Error" or .state == "NotFound")] | length),
                skipped: ([.[] | select(.state == "Skipped" or .state == "NoRestorePoint" or .state == "DryRun")] | length)
            },
            results: .
        }' "$WORK_DIR"/results/*.json 2>/dev/null || echo '{"summary":{"total":0,"passed":0,"failed":0,"skipped":0},"results":[]}'
}

render_text_report() {
    local report="$1"

    log_info "===== Validation Results ====="
    local table
    table=$(jq -r '
        (["NAMESPACE","RESTOREPOINT","STATE","ERRORS","DURATION(s)"]),
        (.results[] | [
            .namespace,
            (.restorePoint // "-"),
            .state,
            (.errorCount | tostring),
            (.durationSeconds | tostring)
        ]) | @tsv' <<< "$report")

    if command -v column &>/dev/null; then
        echo "$table" | column -t -s $'\t' >&2
    else
        echo "$table" >&2
    fi

    # Per-volume error detail for failures
    jq -r '.results[] | select((.errors | length) > 0)
           | .errors[] | "  " + .' <<< "$report" >&2 || true

    local total passed failed skipped
    total=$(jq -r '.summary.total'   <<< "$report")
    passed=$(jq -r '.summary.passed'  <<< "$report")
    failed=$(jq -r '.summary.failed'  <<< "$report")
    skipped=$(jq -r '.summary.skipped' <<< "$report")
    log_info "===== Summary: total=$total passed=$passed failed=$failed skipped=$skipped ====="
}

# =============================================================================
# WORKER POOL (parallel --all)
# =============================================================================
run_all() {
    local namespaces
    mapfile -t namespaces < <(get_namespaces_with_restorepoints)

    if [[ ${#namespaces[@]} -eq 0 ]]; then
        log_warn "No namespaces found with RestorePoints"
        exit 4
    fi

    log_info "Validating ${#namespaces[@]} namespace(s), up to $MAX_CONCURRENCY in parallel"

    local ns
    for ns in "${namespaces[@]}"; do
        # Throttle: wait for a free slot before launching the next worker.
        while (( $(jobs -rp | wc -l) >= MAX_CONCURRENCY )); do
            wait -n 2>/dev/null || true
        done
        process_one_ns "$ns" "" &
    done
    wait  # drain remaining workers

    log_debug "All workers finished"
}

# =============================================================================
# ARGUMENT PARSING
# =============================================================================
NAMESPACE=""
parse_args() {
    local positional=()
    local validate_all=false

    while [[ $# -gt 0 ]]; do
        case "$1" in
            -h|--help)            usage; exit 0 ;;
            -V|--version)         version; exit 0 ;;
            -v|--verbose)         VERBOSE=true; shift ;;
            -n|--dry-run)         DRY_RUN=true; shift ;;
            -r|--restorepoint)    SPECIFIED_RESTOREPOINT="$2"; shift 2 ;;
            -p|--percent)         VERIFY_PERCENT="$2"; shift 2 ;;
            -t|--timeout)         TIMEOUT_SECONDS="$2"; shift 2 ;;
            -k|--kasten-ns)       KASTEN_NAMESPACE="$2"; shift 2 ;;
            -c|--concurrency)     MAX_CONCURRENCY="$2"; shift 2 ;;
            -o|--output)          OUTPUT_FORMAT="$2"; shift 2 ;;
            --report)             REPORT_FILE="$2"; shift 2 ;;
            --skip-non-validatable) SKIP_NON_VALIDATABLE=true; shift ;;
            --no-cleanup)         CLEANUP_ON_EXIT=false; shift ;;
            --all)                validate_all=true; shift ;;
            --)                   shift; positional+=("$@"); break ;;
            -*)                   log_error "Unknown option: $1"; usage; exit 2 ;;
            *)                    positional+=("$1"); shift ;;
        esac
    done

    if [[ "$validate_all" == "true" ]]; then
        NAMESPACE="__ALL__"
    elif [[ ${#positional[@]} -gt 0 ]]; then
        NAMESPACE="${positional[0]}"
    else
        NAMESPACE=""
    fi
}

# =============================================================================
# MAIN
# =============================================================================
main() {
    parse_args "$@"

    log_info "Kasten ValidateAction Script v$VERSION"
    [[ "$DRY_RUN" == "true" ]] && log_warn "DRY-RUN MODE - No changes will be made"

    check_dependencies
    validate_inputs

    WORK_DIR=$(mktemp -d)
    mkdir -p "$WORK_DIR/results"

    if ! $CMD get ns "$KASTEN_NAMESPACE" &>/dev/null; then
        log_error "Kasten namespace '$KASTEN_NAMESPACE' not found. Is Kasten K10 installed?"
        exit 1
    fi

    # Dispatch
    if [[ "$NAMESPACE" == "__ALL__" ]]; then
        run_all
    elif [[ -n "$NAMESPACE" ]]; then
        if ! retry $CMD get ns "$NAMESPACE" &>/dev/null; then
            log_error "Namespace '$NAMESPACE' does not exist or is not accessible"
            exit 1
        fi
        process_one_ns "$NAMESPACE" "$SPECIFIED_RESTOREPOINT"
    else
        log_info "Selecting a random namespace with RestorePoints..."
        NAMESPACE=$(select_random_namespace)
        log_info "Selected namespace: $NAMESPACE"
        process_one_ns "$NAMESPACE" "$SPECIFIED_RESTOREPOINT"
    fi

    # Build + emit report
    local report
    report=$(build_report)

    if [[ "$OUTPUT_FORMAT" == "json" ]]; then
        echo "$report"                       # machine-readable, on stdout
    else
        render_text_report "$report"
    fi

    if [[ -n "$REPORT_FILE" ]]; then
        echo "$report" > "$REPORT_FILE"
        log_info "Report written to $REPORT_FILE"
    fi

    # Exit code from the aggregated summary
    local total passed failed no_rp had_timeout
    total=$(jq  -r '.summary.total'  <<< "$report")
    passed=$(jq -r '.summary.passed' <<< "$report")
    failed=$(jq -r '.summary.failed' <<< "$report")
    no_rp=$(jq  -r '[.results[] | select(.state == "NoRestorePoint")] | length' <<< "$report")
    had_timeout=$(jq -r '[.results[] | select(.state == "Timeout")] | length' <<< "$report")

    # Nothing could be validated because no RestorePoints exist -> exit 4
    if [[ "$passed" -eq 0 && "$failed" -eq 0 && "$no_rp" -gt 0 && "$no_rp" -eq "$total" ]]; then
        exit 4
    fi
    if [[ "$failed" -gt 0 ]]; then
        [[ "$passed" -eq 0 && "$had_timeout" -gt 0 && "$failed" -eq "$had_timeout" ]] && exit 3
        exit 1
    fi
    exit 0
}

main "$@"
