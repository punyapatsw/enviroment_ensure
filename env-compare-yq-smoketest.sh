#!/bin/bash
#
# env-compare-yq-smoketest.sh - Minimal yq syntax smoke test for env-compare.sh
#
# Runs a few yq expressions that mirror how env-compare.sh uses yq
# (apply_exclusions + key/value extraction) against local test-yamls.
# This does NOT talk to any Kubernetes cluster.

set -euo pipefail

SCRIPT_NAME="$(basename "$0")"
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
CONFIGMAP_FILE="$ROOT_DIR/test-yamls/sit/configmap.yaml"

usage() {
    echo "Usage: $SCRIPT_NAME" >&2
    echo "Runs yq smoke tests against test-yamls/sit/configmap.yaml" >&2
}

check_requirements() {
    if ! command -v yq >/dev/null 2>&1; then
        echo "[ERROR] yq is not installed or not in PATH" >&2
        exit 1
    fi

    if [[ ! -f "$CONFIGMAP_FILE" ]]; then
        echo "[ERROR] Test file not found: $CONFIGMAP_FILE" >&2
        exit 1
    fi
}

run_smoketests() {
    echo "[INFO] Using yq: $(yq --version)"
    echo "[INFO] Test file: $CONFIGMAP_FILE"

    echo "[TEST] keys | .[]"
    yq e 'keys | .[]' "$CONFIGMAP_FILE" >/dev/null

    echo "[TEST] del(.data) | del(.\"data\")"
    yq e 'del(.data) | del(."data")' "$CONFIGMAP_FILE" >/dev/null

    echo "[TEST] .data | keys | .[]"
    yq e '.data | keys | .[]' "$CONFIGMAP_FILE" >/dev/null

    echo "[TEST] .data | .[\"NGINX_HOST\"]  (as JSON)"
    yq e '.data | .["NGINX_HOST"]' -o=json "$CONFIGMAP_FILE" >/dev/null

        # ---------------------------------------------------------------------
        # Exclusion/path-style tests mirroring apply_exclusions() behavior
        # ---------------------------------------------------------------------
        local tmp_yaml
        tmp_yaml="$(mktemp)"

        cat >"$tmp_yaml" <<'EOF'
mongo:
    uri: "mongodb://localhost:27017"
    pool: 5
metadata:
    creationTimestamp: "2025-01-01T00:00:00Z"
    labels:
        app: demo
"metadata.creationTimestamp": "shadow-value"
EOF

        echo "[TEST] wildcard-style exclusion (mongo.* -> del(.mongo))"
        yq e 'del(.mongo)' "$tmp_yaml" >/dev/null

        echo "[TEST] exact top-level key exclusion (metadata)"
        yq e 'del(.metadata) | del(."metadata")' "$tmp_yaml" >/dev/null

        echo "[TEST] dotted-path exclusion (metadata.creationTimestamp)"
        yq e 'del(.metadata.creationTimestamp) | del(."metadata.creationTimestamp")' "$tmp_yaml" >/dev/null

        rm -f "$tmp_yaml"

    echo "[OK] All yq smoketests passed. Syntax matches env-compare.sh usage."
}

main() {
    if [[ ${1:-} == "-h" || ${1:-} == "--help" ]]; then
        usage
        exit 0
    fi

    check_requirements
    run_smoketests
}

main "$@"
