# Kasten ValidateAction Script

## Overview

A production-ready Bash script to automate validation of **Kasten K10 RestorePoints** in Kubernetes and OpenShift clusters.

The `ValidateAction` resource (introduced in Kasten 8.0.5 – see [Kasten Docs](https://docs.kasten.io/latest/api/actions#api-validate-action)) validates backup data and metadata associated with a given Restore Point. Restore points exported using Filesystem mode can use the validate action to check the volume data exported for that restore point.

This script creates one or more `ValidateAction` CRs, monitors them to completion (in parallel for large fleets), and reports detailed results as human-readable text or machine-readable JSON — designed for scheduled, at-scale validation.

> **Note:** ValidateAction only supports RestorePoints **exported in Filesystem mode**. Validating any other RestorePoint fails with `found 0 of the N requested snapshot IDs to verify`. Use `--skip-non-validatable` (or `SKIP_NON_VALIDATABLE=true`) to report those as *Skipped* instead of *Failed* in fleet-wide runs.

---

## Features

| Feature | Description |
|---------|-------------|
| **Namespace Selection** | Specific, random (with smart filtering), or all namespaces |
| **Parallel Execution** | Bounded worker pool validates many namespaces concurrently (`--concurrency`) |
| **JSON Output & Reports** | `--output json` / `--report FILE` for ingestion, dashboards, and alerting |
| **RestorePoint Selection** | Latest automatic or specific by name |
| **Non-Filesystem Handling** | Optionally classify non-validatable RestorePoints as *Skipped* |
| **Timeout Handling** | Configurable per-validation timeout prevents infinite hangs |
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
| **bash 4.3+** | Required for `mapfile` and the `wait -n` worker pool |
| **oc** or **kubectl** | CLI authenticated with the cluster. On **OpenShift**, `kubectl` may be restricted by policy — `oc` is preferred (auto-selected) and can be forced with `KUBE_CLI=oc` |
| **jq** | JSON parsing utility (required) |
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

Local / ad-hoc use:

```bash
chmod +x validateaction.sh
./validateaction.sh --help
```

For scheduled in-cluster use, see [Deployment](#deployment) and the manifests in [`deploy/`](deploy/).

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
    -t, --timeout SECS      Timeout in seconds per validation (default: 3600)
    -k, --kasten-ns NS      Kasten namespace (default: kasten-io)
    -c, --concurrency N     Max parallel validations in --all mode (default: 4)
    -o, --output FORMAT     Output format: text or json (default: text)
        --report FILE       Write aggregated JSON report to FILE
        --skip-non-validatable  Report non-Filesystem RestorePoints as Skipped
        --no-cleanup        Don't delete ValidateAction on success
        --all               Validate the latest RestorePoint of every namespace
```

### Examples

```bash
# Random namespace selection (excludes system namespaces)
./validateaction.sh

# Specific namespace
./validateaction.sh wordpress

# Specific RestorePoint
./validateaction.sh -r rp-abc123 wordpress

# Validate all namespaces, 8 in parallel
./validateaction.sh --all -c 8

# Fleet-wide run with a machine-readable report
./validateaction.sh --all -o json --report /tmp/validation.json

# Skip (rather than fail) non-Filesystem RestorePoints at scale
./validateaction.sh --all --skip-non-validatable

# Dry-run with verbose output
./validateaction.sh -n -v wordpress

# Custom verification percentage and timeout
./validateaction.sh -p 50 -t 7200 wordpress

# Using environment variables
VERIFY_PERCENT=50 TIMEOUT_SECONDS=1800 ./validateaction.sh
```

### JSON output

With `-o json` (or `--report FILE`) the script emits an aggregated document on
stdout; all logs go to stderr, so it is safe to pipe:

```json
{
  "timestamp": "2026-07-01T02:00:12Z",
  "summary": { "total": 12, "passed": 10, "failed": 1, "skipped": 1 },
  "results": [
    {
      "namespace": "wordpress",
      "restorePoint": "rp-abc123",
      "validateAction": "validate-wordpress-x9f2",
      "state": "Complete",
      "verifyFilesPercent": 50,
      "durationSeconds": 42,
      "errorCount": 0,
      "volumes": [ { "appName": "wordpress", "volumeName": "data-0", "errCount": 0, "readFileCount": 128, "readBytes": 10485760 } ],
      "errors": []
    }
  ]
}
```

---

## Environment Variables

| Variable | Default | Description |
|----------|---------|-------------|
| `KUBE_CLI` | _(auto)_ | Force the CLI (`oc` or `kubectl`). Empty = auto-detect, preferring `oc`. Set `oc` on OpenShift where `kubectl` may be restricted |
| `KASTEN_NAMESPACE` | `kasten-io` | Namespace where Kasten K10 is installed |
| `VERIFY_PERCENT` | `100` | Percentage of files to verify (1-100) |
| `TIMEOUT_SECONDS` | `3600` | Maximum time to wait per validation |
| `POLL_INTERVAL` | `5` | Seconds between status checks |
| `MAX_CONCURRENCY` | `4` | Parallel validations in `--all` mode |
| `SKIP_NON_VALIDATABLE` | `false` | Report non-Filesystem RestorePoints as *Skipped* |
| `EXCLUDE_NS_PATTERN` | `^(kube-\|openshift-\|default$\|kasten-io$)` | Regex for namespaces to exclude from `--all` / random selection |
| `RETRY_ATTEMPTS` | `3` | Number of API retry attempts |
| `RETRY_DELAY` | `5` | Seconds between retries |

---

## Exit Codes

| Code | Meaning |
|------|---------|
| `0` | Success (all validations passed) |
| `1` | One or more validations failed |
| `2` | Invalid arguments or missing dependencies |
| `3` | Timeout exceeded |
| `4` | No RestorePoints found |

---

## Deployment (air-gapped)

Manifests live in [`deploy/`](deploy/) and follow a **bake-then-run** model built
for **disconnected / air-gapped clusters**: the workload pulls only from your
internal registry and makes **no internet access at run time**.

### 1. Apply least-privilege RBAC

```bash
kubectl apply -f deploy/rbac.yaml
```

Creates a dedicated `kasten-validate` ServiceAccount with a ClusterRole scoped to
exactly what the script needs (read RestorePoints/namespaces, manage
ValidateActions). It does **not** reuse the broad `k10-k10` service account.

### 2. Mirror the base image into your internal registry

Do this once, from a host that can reach the mirror (bastion / mirror host):

```bash
skopeo copy docker://quay.io/openshift/origin-cli:4.16 \
  docker://internal-registry.example.com/openshift/origin-cli:4.16
```

### 3. Build the image (fully offline-capable)

`jq` is **vendored** into the image rather than installed over the network. Fetch
the static binary once on a connected host and drop it at `deploy/jq`:

```bash
# on a connected host, once:
curl -sLo deploy/jq https://github.com/jqlang/jq/releases/download/jq-1.7.1/jq-linux-amd64
chmod +x deploy/jq
```

Then build against the mirrored base image and push to the internal registry:

```bash
docker build \
  --build-arg BASE_IMAGE=internal-registry.example.com/openshift/origin-cli:4.16 \
  --build-arg JQ_MODE=vendored \
  -t internal-registry.example.com/kasten-validate:3.0.0 \
  -f deploy/Dockerfile .
docker push internal-registry.example.com/kasten-validate:3.0.0
```

> If your builder can reach package repos, use `--build-arg JQ_MODE=dnf` and skip
> the vendored binary. If the build host itself is offline, build elsewhere and
> transfer with `docker save | docker load` (or `skopeo copy`) into the registry.

The image bakes in `validateaction.sh`, `oc`/`kubectl`, `jq`, and bash 4.3+ — no
runtime downloads, reproducible.

### 4. Schedule the CronJob

Set the `image` reference (and `imagePullSecrets`, if required) in
[`deploy/cronjob.yaml`](deploy/cronjob.yaml) to your internal registry, then:

```bash
kubectl apply -f deploy/cronjob.yaml
```

`imagePullPolicy: IfNotPresent` avoids re-pulls. Runs nightly, validates every
namespace in parallel, and writes a JSON report to `/reports/latest.json`. Tune
via `VERIFY_PERCENT`, `MAX_CONCURRENCY`, `TIMEOUT_SECONDS`, and
`SKIP_NON_VALIDATABLE` env vars.

> **Air-gap checklist:** ✅ base image mirrored internally · ✅ `jq` vendored (no
> `curl`/`microdnf` at run time) · ✅ image pulled from internal registry ·
> ✅ script has no outbound network calls — it only talks to the in-cluster
> Kubernetes API via `oc`/`kubectl`.

---

## Scheduling from an external host (crontab / external scheduler)

If you'd rather run the script from a bastion, a management VM, or an existing
scheduler (cron, systemd timers, Rundeck, Jenkins, AWX, Control-M, …) instead of
an in-cluster CronJob, the only requirements on that host are:

- `bash` **4.3+**, `oc` or `kubectl`, and `jq` installed
- a **kubeconfig** whose credentials carry the RBAC from
  [`deploy/rbac.yaml`](deploy/rbac.yaml)

### Get a long-lived kubeconfig for the ServiceAccount

Reuse the least-privilege ServiceAccount so the host isn't granted more than the
job needs:

```bash
kubectl apply -f deploy/rbac.yaml

# Mint a token (adjust duration to your policy; some clusters cap it)
TOKEN=$(kubectl -n kasten-io create token kasten-validate --duration=24h)
APISERVER=$(kubectl config view --minify -o jsonpath='{.clusters[0].cluster.server}')

# Build a standalone kubeconfig for the scheduler host
kubectl config set-cluster k10 --server="$APISERVER" \
  --certificate-authority=/path/to/ca.crt --embed-certs=true \
  --kubeconfig=/etc/kasten-validate/kubeconfig
kubectl config set-credentials kasten-validate --token="$TOKEN" \
  --kubeconfig=/etc/kasten-validate/kubeconfig
kubectl config set-context k10 --cluster=k10 --user=kasten-validate \
  --kubeconfig=/etc/kasten-validate/kubeconfig
kubectl config use-context k10 --kubeconfig=/etc/kasten-validate/kubeconfig
```

> Tokens are time-bound. For unattended long-term scheduling, either refresh the
> token before it expires (a bound ServiceAccount token Secret, or a small
> pre-run renewal step) or use the kubeconfig your platform already rotates.

### Wrapper script

`cron` runs with a minimal environment (no interactive `PATH`, no shell profile),
so set everything explicitly and capture output. Save as
`/usr/local/bin/run-kasten-validate.sh`:

```bash
#!/usr/bin/env bash
set -euo pipefail

export PATH=/usr/local/bin:/usr/bin:/bin          # ensure oc/kubectl/jq resolve
export KUBECONFIG=/etc/kasten-validate/kubeconfig

# Tunables
export VERIFY_PERCENT=50
export MAX_CONCURRENCY=4
export SKIP_NON_VALIDATABLE=true

TS=$(date +%Y%m%d-%H%M%S)
LOG_DIR=/var/log/kasten-validate
REPORT_DIR=/var/lib/kasten-validate/reports
mkdir -p "$LOG_DIR" "$REPORT_DIR"

rc=0
/usr/local/bin/validateaction.sh --all \
  -o json --report "$REPORT_DIR/report-$TS.json" \
  > "$LOG_DIR/run-$TS.log" 2>&1 || rc=$?

# Retain the latest report and prune old ones (keep 30 days)
ln -sf "report-$TS.json" "$REPORT_DIR/latest.json"
find "$REPORT_DIR" -name 'report-*.json' -mtime +30 -delete
find "$LOG_DIR"    -name 'run-*.log'     -mtime +30 -delete

exit $rc   # 0=all passed, 1=failures, 3=timeout, 4=no restore points
```

Make it executable: `chmod +x /usr/local/bin/run-kasten-validate.sh`.

### crontab entry

```cron
# Nightly at 02:00. MAILTO delivers stderr/exit-failure mails if your MTA is set.
MAILTO=backup-admins@example.com
0 2 * * * /usr/local/bin/run-kasten-validate.sh
```

`crontab -e` for a user, or drop a file in `/etc/cron.d/` (add the run user as the
6th field there). Because the wrapper propagates the script's exit code, cron/MTA
will surface a non-zero run.

### systemd timer (alternative to cron)

`/etc/systemd/system/kasten-validate.service`:

```ini
[Unit]
Description=Kasten backup validation

[Service]
Type=oneshot
ExecStart=/usr/local/bin/run-kasten-validate.sh
User=kasten
```

`/etc/systemd/system/kasten-validate.timer`:

```ini
[Unit]
Description=Nightly Kasten backup validation

[Timer]
OnCalendar=*-*-* 02:00:00
Persistent=true          # catch up if the host was down at the scheduled time

[Install]
WantedBy=timers.target
```

Enable with `systemctl enable --now kasten-validate.timer`. Inspect runs with
`systemctl status kasten-validate.service` and `journalctl -u kasten-validate`.

### External schedulers (Rundeck / Jenkins / AWX / Control-M)

Point the job at the wrapper (or call `validateaction.sh` directly) and let the
scheduler key off the **exit code** and archive the **JSON report** as a build
artifact:

- **Exit codes** drive job status: `0` success, `1` validation failures, `3`
  timeout, `4` no RestorePoints (see [Exit Codes](#exit-codes)).
- **`--report FILE`** (or `-o json` on stdout) gives a machine-readable artifact
  to attach, parse for notifications, or feed a dashboard.
- Set `concurrencyPolicy`/"skip if already running" in the scheduler so two runs
  never overlap (mirrors the CronJob's `Forbid`).

---

## Alerting Integration

### Prometheus / AlertManager

The CronJob's success/failure status can be monitored with kube-state-metrics:

```yaml
# Alert on failed validation jobs
- alert: KastenValidationFailed
  expr: |
    kube_job_status_failed{job_name=~"kasten-validate-.*"} > 0
  for: 5m
  labels:
    severity: warning
  annotations:
    summary: "Kasten backup validation failed"
    description: "Job {{ $labels.job_name }} has failed"
```

### Consuming the JSON report

The aggregated report (`-o json` / `--report`) is easy to post-process for
notifications or dashboards. Example: alert to Slack only on failures.

```bash
report=$(/usr/local/bin/validateaction.sh --all -o json --skip-non-validatable)
failed=$(jq -r '.summary.failed' <<<"$report")

if [[ "$failed" -gt 0 ]]; then
  names=$(jq -r '[.results[] | select(.state=="Failed" or .state=="Timeout") | .namespace] | join(", ")' <<<"$report")
  curl -sX POST -H 'Content-type: application/json' \
    --data "{\"text\":\"❌ Kasten validation failed in: ${names}\"}" \
    "$SLACK_WEBHOOK_URL"
fi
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
| `error: ... forbidden` with kubectl on OpenShift | `kubectl` restricted by cluster policy | Use `oc` (install it) or set `KUBE_CLI=oc`; the script auto-prefers `oc` and warns when it detects OpenShift under `kubectl` |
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

### v3.0.0

- **Fixed** critical bug where the success/failure verdict captured the results
  table instead of the error count, corrupting the pass/fail decision
- **Fixed** `set -e` interaction with `((counter++))` that aborted `--all` runs
  after the first success
- **Fixed** `verifyFilesPercent` emitted as a quoted string; now an integer per
  the Kasten API schema
- Added **parallel execution** with a bounded worker pool (`--concurrency` / `MAX_CONCURRENCY`)
- Added **JSON output** (`--output json`) and **aggregated reports** (`--report FILE`)
- Added `--skip-non-validatable` to classify non-Filesystem RestorePoints as *Skipped*
- Added explicit `bash 4.3+` version check with a clear error
- Added packaged deployment manifests under `deploy/` (least-privilege RBAC,
  Dockerfile, CronJob) — removed the insecure runtime `curl`-from-GitHub pattern
- Hardened result parsing to match the documented `status.actionDetails` schema
- Unified single / random / all code paths through one `process_one_ns` function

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
