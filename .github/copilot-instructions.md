# Copilot Instructions for enviroment_ensure

## Project Overview

Shell-based Kubernetes environment comparison and sync tools. Two main scripts compare/sync resources (Deployments, ConfigMaps, Secrets, HPAs) across multiple clusters (sit, stg, nft, uat).

## Key Scripts

| Script           | Purpose                                            |
| ---------------- | -------------------------------------------------- |
| `env-compare.sh` | Read-only comparison across 4 environments         |
| `kube-sync.sh`   | Compare and optionally sync between 2 clusters     |

## Resource Naming Convention

Scripts expect related resources to follow this naming pattern:

| Resource   | Suffix    | Example (base: `myapp`) |
| ---------- | --------- | ----------------------- |
| Deployment | `-prod`   | `myapp-prod`            |
| ConfigMap  | `-cm`     | `myapp-cm`              |
| Secret     | `-secret` | `myapp-secret`          |
| HPA        | `-prod`   | `myapp-prod`            |

## Comparison Rules

- **Deployments/ConfigMaps/Secrets**: `sit = stg = nft` (lower environments must match)
- **HPAs**: `nft = uat` (performance configs must match)

## Shell Conventions

- Use `set -o pipefail` at script start
- Color constants: `RED`, `GREEN`, `YELLOW`, `BLUE`, `CYAN`, `BOLD`, `NC`
- Logging helpers: `log_info`, `log_success`, `log_warning`, `log_error`, `log_diff`, `log_verbose`
- Helper pattern: `is_excluded()`, `should_sync()` return 0 for true, 1 for false

## Testing

Use `test-yamls/` directory for local testing. Each subdirectory (`sit/`, `stg/`, `nft/`, `uat/`) contains sample resources.

```bash
# Test with local YAML files instead of live clusters
./env-compare.sh -n test-app --verbose
```

## Dependencies

- `kubectl` - Kubernetes CLI
- `jq` - JSON processing
- `yq` (mikefarah/yq v4.49.2+) - YAML processing and path exclusions

## Output Formats

Scripts support `--output` flag: `table` (default), `json`, `csv`. CSV output is Excel-friendly with configurable delimiter (`--csv-delimiter`) and quote character (`--csv-quote`).

## When Adding Features

1. Add new resource types to `VALID_RESOURCES` or `VALID_SYNC_RESOURCES` array
2. Create `compare_<type>()` and `fix_<type>()` functions following existing patterns
3. Add suffix constant (e.g., `SUFFIX_NEWTYPE="-suffix"`)
4. Update help text in `show_help()` function
