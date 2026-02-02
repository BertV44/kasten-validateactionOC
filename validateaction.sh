#!/bin/bash
# ------------------------------------------------------------
# Script: validateaction.sh
# Purpose: Automate validation of Kasten RestorePoints
# Compatible with OpenShift 4.x and Kubernetes
# Version: 2.0.0
# ------------------------------------------------------------

set -euo pipefail

# =============================================================================
# CONFIGURATION (can be overridden via environment variables)
# =============================================================================
readonly VERSION="2.0.0"
readonly SCRIPT_NAME="${0##*/}"

# Defaults
: "${KASTEN_NAMESPACE:=kasten-io}"
: "${VERIFY_PERCENT:=100}"
: "${TIMEOUT_SECONDS:=3600}"        # 1 hour default timeout
: "${POLL_INTERVAL:=5}"             # seconds between status checks
: "${EXCLUDE_NS_PATTERN:=^(kube-|openshift-|default$|kasten-io$)}"
: "${RETRY_ATTEMPTS:=3}"
: "${RETRY_DELAY:=5}"

# Runtime variables
VERBOSE=false
DRY_RUN=false
CLEANUP_ON_EXIT=true
VALIDATE_NAME=""
SPECIFIED_RESTOREPOINT=""
CMD=""

# =============================================================================
# LOGGING FUNCTIONS
# =============================================================================
log() {
    echo "[$(date +'%Y-%m-%d %H:%M:%S')] $*" >&2
}

log_info() {
    log "INFO: $*"
}

log_warn() {
    log "WARN: $*"
}

log_error() {
    log "ERROR: $*"
}

log_debug() {
    if [[ "$VERBOSE" == "true" ]]; then
        log "DEBUG: $*"
    fi
}

log_success() {
    log "✅ $*"
}

log_failure() {
    log "❌ $*"
}

# =============================================================================
# UTILITY FUNCTIONS
# =============================================================================
usage() {
    cat <<EOF
Usage: $SCRIPT_NAME [OPTIONS] [NAMESPACE]

Automate validation of Kasten K10 RestorePoints in Kubernetes/OpenShift.

OPTIONS:
    -h, --help              Show this help message
    -v, --verbose           Enable verbose/debug output
    -V, --version           Show version information
    -n, --dry-run           Show what would be done without executing
    -r, --restorepoint RP   Validate a specific RestorePoint (by name)
    -p, --percent PCT       Percentage of files to verify (1-100, default: $VERIFY_PERCENT)
    -t, --timeout SECS      Timeout in seconds (default: $TIMEOUT_SECONDS)
    -k, --kasten-ns NS      Kasten namespace (default: $KASTEN_NAMESPACE)
    --no-cleanup            Don't delete ValidateAction on success
    --all                   Validate all namespaces with RestorePoints

ENVIRONMENT VARIABLES:
    KASTEN_NAMESPACE        Kasten installation namespace (default: kasten-io)
    VERIFY_PERCENT          Percentage of files to verify (default: 100)
    TIMEOUT_SECONDS         Maximum time to wait for validation (default: 3600)
    POLL_INTERVAL           Seconds between status checks (default: 5)
    EXCLUDE_NS_PATTERN      Regex pattern for namespaces to exclude from random selection
    RETRY_ATTEMPTS          Number of API retry attempts (default: 3)
    RETRY_DELAY             Seconds between retries (default: 5)

EXAMPLES:
    $SCRIPT_NAME                           # Random namespace selection
    $SCRIPT_NAME wordpress                 # Specific namespace
    $SCRIPT_NAME -r rp-abc123 wordpress    # Specific RestorePoint
    $SCRIPT_NAME --all                     # Validate all namespaces
    $SCRIPT_NAME -n -v wordpress           # Dry-run with verbose output
    VERIFY_PERCENT=50 $SCRIPT_NAME         # Verify 50% of files

EXIT CODES:
    0   Success
    1   Validation failed or errors occurred
    2   Invalid arguments or missing dependencies
    3   Timeout exceeded
    4   No RestorePoints found

EOF
}

version() {
    echo "$SCRIPT_NAME version $VERSION"
}

# Retry wrapper for API calls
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
            return $exit_code
        fi
    done
    return 0
}

# =============================================================================
# DEPENDENCY CHECKS
# =============================================================================
check_dependencies() {
    local missing=()

    # Check for kubectl or oc
    if command -v oc &>/dev/null; then
        CMD="oc"
    elif command -v kubectl &>/dev/null; then
        CMD="kubectl"
    else
        missing+=("oc or kubectl")
    fi

    # Check for jq
    if ! command -v jq &>/dev/null; then
        missing+=("jq")
    fi

    # Check for column (optional but recommended)
    if ! command -v column &>/dev/null; then
        log_warn "'column' command not found. Output formatting may be degraded."
    fi

    if [[ ${#missing[@]} -gt 0 ]]; then
        log_error "Missing required dependencies: ${missing[*]}"
        log_error "Please install them and try again."
        exit 2
    fi

    log_debug "Using CLI: $CMD"
    log_debug "jq version: $(jq --version 2>/dev/null || echo 'unknown')"
}

# =============================================================================
# INPUT VALIDATION
# =============================================================================
validate_inputs() {
    # Validate VERIFY_PERCENT
    if ! [[ "$VERIFY_PERCENT" =~ ^[0-9]+$ ]] || [[ "$VERIFY_PERCENT" -lt 1 ]] || [[ "$VERIFY_PERCENT" -gt 100 ]]; then
        log_error "VERIFY_PERCENT must be an integer between 1 and 100 (got: $VERIFY_PERCENT)"
        exit 2
    fi

    # Validate TIMEOUT_SECONDS
    if ! [[ "$TIMEOUT_SECONDS" =~ ^[0-9]+$ ]] || [[ "$TIMEOUT_SECONDS" -lt 1 ]]; then
        log_error "TIMEOUT_SECONDS must be a positive integer (got: $TIMEOUT_SECONDS)"
        exit 2
    fi

    # Validate POLL_INTERVAL
    if ! [[ "$POLL_INTERVAL" =~ ^[0-9]+$ ]] || [[ "$POLL_INTERVAL" -lt 1 ]]; then
        log_error "POLL_INTERVAL must be a positive integer (got: $POLL_INTERVAL)"
        exit 2
    fi

    log_debug "Inputs validated: VERIFY_PERCENT=$VERIFY_PERCENT, TIMEOUT=$TIMEOUT_SECONDS, POLL=$POLL_INTERVAL"
}

# =============================================================================
# SIGNAL HANDLING & CLEANUP
# =============================================================================
cleanup() {
    local exit_code=$?
    
    if [[ -n "${TMP_FILE:-}" ]] && [[ -f "$TMP_FILE" ]]; then
        rm -f "$TMP_FILE"
        log_debug "Cleaned up temp file: $TMP_FILE"
    fi

    # If we have a ValidateAction and it's still running, warn about orphan
    if [[ -n "$VALIDATE_NAME" ]] && [[ "$exit_code" -ne 0 ]]; then
        log_warn "ValidateAction '$VALIDATE_NAME' may still exist in namespace '$KASTEN_NAMESPACE'"
        log_warn "To clean up manually: $CMD delete validateaction.actions.kio.kasten.io $VALIDATE_NAME -n $KASTEN_NAMESPACE"
    fi

    exit "$exit_code"
}

trap cleanup EXIT
trap 'log_warn "Received SIGINT, cleaning up..."; exit 130' INT
trap 'log_warn "Received SIGTERM, cleaning up..."; exit 143' TERM

# =============================================================================
# NAMESPACE FUNCTIONS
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
    local count=${#ns_array[@]}
    local rand=$((RANDOM % count))

    echo "${ns_array[$rand]}"
}

validate_namespace() {
    local ns="$1"

    if ! retry $CMD get ns "$ns" &>/dev/null; then
        log_error "Namespace '$ns' does not exist or is not accessible"
        exit 1
    fi

    log_debug "Namespace '$ns' exists and is accessible"
}

# =============================================================================
# RESTOREPOINT FUNCTIONS
# =============================================================================
get_latest_restorepoint() {
    local ns="$1"
    
    local rp
    rp=$($CMD get restorepoints.apps.kio.kasten.io -n "$ns" \
        --sort-by=.metadata.creationTimestamp \
        -o jsonpath='{.items[-1:].metadata.name}' 2>/dev/null || true)

    echo "$rp"
}

get_restorepoint_details() {
    local ns="$1"
    local rp="$2"

    $CMD get restorepoints.apps.kio.kasten.io "$rp" -n "$ns" \
        -o json 2>/dev/null || true
}

# =============================================================================
# VALIDATEACTION FUNCTIONS
# =============================================================================
create_validate_action() {
    local ns="$1"
    local rp="$2"

    # Generate a more descriptive name based on namespace
    local safe_ns
    safe_ns=$(echo "$ns" | tr '[:upper:]' '[:lower:]' | tr -c 'a-z0-9-' '-' | head -c 20)

    TMP_FILE=$(mktemp)
    cat > "$TMP_FILE" <<EOF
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
    verifyFilesPercent: "${VERIFY_PERCENT}"
    failFast: false
  subject:
    kind: RestorePoint
    name: ${rp}
    namespace: ${ns}
EOF

    if [[ "$DRY_RUN" == "true" ]]; then
        log_info "[DRY-RUN] Would create ValidateAction:"
        cat "$TMP_FILE" >&2
        rm -f "$TMP_FILE"
        return 0
    fi

    local name
    name=$(retry $CMD create -f "$TMP_FILE" -n "$KASTEN_NAMESPACE" -o jsonpath='{.metadata.name}')
    rm -f "$TMP_FILE"
    TMP_FILE=""

    echo "$name"
}

wait_for_validation() {
    local name="$1"
    local start_time
    start_time=$(date +%s)

    log_info "Monitoring ValidateAction: $name (timeout: ${TIMEOUT_SECONDS}s)"

    while true; do
        local current_time
        current_time=$(date +%s)
        local elapsed=$((current_time - start_time))

        if [[ $elapsed -ge $TIMEOUT_SECONDS ]]; then
            log_error "Timeout exceeded after ${elapsed}s"
            return 3
        fi

        local status
        status=$($CMD get validateaction.actions.kio.kasten.io "$name" -n "$KASTEN_NAMESPACE" \
            -o jsonpath='{.status.state}' 2>/dev/null || echo "Unknown")

        [[ -z "$status" ]] && status="Pending"

        local remaining=$((TIMEOUT_SECONDS - elapsed))
        # Container-friendly logging (no carriage return)
        log_debug "Status: $status | Elapsed: ${elapsed}s | Remaining: ${remaining}s"

        if [[ "$status" == "Complete" ]]; then
            log_info "Validation completed successfully"
            return 0
        elif [[ "$status" == "Failed" ]]; then
            log_error "Validation failed"
            return 1
        fi

        sleep "$POLL_INTERVAL"
    done
}

get_validation_details() {
    local name="$1"

    retry $CMD get --raw "/apis/actions.kio.kasten.io/v1alpha1/namespaces/$KASTEN_NAMESPACE/validateactions/$name/details" 2>/dev/null || echo '{}'
}

display_results() {
    local details_json="$1"
    
    local error_count
    error_count=$(jq -r '.status.actionDetails.errorCount // 0' <<< "$details_json")

    log_info "===== Validation Results ====="
    
    # Check if we have volume data check results
    local has_results
    has_results=$(jq -r '.status.actionDetails.volumeDataCheckResult | length // 0' <<< "$details_json")

    if [[ "$has_results" -gt 0 ]]; then
        local table_output
        table_output=$(jq -r '
            (.status.actionDetails.volumeDataCheckResult // [])
            | map([
                (.appName // "-"),
                (.volumeName // "-"),
                (.errCount // 0 | tostring),
                (.stats.readFileCount // 0 | tostring),
                (.stats.readBytes // 0 | tostring)
            ])
            | (["APP","VOLUME","ERRORS","FILES_READ","BYTES_READ"], (.[] | @tsv))
            | @tsv
        ' <<< "$details_json")

        if command -v column &>/dev/null; then
            echo "$table_output" | column -t -s $'\t'
        else
            echo "$table_output"
        fi
    else
        log_warn "No volume data check results available"
    fi

    echo "$error_count"
}

display_errors() {
    local details_json="$1"

    log_error "===== Error Details ====="
    
    jq -r '
        (.status.actionDetails.volumeDataCheckResult // [])[]
        | select((.errCount // 0) > 0)
        | . as $v
        | ($v.errors // [])[]
        | "  [\($v.appName // "-")/\($v.volumeName // "-")]: \(.)"
    ' <<< "$details_json"
}

delete_validate_action() {
    local name="$1"

    if [[ "$CLEANUP_ON_EXIT" == "true" ]]; then
        log_info "Cleaning up ValidateAction: $name"
        retry $CMD delete validateaction.actions.kio.kasten.io "$name" -n "$KASTEN_NAMESPACE" --ignore-not-found
    else
        log_info "Keeping ValidateAction: $name (--no-cleanup specified)"
    fi
}

# =============================================================================
# MAIN VALIDATION LOGIC
# =============================================================================
validate_namespace_restorepoint() {
    local ns="$1"
    local rp="${2:-}"

    log_info "Processing namespace: $ns"

    # Get RestorePoint
    if [[ -n "$rp" ]]; then
        log_info "Using specified RestorePoint: $rp"
        # Verify it exists
        if ! $CMD get restorepoints.apps.kio.kasten.io "$rp" -n "$ns" &>/dev/null; then
            log_error "RestorePoint '$rp' not found in namespace '$ns'"
            return 1
        fi
    else
        rp=$(get_latest_restorepoint "$ns")
        if [[ -z "$rp" ]]; then
            log_warn "No RestorePoint found in namespace '$ns'"
            return 4
        fi
        log_info "Latest RestorePoint: $rp"
    fi

    # Show RestorePoint details in verbose mode
    if [[ "$VERBOSE" == "true" ]]; then
        local rp_details
        rp_details=$(get_restorepoint_details "$ns" "$rp")
        local rp_time
        rp_time=$(jq -r '.metadata.creationTimestamp // "unknown"' <<< "$rp_details")
        log_debug "RestorePoint created: $rp_time"
    fi

    log_info "Verifying $VERIFY_PERCENT% of files"

    # Create ValidateAction
    VALIDATE_NAME=$(create_validate_action "$ns" "$rp")

    if [[ "$DRY_RUN" == "true" ]]; then
        log_info "[DRY-RUN] Would monitor and wait for validation"
        return 0
    fi

    log_success "ValidateAction created: $VALIDATE_NAME"

    # Wait for completion
    local wait_result=0
    wait_for_validation "$VALIDATE_NAME" || wait_result=$?

    # Get and display results
    local details_json
    details_json=$(get_validation_details "$VALIDATE_NAME")
    local error_count
    error_count=$(display_results "$details_json")

    # Handle results
    if [[ $wait_result -eq 3 ]]; then
        log_failure "Validation timed out after ${TIMEOUT_SECONDS}s"
        return 3
    elif [[ $wait_result -ne 0 ]] || [[ "$error_count" -gt 0 ]]; then
        log_failure "Validation FAILED with $error_count error(s)"
        display_errors "$details_json"
        return 1
    else
        log_success "Validation succeeded (no errors)"
        delete_validate_action "$VALIDATE_NAME"
        VALIDATE_NAME=""  # Clear so cleanup doesn't warn about it
        return 0
    fi
}

# =============================================================================
# ARGUMENT PARSING
# =============================================================================
parse_args() {
    local positional=()
    local validate_all=false

    while [[ $# -gt 0 ]]; do
        case "$1" in
            -h|--help)
                usage
                exit 0
                ;;
            -V|--version)
                version
                exit 0
                ;;
            -v|--verbose)
                VERBOSE=true
                shift
                ;;
            -n|--dry-run)
                DRY_RUN=true
                shift
                ;;
            -r|--restorepoint)
                SPECIFIED_RESTOREPOINT="$2"
                shift 2
                ;;
            -p|--percent)
                VERIFY_PERCENT="$2"
                shift 2
                ;;
            -t|--timeout)
                TIMEOUT_SECONDS="$2"
                shift 2
                ;;
            -k|--kasten-ns)
                KASTEN_NAMESPACE="$2"
                shift 2
                ;;
            --no-cleanup)
                CLEANUP_ON_EXIT=false
                shift
                ;;
            --all)
                validate_all=true
                shift
                ;;
            --)
                shift
                positional+=("$@")
                break
                ;;
            -*)
                log_error "Unknown option: $1"
                usage
                exit 2
                ;;
            *)
                positional+=("$1")
                shift
                ;;
        esac
    done

    # Handle positional arguments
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
    [[ "$VERBOSE" == "true" ]] && log_debug "Verbose mode enabled"

    # Check dependencies
    check_dependencies

    # Validate inputs
    validate_inputs

    # Verify Kasten namespace exists
    if ! $CMD get ns "$KASTEN_NAMESPACE" &>/dev/null; then
        log_error "Kasten namespace '$KASTEN_NAMESPACE' not found. Is Kasten K10 installed?"
        exit 1
    fi

    # Handle different modes
    local overall_result=0

    if [[ "$NAMESPACE" == "__ALL__" ]]; then
        # Validate all namespaces
        log_info "Validating all namespaces with RestorePoints"
        local namespaces
        namespaces=$(get_namespaces_with_restorepoints)

        if [[ -z "$namespaces" ]]; then
            log_warn "No namespaces found with RestorePoints"
            exit 4
        fi

        local success_count=0
        local fail_count=0
        local skip_count=0

        while IFS= read -r ns; do
            local result=0
            validate_namespace_restorepoint "$ns" "" || result=$?
            
            case $result in
                0) ((success_count++)) ;;
                4) ((skip_count++)) ;;
                *) ((fail_count++)); overall_result=1 ;;
            esac
            echo "---"
        done <<< "$namespaces"

        log_info "===== Summary ====="
        log_info "Successful: $success_count | Failed: $fail_count | Skipped: $skip_count"

    elif [[ -n "$NAMESPACE" ]]; then
        # Validate specific namespace
        validate_namespace "$NAMESPACE"
        validate_namespace_restorepoint "$NAMESPACE" "$SPECIFIED_RESTOREPOINT" || overall_result=$?

    else
        # Random namespace selection
        log_info "🎲 Selecting random namespace with RestorePoints..."
        NAMESPACE=$(select_random_namespace)
        log_info "Selected namespace: $NAMESPACE"
        validate_namespace_restorepoint "$NAMESPACE" "$SPECIFIED_RESTOREPOINT" || overall_result=$?
    fi

    exit $overall_result
}

# Run main
main "$@"
