# Kasten ValidateAction Script

## Overview

A production-ready Bash script to automate validation of **Kasten K10 RestorePoints** in Kubernetes and OpenShift clusters.

The `ValidateAction` resource (introduced in Kasten 8.0.5 – see [Kasten Docs](https://docs.kasten.io/latest/api/actions#api-validate-action)) validates backup data and metadata associated with a given Restore Point. Restore points exported using Filesystem mode can use the validate action to check the volume data exported for that restore point.

This script creates a `ValidateAction` CR, monitors it to completion, and reports detailed results.

---

## Features

| Feature | Description |
|---------|-------------|
| **Namespace Selection** | Specific, random (with smart filtering), or all namespaces |
| **RestorePoint Selection** | Latest automatic or specific by name |
| **Timeout Handling** | Configurable timeout prevents infinite hangs |
| **Signal Handling** | Graceful cleanup on SIGINT/SIGTERM |
| **Retry Logic** | Automatic retries for transient API failures |
| **Dry-Run Mode** | Preview actions without executing |
| **Verbose Mode** | Detailed debug output |
| **Container-Friendly** | Logging works properly in container environments |
| **Input Validation** | All parameters validated before execution |
| **Dependency Checks** | Verifies required tools are installed |
| **Smart Namespace Filtering** | Excludes system namespaces from random selection |
| **Exit Codes** | Meaningful exit codes for automation |

---

## Requirements

| Component | Description |
|-----------|-------------|
| **oc** or **kubectl** | CLI tool authenticated with the cluster |
| **jq** | JSON parsing utility |
| **column** | For clean tabular output (optional) |
| **Kasten K10** | Installed in the cluster (RestorePoint & ValidateAction CRDs) |

### Required Permissions

Your user or service account must have permissions to:
- List and get `restorepoints.apps.kio.kasten.io`
- Create, get, and delete `validateaction.actions.kio.kasten.io`
- List namespaces
- Access the Kasten namespace (default: `kasten-io`)

---

## Installation

```bash
curl -sLO https://raw.githubusercontent.com/YOUR_REPO/kasten-validateaction/main/validateaction.sh
chmod +x validateaction.sh
```

---

## Usage

```
Usage: validateaction.sh [OPTIONS] [NAMESPACE]

OPTIONS:
    -h, --help              Show help message
    -v, --verbose           Enable verbose/debug output
    -V, --version           Show version information
    -n, --dry-run           Show what would be done without executing
    -r, --restorepoint RP   Validate a specific RestorePoint (by name)
    -p, --percent PCT       Percentage of files to verify (1-100, default: 100)
    -t, --timeout SECS      Timeout in seconds (default: 3600)
    -k, --kasten-ns NS      Kasten namespace (default: kasten-io)
    --no-cleanup            Don't delete ValidateAction on success
    --all                   Validate all namespaces with RestorePoints
```

### Examples

```bash
# Random namespace selection (excludes system namespaces)
./validateaction.sh

# Specific namespace
./validateaction.sh wordpress

# Specific RestorePoint
./validateaction.sh -r rp-abc123 wordpress

# Validate all namespaces
./validateaction.sh --all

# Dry-run with verbose output
./validateaction.sh -n -v wordpress

# Custom verification percentage and timeout
./validateaction.sh -p 50 -t 7200 wordpress

# Using environment variables
VERIFY_PERCENT=50 TIMEOUT_SECONDS=1800 ./validateaction.sh
```

---

## Environment Variables

| Variable | Default | Description |
|----------|---------|-------------|
| `KASTEN_NAMESPACE` | `kasten-io` | Namespace where Kasten K10 is installed |
| `VERIFY_PERCENT` | `100` | Percentage of files to verify (1-100) |
| `TIMEOUT_SECONDS` | `3600` | Maximum time to wait for validation |
| `POLL_INTERVAL` | `5` | Seconds between status checks |
| `EXCLUDE_NS_PATTERN` | `^(kube-\|openshift-\|default$\|kasten-io$)` | Regex for namespaces to exclude from random selection |
| `RETRY_ATTEMPTS` | `3` | Number of API retry attempts |
| `RETRY_DELAY` | `5` | Seconds between retries |

---

## Exit Codes

| Code | Meaning |
|------|---------|
| `0` | Success |
| `1` | Validation failed or errors occurred |
| `2` | Invalid arguments or missing dependencies |
| `3` | Timeout exceeded |
| `4` | No RestorePoints found |

---

## Kubernetes CronJob Example

Run validation nightly at 2 AM:

```yaml
apiVersion: batch/v1
kind: CronJob
metadata:
  name: kasten-validateaction
  namespace: kasten-io
spec:
  schedule: "0 2 * * *"
  successfulJobsHistoryLimit: 2
  failedJobsHistoryLimit: 3
  concurrencyPolicy: Forbid
  jobTemplate:
    spec:
      backoffLimit: 0
      activeDeadlineSeconds: 7200
      template:
        spec:
          serviceAccountName: k10-k10
          restartPolicy: Never
          containers:
            - name: kasten-validate
              image: quay.io/openshift/origin-cli:latest
              command:
                - /bin/bash
                - -c
                - |
                  set -e
                  # Install jq if not present
                  which jq || (curl -sLo /tmp/jq https://github.com/jqlang/jq/releases/download/jq-1.7.1/jq-linux-amd64 && chmod +x /tmp/jq && export PATH=$PATH:/tmp)
                  
                  # Download and run script
                  curl -sLo /tmp/validateaction.sh https://raw.githubusercontent.com/YOUR_REPO/kasten-validateaction/main/validateaction.sh
                  chmod +x /tmp/validateaction.sh
                  /tmp/validateaction.sh --all
              env:
                - name: VERIFY_PERCENT
                  value: "50"
                - name: TIMEOUT_SECONDS
                  value: "3600"
              resources:
                requests:
                  cpu: 100m
                  memory: 128Mi
                limits:
                  cpu: 500m
                  memory: 256Mi
```

### Single Namespace Validation

```yaml
# ... same as above, but change the command to:
command:
  - /bin/bash
  - -c
  - |
    set -e
    curl -sLo /tmp/validateaction.sh https://raw.githubusercontent.com/YOUR_REPO/kasten-validateaction/main/validateaction.sh
    chmod +x /tmp/validateaction.sh
    /tmp/validateaction.sh wordpress  # specific namespace
```

---

## Alerting Integration

### Prometheus/AlertManager

The CronJob's success/failure status can be monitored with kube-state-metrics:

```yaml
# Alert on failed validation jobs
- alert: KastenValidationFailed
  expr: |
    kube_job_status_failed{job_name=~"kasten-validateaction-.*"} > 0
  for: 5m
  labels:
    severity: warning
  annotations:
    summary: "Kasten backup validation failed"
    description: "Job {{ $labels.job_name }} has failed"
```

### Slack Notification (via CronJob)

```yaml
command:
  - /bin/bash
  - -c
  - |
    set -e
    /tmp/validateaction.sh --all 2>&1 | tee /tmp/output.log
    EXIT_CODE=${PIPESTATUS[0]}
    
    if [ $EXIT_CODE -ne 0 ]; then
      curl -X POST -H 'Content-type: application/json' \
        --data "{\"text\":\"❌ Kasten validation failed. Check logs.\"}" \
        $SLACK_WEBHOOK_URL
    fi
    exit $EXIT_CODE
env:
  - name: SLACK_WEBHOOK_URL
    valueFrom:
      secretKeyRef:
        name: slack-webhook
        key: url
```

---

## Failure Handling

| Scenario | Behavior |
|----------|----------|
| **Validation Failed** | Errors displayed, ValidateAction preserved, exit code 1 |
| **Timeout Exceeded** | Warning displayed, ValidateAction preserved, exit code 3 |
| **No RestorePoints** | Warning displayed, exit code 4 |
| **Success** | ValidateAction deleted (unless `--no-cleanup`), exit code 0 |
| **Interrupted (Ctrl+C)** | Cleanup attempted, warning about orphaned resources |

---

## Troubleshooting

| Issue | Cause | Solution |
|-------|-------|----------|
| `jq: command not found` | jq not installed | `dnf install jq` or `apt install jq` |
| `oc: command not found` | Missing CLI | Use image with CLI or install kubectl |
| `No RestorePoint found` | No backups exist | Run a Kasten backup first |
| `ValidateAction stuck` | Large dataset or slow storage | Increase `--timeout` |
| `CRDs not found` | Kasten K10 not installed | Verify with `kubectl get crds \| grep kasten` |
| `Permission denied` | Missing RBAC | Check service account permissions |
| `Timeout exceeded` | Validation taking too long | Increase `TIMEOUT_SECONDS` or reduce `VERIFY_PERCENT` |

### Debug Mode

Run with verbose output to diagnose issues:

```bash
./validateaction.sh -v wordpress
```

### Manual Cleanup

If a ValidateAction is orphaned:

```bash
kubectl get validateaction -n kasten-io
kubectl delete validateaction <name> -n kasten-io
```

---

## Changelog

### v2.0.0

- Added configurable timeout with graceful failure
- Added signal handling (SIGINT/SIGTERM)
- Added dependency checks at startup
- Added input validation for all parameters
- Added dry-run mode (`--dry-run`)
- Added verbose mode (`--verbose`)
- Added option to specify RestorePoint (`--restorepoint`)
- Added option to validate all namespaces (`--all`)
- Added configurable Kasten namespace (`--kasten-ns`)
- Added retry logic for transient API failures
- Added meaningful exit codes
- Fixed namespace filtering (excludes system namespaces)
- Fixed container-friendly progress logging
- Fixed generateName to reflect actual namespace
- Improved error messages and output formatting

### v1.0.0

- Initial release

---

## License

This script is provided as-is, without warranty of any kind.  
You may freely modify or redistribute it for internal or personal use.
