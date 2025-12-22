# env-compare.sh

**Environment Comparison Tool for Kubernetes**

Compare resources across multiple Kubernetes environments (sit, stg, nft, uat) with specific comparison rules per resource type.

---

## Comparison Rules

| Resource   | Clusters Compared | Rule            |
| ---------- | ----------------- | --------------- |
| Deployment | sit, stg, nft     | sit = stg = nft |
| ConfigMap  | sit, stg, nft     | sit = stg = nft |
| Secret     | sit, stg, nft     | sit = stg = nft |
| HPA        | nft, uat          | nft = uat       |

---

## Quick Start

```bash
# Basic usage - compare all deployments in a namespace
./env-compare.sh --namespace my-namespace

# Verbose output with detailed diffs
./env-compare.sh -n my-namespace --verbose

# Compare specific deployment only
./env-compare.sh -n my-namespace -d api-server-prod

# CSV output for Excel
./env-compare.sh -n my-namespace -o csv > report.csv

# JSON output for CI/CD pipelines
./env-compare.sh -n my-namespace -o json
```

---

## Requirements

- `kubectl` installed and in PATH
- `jq` for JSON processing
- `yq` (mikefarah/yq v4.49.2+) for YAML processing and exclusion logic
- Configured kubectl contexts for: `sit`, `stg`, `nft`, `uat`

---

## Command Line Options

### Required

| Option                 | Description                     |
| ---------------------- | ------------------------------- |
| `--namespace, -n <ns>` | Kubernetes namespace to compare |

### Cluster Contexts

| Option            | Default | Description                 |
| ----------------- | ------- | --------------------------- |
| `--sit <context>` | `sit`   | SIT cluster kubectl context |
| `--stg <context>` | `stg`   | STG cluster kubectl context |
| `--nft <context>` | `nft`   | NFT cluster kubectl context |
| `--uat <context>` | `uat`   | UAT cluster kubectl context |

### Options

| Option                        | Description                                                     |
| ----------------------------- | --------------------------------------------------------------- |
| `--deployment, -d <name>`     | Compare specific deployment only                                |
| `--verbose, -v`               | Show detailed diff output                                       |
| `--output, -o <format>`       | Output: `table` (default), `json`, `csv`                        |
| `--exclude, -e <list>`        | Comma-separated deployments to exclude                          |
| `--exclude-paths, -ep <list>` | Comma-separated YAML paths to exclude (e.g. `mongo.*, key.sub`) |
| `--csv-delimiter <char>`      | CSV delimiter: `,` (default) or `\|`                            |
| `--csv-quote <char>`          | CSV quote: none (default), `'` or `"`                           |
| `--help, -h`                  | Show help message                                               |
| `--version`                   | Show version                                                    |

---

## Resource Naming Convention

The script uses naming suffixes to find related resources:

| Resource   | Suffix    | Example (base: `myapp`) |
| ---------- | --------- | ----------------------- |
| Deployment | `-prod`   | `myapp-prod`            |
| ConfigMap  | `-cm`     | `myapp-cm`              |
| Secret     | `-secret` | `myapp-secret`          |
| HPA        | `-prod`   | `myapp-prod`            |

---

## Output Examples

### Table Output (default)

```
═══════════════════════════════════════════════════════════════
  Environment Comparison Tool v1.0.0
═══════════════════════════════════════════════════════════════

[INFO] Checking prerequisites...
[OK] Prerequisites check passed

[INFO] Fetching deployments from sit cluster...
[INFO] Found 3 deployment(s) to compare

━━━ Checking: api-server-prod ━━━
  deployment (sit=stg=nft):
[OK] Deployment images match across sit, stg, nft
  configmap (sit=stg=nft): api-server-cm
[DIFF] ConfigMap data mismatch: api-server-cm
  secret (sit=stg=nft): api-server-secret
[OK] Secret features match across sit, stg, nft (or not present)
  hpa (nft=uat): api-server-prod
[OK] HPA matches between nft and uat (or not present)

═══════════════════════════════════════════════════════════════
  SUMMARY
═══════════════════════════════════════════════════════════════

  Namespace:          my-namespace
  Clusters:           sit=sit, stg=stg, nft=nft, uat=uat

  Comparison Rules:
    deployment:  sit = stg = nft
    configmap:   sit = stg = nft
    secret:      sit = stg = nft
    hpa:         nft = uat

  Results:
    Total Deployments:  3
    Differences:        1
    Missing Resources:  0
    Errors:             0

  Issues Found:
    • ConfigMap data mismatch: api-server-cm

═══════════════════════════════════════════════════════════════
```

### CSV Output

```csv
name,resource,sit,stg,nft,uat
api-server,configmap,DIFF,DIFF,DIFF,N/A
api-server,deployment:main,v1.2.3,v1.2.3,v1.2.3,N/A
api-server,hpa,N/A,N/A,OK,OK
api-server,secret,OK,OK,OK,N/A
```

---

## Exit Codes

| Code | Meaning             |
| ---- | ------------------- |
| 0    | All resources match |
| 1    | Differences found   |
| 2    | Error occurred      |

---

## Examples

```bash
# Compare all deployments
./env-compare.sh -n production

# Verbose mode with specific deployment
./env-compare.sh -n production -d my-service-prod -v

# Custom cluster contexts
./env-compare.sh -n production \
  --sit gke_project_asia_sit \
  --stg gke_project_asia_stg \
  --nft gke_project_asia_nft \
  --uat gke_project_asia_uat

# Exclude legacy services
./env-compare.sh -n production --exclude legacy-api-prod,test-service-prod

# CI/CD pipeline integration
if ./env-compare.sh -n production -o json > /tmp/report.json; then
  echo "All environments in sync"
else
  echo "Differences detected!"
  cat /tmp/report.json
  exit 1
fi
```

---

## Secret Comparison

ConfigMaps and Secrets (specifically `config.secret.yml` keys) are compared by checking the full content.

- **ConfigMaps**: The entire `.data` section is deeply compared.
- **Secrets**:
  - `config.secret.yml`: Decoded, optionally filtered with exclusions, and deeply compared.
  - Other keys: Compared as string values.

### Path Exclusion

You can exclude specific fields from comparison using `--exclude-paths`. This supports:

- **Wildcards**: `mongo.*` (excludes `mongo` key and all children)
- **Nested Keys**: `app.settings.debug` (excludes specific nested key)
- **Top-level Keys**: `metadata`
