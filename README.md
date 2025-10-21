# kasten-validateaction

## Overview

A ValidateAction resource (introduced in Kasten 8.0.5 - see https://docs.kasten.io/latest/api/actions#api-validate-action) validates backup data and metadata associated with a given Restore Point. Restore points exported using Filesystem mode can use the validate action to check the volume data exported for that restore point.

This Bash script automates validation of the **latest Kasten RestorePoint** in a Kubernetes or OpenShift 4 cluster.  
It lists all namespaces, can pick one randomly, retrieves the most recent RestorePoint, creates a `ValidateAction` to verify data integrity, monitors the validation job in real time, logs output, pushes Prometheus metrics, and supports process parallelization.

---

## Features

- ✅ Lists or randomly picks namespaces  
- ✅ Detects the latest RestorePoint automatically  
- ✅ Prompts for or defines percentage of data to verify  
- ✅ Creates and monitors a ValidateAction until completion  
- ✅ Displays full validation results (phase, per-volume stats, errors)  
- ✅ Deletes the ValidateAction automatically if successful  
- ✅ Supports OpenShift 4 (`oc` or `kubectl`)  
- ✅ Supports parallel execution with `xargs -P`  
- ✅ Exports Prometheus metrics for integration  
- ✅ Generates detailed logs for each validation run  

---

## Requirements

| Component | Description |
|------------|-------------|
| **oc / kubectl** | Must be configured and authenticated with your cluster |
| **jq** | For parsing JSON output |
| **column** | For clean, aligned tables |
| **Kasten K10** | Installed in the cluster (for RestorePoint & ValidateAction CRDs) |

Make sure your user/service account has permissions to:
- List and get `restorepoints.apps.kio.kasten.io`
- Create and get `validateaction.actions.kio.kasten.io`

---

## Usage

```bash
chmod +x validateaction.sh
./validateaction.sh
```

Example output:
```
=== Available namespaces ===
default
wordpress
kasten-io
============================

Randomly selected namespace: wordpress
🔍 Searching for the latest RestorePoint in namespace 'wordpress'...

✅ Latest RestorePoint in 'wordpress': scheduled-czqcd9ngj2

NAME                 CREATED                      EXPORT_PROFILE
scheduled-czqcd9ngj2 2025-10-20T00:01:06Z         locationprofile

Enter percentage of files to verify (1–100): 100
✅ Creating ValidateAction for restore point 'scheduled-czqcd9ngj2'...

⏳ Monitoring progress (refresh every 1s)...
validate-sample-app-abc12   Running   2025-10-20T15:51:04Z
validate-sample-app-abc12   Complete  2025-10-20T15:51:04Z

===== Action Details =====
ATTEMPT  STATE      START                    END
1        succeeded  2025-10-20T15:51:04Z     2025-10-20T15:51:11Z

APP        VOLUME                     ERRCOUNT  READ_FILES  READ_BYTES
wordpress  wordpress                  0         1219        20326822
wordpress  data-wordpress-mariadb-0   0         18          124083941

No errors reported (errorCount=0).
Prometheus metrics pushed successfully.
Logs stored in: ./logs/validateaction-wordpress-20251020.log
```

---

## OpenShift 4 Compatibility

This script supports **OpenShift 4** out of the box.

- Detects and uses `oc` CLI if available.  
- Supports OpenShift RBAC, Projects, and SCCs.  
- Can run as a **CronJob**, **Job**, or from a bastion host.  
- Compatible with both traditional and restricted SCC contexts (depending on permissions).  

Parallelization is handled using:
```bash
oc get ns --no-headers -o custom-columns=":metadata.name" | xargs -P 3 -I{} bash get-latest-restore-ocp.sh "{}"
```

---

## Logging and Metrics

Each validation run generates:
- `logs/validateaction-<namespace>-<timestamp>.log` — detailed job log  
- Prometheus metrics exposed via local endpoint or pushgateway (optional)

Metrics include:
| Metric | Description |
|---------|-------------|
| `kasten_validate_success_total` | Number of successful validations |
| `kasten_validate_failure_total` | Number of failed validations |
| `kasten_validate_duration_seconds` | Duration per validation run |
| `kasten_validate_errors_total` | Number of errors encountered |

---

## Troubleshooting

| Issue | Cause | Fix |
|-------|--------|-----|
| `jq: command not found` | jq not installed | Install with `apt install jq` or `brew install jq` |
| `No RestorePoint found` | No backups exist for the namespace | Run a backup first |
| ValidateAction stays in Running | Large data set or slow cluster | Wait longer or increase polling interval |
| CRDs not found | Kasten K10 not installed or not ready | Verify `oc get crds | grep kasten` |

---

## Example Flow Diagram

```
┌────────────────┐
│ Pick Namespace │ (manual or random)
└──────┬─────────┘
       │
       ▼
┌──────────────────────────┐
│ Get Latest RestorePoint  │
└──────┬───────────────────┘
       │
       ▼
┌─────────────────────────────┐
│ Create ValidateAction (YAML)│
└──────┬──────────────────────┘
       │
       ▼
┌─────────────────────────────┐
│ Monitor Until Complete/Fail │
└──────┬──────────────────────┘
       │
       ▼
┌─────────────────────────────┐
│ Display Validation Results  │
└──────┬──────────────────────┘
       │
       ▼
┌─────────────────────────────┐
│ Log + Push Prom Metrics     │
└──────┬──────────────────────┘
       │
       ▼
┌─────────────────────────────┐
│ Delete ValidateAction (if OK)│
└─────────────────────────────┘
```

---

## License

This script is provided as-is, without warranty of any kind.  
You may freely modify or redistribute it for internal or personal use.
