# kasten-validateaction

## Overview

A **ValidateAction** resource (introduced in Kasten 8.0.5 – see [Kasten Docs](https://docs.kasten.io/latest/api/actions#api-validate-action)) validates backup data and metadata associated with a given Restore Point.  
Restore points exported using Filesystem mode can use the validate action to check the volume data exported for that restore point.

This Bash script automates validation of the **latest Kasten RestorePoint** in a Kubernetes or OpenShift cluster.  
It lists all namespaces, optionally selects one at random, retrieves the most recent RestorePoint, creates a `ValidateAction` to verify data integrity, monitors validation in real time, and displays detailed results.  
If validation fails, it logs all errors and exits with a non‑zero code, marking the pod as failed.  

---

## Features

- ✅ Lists or randomly selects a namespace  
- ✅ Detects the latest RestorePoint automatically  
- ✅ Creates and monitors a ValidateAction until completion  
- ✅ Displays detailed validation results (per‑volume stats, errors, etc.)  
- ✅ Logs all output to OpenShift pod logs (stdout/stderr)  
- ✅ Exits with non‑zero code on failure (pod marked as failed)  
- ✅ Compatible with **OpenShift 4.x** and **Kubernetes**  
- ✅ Can be run interactively or as a **CronJob**  

---

## Requirements

| Component | Description |
|------------|-------------|
| **oc** or **kubectl** | CLI tool authenticated with the cluster |
| **jq** | JSON parsing utility |
| **column** | For clean, tabular output |
| **Kasten K10** | Installed in the cluster (for RestorePoint & ValidateAction CRDs) |

Your user or service account must have permissions to:
- List and get `restorepoints.apps.kio.kasten.io`
- Create and get `validateaction.actions.kio.kasten.io`
- Access the `kasten-io` namespace

---

## Usage

### Manual Execution

```bash
chmod +x validateaction-ocp.sh
./validateaction-ocp.sh [namespace]
```

If no namespace is provided, the script randomly selects one.

**Environment variable:**
- `VERIFY_PERCENT` (default: `100`) – Percentage of files to verify

Example:
```bash
VERIFY_PERCENT=50 ./validateaction-ocp.sh wordpress
```

The script will:
1. Retrieve the latest RestorePoint in the namespace
2. Create a ValidateAction CR
3. Monitor progress until complete or failed
4. Log details and exit with `0` (success) or `1` (failure)

Logs appear in real time in the OpenShift **Pod logs** view.

---

## OpenShift CronJob Example

Run validation nightly at 2 AM, logging to OpenShift console.

```yaml
apiVersion: batch/v1
kind: CronJob
metadata:
  name: kasten-validateaction
  namespace: kasten-io
spec:
  schedule: "0 2 * * *"  # every day at 2 AM
  successfulJobsHistoryLimit: 2
  failedJobsHistoryLimit: 3
  jobTemplate:
    spec:
      template:
        spec:
          serviceAccountName: k10-kasten-svc
          restartPolicy: Never
          containers:
            - name: kasten-validate
              image: quay.io/openshift/origin-cli:latest
              command:
                - /bin/bash
                - -c
                - |
                  set -e
                  curl -s -o /tmp/validateaction-ocp.sh https://raw.githubusercontent.com/YOUR_REPO/kasten-validateaction/main/validateaction-ocp.sh
                  chmod +x /tmp/validateaction-ocp.sh
                  /tmp/validateaction-ocp.sh
              env:
                - name: VERIFY_PERCENT
                  value: "50"
```

### Behavior
- Logs are visible directly via `oc logs job/...` or in the OpenShift console.
- If validation fails, the pod exits with code `1`, marking the job as **Failed**.
- If successful, the ValidateAction is automatically deleted.

---

## Failure Handling

If validation fails:
- Errors are displayed in the logs.
- The script exits with code `1`.
- OpenShift marks the pod/job as **Failed**.

If successful:
- The ValidateAction resource is deleted automatically.
- Exit code `0` indicates a clean run.

---

## Troubleshooting

| Issue | Cause | Fix |
|-------|--------|-----|
| `jq: command not found` | jq not installed | Install with `dnf install jq` or `brew install jq` |
| `oc: command not found` | Missing CLI | Use `quay.io/openshift/origin-cli:latest` image |
| `No RestorePoint found` | No backups for namespace | Run a Kasten backup first |
| `ValidateAction stuck in Running` | Large dataset or slow storage | Increase polling interval |
| `CRDs not found` | Kasten K10 not installed | Verify `oc get crds | grep kasten` |

---

## License

This script is provided as-is, without warranty of any kind.  
You may freely modify or redistribute it for internal or personal use.
