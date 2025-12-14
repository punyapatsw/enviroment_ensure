# Kubernetes Deployment Sync Script - Walkthrough

## Overview

[kube-sync.sh](file:///c:/Users/evilp/OneDrive/Code/enviroment_ensure/kube-sync.sh) - Compare and sync Kubernetes deployments between two clusters.

## Resource Naming Convention

| Resource   | Suffix    | Example        |
| ---------- | --------- | -------------- |
| Deployment | `-prod`   | `myapp-prod`   |
| ConfigMap  | `-cm`     | `myapp-cm`     |
| Secret     | `-secret` | `myapp-secret` |
| HPA        | `-prod`   | `myapp-prod`   |

## Features

| Feature                  | Description                                               |
| ------------------------ | --------------------------------------------------------- |
| **Image Tag Comparison** | Compares only image tags (e.g., `v1.2.3`), not full paths |
| **Deployment Exclusion** | `--exclude deploy1,deploy2` to skip specific deployments  |
| **CSV Output**           | `--output csv` for Excel-friendly table output            |
| **ConfigMap Sync**       | Compares/syncs ConfigMaps (uses `-cm` suffix)             |
| **Secret Sync**          | Compares feature flags in `config.secret.yml`             |
| **HPA Sync**             | Compares/syncs HPAs (uses `-prod` suffix)                 |

## New Options (v1.1)

| Option            | Description                                     |
| ----------------- | ----------------------------------------------- | --- |
| `--exclude, -e`   | Comma-separated list of deployments to exclude  |
| `--output csv`    | Excel-friendly CSV output format                |
| `--csv-delimiter` | CSV delimiter: `,` (default) or `               | `   |
| `--csv-quote`     | CSV quote character: none (default), `'` or `"` |

## CSV Output Format

Columns: `name`, `resource`, `c1`, `c2`

```csv
name,resource,c1,c2
myapp,image,v1.2.3,v1.2.3
myapp,configmap,OK,OK
myapp,secret,OK,OK
myapp,hpa,OK,OK
```

## Usage Examples

```bash
# Compare all resources
./kube-sync.sh -c1 prod-east -c2 prod-west -n myapp

# CSV output for Excel
./kube-sync.sh -c1 prod-east -c2 prod-west -n myapp -o csv

# CSV with pipe delimiter
./kube-sync.sh -c1 prod-east -c2 prod-west -n myapp -o csv --csv-delimiter '|'

# Exclude specific deployments
./kube-sync.sh -c1 prod-east -c2 prod-west -n myapp --exclude legacy-api,test-app

# Sync with exclusions
./kube-sync.sh -c1 prod-east -c2 prod-west -n myapp --fix --exclude deprecated-svc
```

## Prerequisites

- `kubectl` installed and in PATH
- `yq` for YAML processing (secret comparison)
- `jq` for JSON processing
- Both cluster contexts configured in kubeconfig
