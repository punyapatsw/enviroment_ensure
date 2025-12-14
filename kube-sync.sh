#!/bin/bash
#
# kube-sync.sh - Compare and sync Kubernetes deployments between two clusters
# 
# Compares deployments, ConfigMaps, and HPAs between two clusters.
# Syncs from cluster1 (source) to cluster2 (target).
#

set -o pipefail

# =============================================================================
# COLORS AND FORMATTING
# =============================================================================
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
CYAN='\033[0;36m'
BOLD='\033[1m'
NC='\033[0m' # No Color

# =============================================================================
# GLOBALS
# =============================================================================
VERSION="1.0.0"
CLUSTER1=""
CLUSTER2=""
NAMESPACE=""
DEPLOYMENT=""
VERBOSE=false
FIX_MODE=false
IGNORE_MISSING=false
OUTPUT_FORMAT="table"
COMPARE_LABELS=false
COMPARE_RESOURCES=false
COMPARE_REPLICAS=false
SYNC_RESOURCES="all"  # Comma-separated list: deployment,configmap,hpa,secret or 'all'
EXCLUDE_DEPLOYMENTS=""  # Comma-separated list of deployment names to exclude

# Resource naming suffixes - configure how related resources are named
# Given a base name (e.g., "myapp"), the full names will be:
#   deployment: myapp-prod, configmap: myapp-cm, secret: myapp-secret, hpa: myapp-prod
SUFFIX_DEPLOYMENT="-prod"
SUFFIX_CONFIGMAP="-cm"
SUFFIX_SECRET="-secret"
SUFFIX_HPA="-prod"

# Valid sync resource types - add/remove types here to extend functionality
# To add a new resource type:
#   1. Add it to this array
#   2. Add a should_sync check in process_deployment()
#   3. Add compare_<type>() and fix_<type>() functions
declare -a VALID_SYNC_RESOURCES=("deployment" "configmap" "hpa" "secret")

# Counters for summary
TOTAL_DEPLOYMENTS=0
DIFF_COUNT=0
FIXED_COUNT=0
ERROR_COUNT=0
MISSING_COUNT=0

# Arrays to store issues for end report
declare -a ISSUES=()
declare -a ERRORS=()

# Table results storage for CSV output: "deploy_name|resource_type|c1_value|c2_value"
declare -a TABLE_RESULTS=()

# CSV output options
CSV_DELIMITER=","   # Default: comma, can be set to "|"
CSV_QUOTE=""        # Default: no quote, can be set to "'" or '"'

# =============================================================================
# HELPER FUNCTIONS
# =============================================================================

print_header() {
    echo -e "${BOLD}${BLUE}═══════════════════════════════════════════════════════════════${NC}"
    echo -e "${BOLD}${BLUE}  Kubernetes Deployment Sync Tool v${VERSION}${NC}"
    echo -e "${BOLD}${BLUE}═══════════════════════════════════════════════════════════════${NC}"
    echo ""
}

log_info() {
    echo -e "${BLUE}[INFO]${NC} $1"
}

log_success() {
    echo -e "${GREEN}[OK]${NC} $1"
}

log_warning() {
    echo -e "${YELLOW}[WARN]${NC} $1"
}

log_error() {
    echo -e "${RED}[ERROR]${NC} $1"
    ERRORS+=("$1")
    ((ERROR_COUNT++))
}

log_diff() {
    echo -e "${RED}[DIFF]${NC} $1"
    ISSUES+=("$1")
    ((DIFF_COUNT++))
}

log_missing() {
    echo -e "${YELLOW}[MISSING]${NC} $1"
    ((MISSING_COUNT++))
}

log_fixed() {
    echo -e "${GREEN}[FIXED]${NC} $1"
    ((FIXED_COUNT++))
}

log_verbose() {
    if [[ "$VERBOSE" == true ]]; then
        echo -e "${CYAN}[VERBOSE]${NC} $1"
    fi
}

# Check if a resource type should be synced
# Usage: should_sync "deployment" or should_sync "configmap" or should_sync "hpa"
should_sync() {
    local resource_type=$1
    if [[ "$SYNC_RESOURCES" == "all" ]]; then
        return 0
    fi
    if [[ ",$SYNC_RESOURCES," == *",$resource_type,"* ]]; then
        return 0
    fi
    return 1
}

# Check if a deployment should be excluded
# Usage: is_excluded "deployment-name"
is_excluded() {
    local deploy_name=$1
    if [[ -z "$EXCLUDE_DEPLOYMENTS" ]]; then
        return 1  # Not excluded
    fi
    if [[ ",$EXCLUDE_DEPLOYMENTS," == *",$deploy_name,"* ]]; then
        return 0  # Excluded
    fi
    return 1
}

# Extract image tag from full image string
# e.g., "gcr.io/project/image:v1.2.3" -> "v1.2.3"
# If no tag present, returns "latest"
extract_image_tag() {
    local image=$1
    if [[ "$image" == *":"* ]]; then
        echo "${image##*:}"
    else
        echo "latest"
    fi
}

# Record a comparison result for CSV output
# Usage: record_result "deploy_name" "resource_type" "c1_value" "c2_value"
record_result() {
    local name=$1
    local resource=$2
    local c1_value=$3
    local c2_value=$4
    TABLE_RESULTS+=("${name}|${resource}|${c1_value}|${c2_value}")
}

show_usage() {
    # Use echo -e to properly interpret color escape sequences
    echo -e "${BOLD}Usage:${NC}
    $(basename "$0") --cluster1 <context> --cluster2 <context> --namespace <ns> [OPTIONS]

${BOLD}Description:${NC}
    Compare and synchronize Kubernetes deployments between two clusters.
    Syncs from cluster1 (source of truth) to cluster2 (target).

${BOLD}Required Arguments:${NC}
    --cluster1, -c1 <context>    Source cluster kubectl context
    --cluster2, -c2 <context>    Target cluster kubectl context  
    --namespace, -n <namespace>  Namespace to compare

${BOLD}Options:${NC}
    --deployment, -d <name>      Compare specific deployment only
    --verbose, -v                Show detailed diff output
    --fix                        Apply fixes to cluster2 (default: dry-run)
    --dry-run                    Only show differences, don't apply (default)
    --ignore-missing             Skip resources missing in one cluster
    --sync <resources>           Resources to sync: all, or comma-separated list of:
                                 ${VALID_SYNC_RESOURCES[*]} (default: all)
    --labels                     Also compare deployment labels
    --resources                  Also compare resource limits/requests
    --replicas                   Also compare replica counts
    --output, -o <format>        Output format: table, json, yaml, csv (default: table)
    --exclude, -e <deployments>  Comma-separated list of deployments to exclude
    --csv-delimiter <char>       CSV delimiter: ',' (default) or '|'
    --csv-quote <char>           CSV quote character: none (default), "'" or '"'
    --help, -h                   Show this help message
    --version                    Show version

${BOLD}Examples:${NC}
    # Compare all deployments (dry-run)
    $(basename "$0") --cluster1 prod-east --cluster2 prod-west --namespace myapp

    # Verbose diff output
    $(basename "$0") -c1 prod-east -c2 prod-west -n myapp --verbose

    # Apply fixes to sync cluster2 with cluster1
    $(basename "$0") -c1 prod-east -c2 prod-west -n myapp --fix

    # Sync only deployments and configmaps (skip HPAs)
    $(basename "$0") -c1 prod-east -c2 prod-west -n myapp --fix --sync deployment,configmap

    # Sync only deployments (skip configmaps and HPAs)
    $(basename "$0") -c1 prod-east -c2 prod-west -n myapp --fix --sync deployment

    # Compare specific deployment with all checks
    $(basename "$0") -c1 prod-east -c2 prod-west -n myapp -d api-server --labels --resources --replicas -v

    # JSON output for CI/CD
    $(basename "$0") -c1 prod-east -c2 prod-west -n myapp --output json

    # CSV output for Excel
    $(basename "$0") -c1 prod-east -c2 prod-west -n myapp --output csv

    # CSV with pipe delimiter and double-quote
    $(basename "$0") -c1 prod-east -c2 prod-west -n myapp -o csv --csv-delimiter '|' --csv-quote '\"'

    # Exclude specific deployments
    $(basename "$0") -c1 prod-east -c2 prod-west -n myapp --exclude legacy-api,test-app

${BOLD}Exit Codes:${NC}
    0    No differences found
    1    Differences found (or fixed in --fix mode)
    2    Error occurred
"
}

# =============================================================================
# ARGUMENT PARSING
# =============================================================================

parse_args() {
    while [[ $# -gt 0 ]]; do
        case $1 in
            --cluster1|-c1)
                CLUSTER1="$2"
                shift 2
                ;;
            --cluster2|-c2)
                CLUSTER2="$2"
                shift 2
                ;;
            --namespace|-n)
                NAMESPACE="$2"
                shift 2
                ;;
            --deployment|-d)
                DEPLOYMENT="$2"
                shift 2
                ;;
            --verbose|-v)
                VERBOSE=true
                shift
                ;;
            --fix)
                FIX_MODE=true
                shift
                ;;
            --dry-run)
                FIX_MODE=false
                shift
                ;;
            --ignore-missing)
                IGNORE_MISSING=true
                shift
                ;;
            --labels)
                COMPARE_LABELS=true
                shift
                ;;
            --resources)
                COMPARE_RESOURCES=true
                shift
                ;;
            --replicas)
                COMPARE_REPLICAS=true
                shift
                ;;
            --sync)
                SYNC_RESOURCES="$2"
                shift 2
                ;;
            --output|-o)
                OUTPUT_FORMAT="$2"
                shift 2
                ;;
            --exclude|-e)
                EXCLUDE_DEPLOYMENTS="$2"
                shift 2
                ;;
            --csv-delimiter)
                CSV_DELIMITER="$2"
                shift 2
                ;;
            --csv-quote)
                CSV_QUOTE="$2"
                shift 2
                ;;
            --help|-h)
                show_usage
                exit 0
                ;;
            --version)
                echo "kube-sync.sh version $VERSION"
                exit 0
                ;;
            *)
                log_error "Unknown option: $1"
                show_usage
                exit 2
                ;;
        esac
    done
}

validate_args() {
    local valid=true

    if [[ -z "$CLUSTER1" ]]; then
        log_error "Missing required argument: --cluster1"
        valid=false
    fi

    if [[ -z "$CLUSTER2" ]]; then
        log_error "Missing required argument: --cluster2"
        valid=false
    fi

    if [[ -z "$NAMESPACE" ]]; then
        log_error "Missing required argument: --namespace"
        valid=false
    fi

    if [[ "$OUTPUT_FORMAT" != "table" && "$OUTPUT_FORMAT" != "json" && "$OUTPUT_FORMAT" != "yaml" && "$OUTPUT_FORMAT" != "csv" ]]; then
        log_error "Invalid output format: $OUTPUT_FORMAT (must be table, json, yaml, or csv)"
        valid=false
    fi

    # Validate CSV options
    if [[ -n "$CSV_DELIMITER" && "$CSV_DELIMITER" != "," && "$CSV_DELIMITER" != "|" ]]; then
        log_error "Invalid CSV delimiter: $CSV_DELIMITER (must be ',' or '|')"
        valid=false
    fi

    if [[ -n "$CSV_QUOTE" && "$CSV_QUOTE" != "'" && "$CSV_QUOTE" != '"' ]]; then
        log_error "Invalid CSV quote: $CSV_QUOTE (must be single-quote, double-quote, or empty)"
        valid=false
    fi

    # Validate --sync resources
    if [[ "$SYNC_RESOURCES" != "all" ]]; then
        IFS=',' read -ra sync_types <<< "$SYNC_RESOURCES"
        for sync_type in "${sync_types[@]}"; do
            # Trim whitespace
            sync_type=$(echo "$sync_type" | tr -d ' ')
            local is_valid=false
            for valid_type in "${VALID_SYNC_RESOURCES[@]}"; do
                if [[ "$sync_type" == "$valid_type" ]]; then
                    is_valid=true
                    break
                fi
            done
            if [[ "$is_valid" == false ]]; then
                log_error "Invalid sync resource type: '$sync_type'"
                log_error "Valid types are: ${VALID_SYNC_RESOURCES[*]} (or 'all')"
                valid=false
            fi
        done
    fi

    if [[ "$valid" == false ]]; then
        echo ""
        show_usage
        exit 2
    fi
}

# =============================================================================
# KUBECTL HELPERS
# =============================================================================

check_prerequisites() {
    log_info "Checking prerequisites..."

    # Check kubectl
    if ! command -v kubectl &> /dev/null; then
        log_error "kubectl is not installed or not in PATH"
        exit 2
    fi
    log_verbose "kubectl found: $(which kubectl)"

    # Check cluster1 context
    if ! kubectl config get-contexts "$CLUSTER1" &> /dev/null; then
        log_error "Cluster context not found: $CLUSTER1"
        exit 2
    fi
    log_verbose "Cluster1 context valid: $CLUSTER1"

    # Check cluster2 context
    if ! kubectl config get-contexts "$CLUSTER2" &> /dev/null; then
        log_error "Cluster context not found: $CLUSTER2"
        exit 2
    fi
    log_verbose "Cluster2 context valid: $CLUSTER2"

    # Check namespace exists in both clusters
    if ! kubectl --context="$CLUSTER1" get namespace "$NAMESPACE" &> /dev/null; then
        log_error "Namespace '$NAMESPACE' not found in cluster1 ($CLUSTER1)"
        exit 2
    fi
    log_verbose "Namespace exists in cluster1"

    if ! kubectl --context="$CLUSTER2" get namespace "$NAMESPACE" &> /dev/null; then
        log_error "Namespace '$NAMESPACE' not found in cluster2 ($CLUSTER2)"
        exit 2
    fi
    log_verbose "Namespace exists in cluster2"

    log_success "Prerequisites check passed"
    echo ""
}

kubectl_c1() {
    kubectl --context="$CLUSTER1" -n "$NAMESPACE" "$@"
}

kubectl_c2() {
    kubectl --context="$CLUSTER2" -n "$NAMESPACE" "$@"
}

# =============================================================================
# RESOURCE FETCHING
# =============================================================================

get_deployments() {
    local context=$1
    if [[ -n "$DEPLOYMENT" ]]; then
        kubectl --context="$context" -n "$NAMESPACE" get deployment "$DEPLOYMENT" -o jsonpath='{.metadata.name}' 2>/dev/null
    else
        kubectl --context="$context" -n "$NAMESPACE" get deployments -o jsonpath='{.items[*].metadata.name}' 2>/dev/null
    fi
}

get_deployment_images() {
    local context=$1
    local deploy_name=$2
    kubectl --context="$context" -n "$NAMESPACE" get deployment "$deploy_name" \
        -o jsonpath='{range .spec.template.spec.containers[*]}{.name}={.image}{"\n"}{end}' 2>/dev/null
}

get_deployment_labels() {
    local context=$1
    local deploy_name=$2
    kubectl --context="$context" -n "$NAMESPACE" get deployment "$deploy_name" \
        -o jsonpath='{.metadata.labels}' 2>/dev/null | jq -S '.' 2>/dev/null || echo "{}"
}

get_deployment_resources() {
    local context=$1
    local deploy_name=$2
    kubectl --context="$context" -n "$NAMESPACE" get deployment "$deploy_name" \
        -o jsonpath='{range .spec.template.spec.containers[*]}{.name}: requests={.resources.requests}, limits={.resources.limits}{"\n"}{end}' 2>/dev/null
}

get_deployment_replicas() {
    local context=$1
    local deploy_name=$2
    kubectl --context="$context" -n "$NAMESPACE" get deployment "$deploy_name" \
        -o jsonpath='{.spec.replicas}' 2>/dev/null
}

get_configmap() {
    local context=$1
    local cm_name=$2
    kubectl --context="$context" -n "$NAMESPACE" get configmap "$cm_name" -o yaml 2>/dev/null
}

get_configmap_data() {
    local context=$1
    local cm_name=$2
    kubectl --context="$context" -n "$NAMESPACE" get configmap "$cm_name" \
        -o jsonpath='{.data}' 2>/dev/null | jq -S '.' 2>/dev/null || echo "{}"
}

get_hpa() {
    local context=$1
    local hpa_name=$2
    kubectl --context="$context" -n "$NAMESPACE" get hpa "$hpa_name" -o yaml 2>/dev/null
}

get_hpa_spec() {
    local context=$1
    local hpa_name=$2
    kubectl --context="$context" -n "$NAMESPACE" get hpa "$hpa_name" \
        -o jsonpath='{.spec}' 2>/dev/null | jq -S '.' 2>/dev/null || echo "{}"
}

get_secret() {
    local context=$1
    local secret_name=$2
    kubectl --context="$context" -n "$NAMESPACE" get secret "$secret_name" -o yaml 2>/dev/null
}

# Get feature-related fields from config.secret.yml in a secret
# Only extracts: enable-features, feature, features
get_secret_config_features() {
    local context=$1
    local secret_name=$2
    
    # Get the base64-encoded config.secret.yml field
    local config_b64=$(kubectl --context="$context" -n "$NAMESPACE" get secret "$secret_name" \
        -o jsonpath='{.data.config\.secret\.yml}' 2>/dev/null)
    
    if [[ -z "$config_b64" ]]; then
        log_verbose "Secret '$secret_name' has no config.secret.yml field"
        echo "{}"
        return
    fi
    
    # Decode base64
    local decoded=$(echo "$config_b64" | base64 -d 2>/dev/null)
    
    if [[ -z "$decoded" ]]; then
        log_verbose "Failed to decode config.secret.yml in '$secret_name'"
        echo "{}"
        return
    fi
    
    # Use yq (kislyuk/yq - Python wrapper for jq) to convert YAML to JSON
    # and extract only feature-related fields
    # kislyuk/yq outputs JSON by default, uses jq filter syntax
    local result=$(echo "$decoded" | yq -r '.["enable-features"] // .feature // .features // {}' 2>/dev/null)
    
    if [[ -n "$result" && "$result" != "null" ]]; then
        echo "$result" | jq -S '.' 2>/dev/null || echo "$result"
    else
        echo "{}"
    fi
}

# =============================================================================
# COMPARISON FUNCTIONS
# =============================================================================

compare_images() {
    local deploy_name=$1
    local images1=$(get_deployment_images "$CLUSTER1" "$deploy_name")
    local images2=$(get_deployment_images "$CLUSTER2" "$deploy_name")
    
    if [[ -z "$images1" ]]; then
        log_error "Could not get images from cluster1 for deployment: $deploy_name"
        record_result "$deploy_name" "image" "ERROR" "N/A"
        return 1
    fi
    
    if [[ -z "$images2" ]]; then
        if [[ "$IGNORE_MISSING" == true ]]; then
            log_missing "Deployment '$deploy_name' not found in cluster2"
            record_result "$deploy_name" "image" "(images)" "MISSING"
            return 0
        else
            log_diff "Deployment '$deploy_name' missing in cluster2"
            record_result "$deploy_name" "image" "(images)" "MISSING"
            return 1
        fi
    fi

    local has_diff=false
    
    while IFS= read -r line1; do
        local container_name=$(echo "$line1" | cut -d'=' -f1)
        local image1=$(echo "$line1" | cut -d'=' -f2-)
        local image2=$(echo "$images2" | grep "^${container_name}=" | cut -d'=' -f2-)
        
        # Extract tags only for comparison
        local tag1=$(extract_image_tag "$image1")
        local tag2=$(extract_image_tag "$image2")
        
        # Record result for CSV
        record_result "$deploy_name" "image" "$tag1" "$tag2"
        
        # Compare tags only
        if [[ "$tag1" != "$tag2" ]]; then
            has_diff=true
            log_diff "Image tag mismatch in $deploy_name/$container_name: $tag1 vs $tag2"
            if [[ "$VERBOSE" == true ]]; then
                echo -e "    ${RED}- Cluster1: $image1${NC}"
                echo -e "    ${GREEN}+ Cluster2: $image2${NC}"
            fi
        fi
    done <<< "$images1"
    
    if [[ "$has_diff" == true ]]; then
        return 1
    fi
    return 0
}

compare_labels() {
    local deploy_name=$1
    local labels1=$(get_deployment_labels "$CLUSTER1" "$deploy_name")
    local labels2=$(get_deployment_labels "$CLUSTER2" "$deploy_name")
    
    if [[ "$labels1" != "$labels2" ]]; then
        log_diff "Labels mismatch in deployment: $deploy_name"
        if [[ "$VERBOSE" == true ]]; then
            echo -e "    ${CYAN}Cluster1 labels:${NC}"
            echo "$labels1" | sed 's/^/        /'
            echo -e "    ${CYAN}Cluster2 labels:${NC}"
            echo "$labels2" | sed 's/^/        /'
        fi
        return 1
    fi
    return 0
}

compare_resources() {
    local deploy_name=$1
    local res1=$(get_deployment_resources "$CLUSTER1" "$deploy_name")
    local res2=$(get_deployment_resources "$CLUSTER2" "$deploy_name")
    
    if [[ "$res1" != "$res2" ]]; then
        log_diff "Resource limits/requests mismatch in deployment: $deploy_name"
        if [[ "$VERBOSE" == true ]]; then
            echo -e "    ${CYAN}Cluster1 resources:${NC}"
            echo "$res1" | sed 's/^/        /'
            echo -e "    ${CYAN}Cluster2 resources:${NC}"
            echo "$res2" | sed 's/^/        /'
        fi
        return 1
    fi
    return 0
}

compare_replicas() {
    local deploy_name=$1
    local rep1=$(get_deployment_replicas "$CLUSTER1" "$deploy_name")
    local rep2=$(get_deployment_replicas "$CLUSTER2" "$deploy_name")
    
    if [[ "$rep1" != "$rep2" ]]; then
        log_diff "Replica count mismatch in deployment: $deploy_name (cluster1: $rep1, cluster2: $rep2)"
        return 1
    fi
    return 0
}

compare_configmap() {
    local cm_name=$1
    local deploy_name=${2:-$cm_name}  # Use deploy_name for grouping if provided
    
    local cm1_exists=$(kubectl_c1 get configmap "$cm_name" 2>/dev/null)
    local cm2_exists=$(kubectl_c2 get configmap "$cm_name" 2>/dev/null)
    
    if [[ -z "$cm1_exists" ]]; then
        log_verbose "ConfigMap '$cm_name' not found in cluster1 (skipping)"
        return 0
    fi
    
    if [[ -z "$cm2_exists" ]]; then
        if [[ "$IGNORE_MISSING" == true ]]; then
            log_missing "ConfigMap '$cm_name' not found in cluster2"
            record_result "$deploy_name" "configmap" "exists" "MISSING"
            return 0
        else
            log_diff "ConfigMap '$cm_name' missing in cluster2"
            record_result "$deploy_name" "configmap" "exists" "MISSING"
            return 1
        fi
    fi
    
    local data1=$(get_configmap_data "$CLUSTER1" "$cm_name")
    local data2=$(get_configmap_data "$CLUSTER2" "$cm_name")
    
    if [[ "$data1" != "$data2" ]]; then
        log_diff "ConfigMap data mismatch: $cm_name"
        record_result "$deploy_name" "configmap" "data" "DIFF"
        if [[ "$VERBOSE" == true ]]; then
            echo -e "    ${CYAN}Diff:${NC}"
            diff <(echo "$data1") <(echo "$data2") | sed 's/^/        /' || true
        fi
        return 1
    fi
    record_result "$deploy_name" "configmap" "OK" "OK"
    return 0
}

compare_hpa() {
    local hpa_name=$1
    local deploy_name=${2:-$hpa_name}  # Use deploy_name for grouping if provided
    
    local hpa1_exists=$(kubectl_c1 get hpa "$hpa_name" 2>/dev/null)
    local hpa2_exists=$(kubectl_c2 get hpa "$hpa_name" 2>/dev/null)
    
    if [[ -z "$hpa1_exists" ]]; then
        log_verbose "HPA '$hpa_name' not found in cluster1 (skipping)"
        return 0
    fi
    
    if [[ -z "$hpa2_exists" ]]; then
        if [[ "$IGNORE_MISSING" == true ]]; then
            log_missing "HPA '$hpa_name' not found in cluster2"
            record_result "$deploy_name" "hpa" "exists" "MISSING"
            return 0
        else
            log_diff "HPA '$hpa_name' missing in cluster2"
            record_result "$deploy_name" "hpa" "exists" "MISSING"
            return 1
        fi
    fi
    
    local spec1=$(get_hpa_spec "$CLUSTER1" "$hpa_name")
    local spec2=$(get_hpa_spec "$CLUSTER2" "$hpa_name")
    
    if [[ "$spec1" != "$spec2" ]]; then
        log_diff "HPA spec mismatch: $hpa_name"
        record_result "$deploy_name" "hpa" "spec" "DIFF"
        if [[ "$VERBOSE" == true ]]; then
            echo -e "    ${CYAN}Diff:${NC}"
            diff <(echo "$spec1") <(echo "$spec2") | sed 's/^/        /' || true
        fi
        return 1
    fi
    record_result "$deploy_name" "hpa" "OK" "OK"
    return 0
}

compare_secret() {
    local secret_name=$1
    local deploy_name=${2:-$secret_name}  # Use deploy_name for grouping if provided
    
    local secret1_exists=$(kubectl_c1 get secret "$secret_name" 2>/dev/null)
    local secret2_exists=$(kubectl_c2 get secret "$secret_name" 2>/dev/null)
    
    if [[ -z "$secret1_exists" ]]; then
        log_verbose "Secret '$secret_name' not found in cluster1 (skipping)"
        return 0
    fi
    
    if [[ -z "$secret2_exists" ]]; then
        if [[ "$IGNORE_MISSING" == true ]]; then
            log_missing "Secret '$secret_name' not found in cluster2"
            record_result "$deploy_name" "secret" "exists" "MISSING"
            return 0
        else
            log_diff "Secret '$secret_name' missing in cluster2"
            record_result "$deploy_name" "secret" "exists" "MISSING"
            return 1
        fi
    fi
    
    # Compare only feature-related fields from config.secret.yml
    local features1=$(get_secret_config_features "$CLUSTER1" "$secret_name")
    local features2=$(get_secret_config_features "$CLUSTER2" "$secret_name")
    
    if [[ "$features1" != "$features2" ]]; then
        log_diff "Secret feature flags mismatch: $secret_name"
        record_result "$deploy_name" "secret" "features" "DIFF"
        if [[ "$VERBOSE" == true ]]; then
            echo -e "    ${CYAN}Feature fields diff (enable-features/feature/features):${NC}"
            diff <(echo "$features1") <(echo "$features2") | sed 's/^/        /' || true
        fi
        return 1
    fi
    record_result "$deploy_name" "secret" "OK" "OK"
    return 0
}

# =============================================================================
# FIX FUNCTIONS
# =============================================================================

fix_deployment_image() {
    local deploy_name=$1
    
    log_info "Syncing deployment images: $deploy_name"
    
    # Get the deployment from cluster1 and extract container images
    local images1=$(get_deployment_images "$CLUSTER1" "$deploy_name")
    
    while IFS= read -r line; do
        local container_name=$(echo "$line" | cut -d'=' -f1)
        local image=$(echo "$line" | cut -d'=' -f2-)
        
        if kubectl_c2 set image deployment/"$deploy_name" "$container_name=$image" 2>/dev/null; then
            log_fixed "Updated $deploy_name/$container_name to $image"
        else
            log_error "Failed to update image for $deploy_name/$container_name"
        fi
    done <<< "$images1"
}

fix_configmap() {
    local cm_name=$1
    
    log_info "Syncing ConfigMap: $cm_name"
    
    # Export from cluster1, remove cluster-specific metadata, apply to cluster2
    local cm_yaml=$(kubectl_c1 get configmap "$cm_name" -o yaml 2>/dev/null | \
        sed '/resourceVersion:/d' | \
        sed '/uid:/d' | \
        sed '/creationTimestamp:/d' | \
        sed '/selfLink:/d')
    
    if echo "$cm_yaml" | kubectl_c2 apply -f - 2>/dev/null; then
        log_fixed "Synced ConfigMap: $cm_name"
    else
        log_error "Failed to sync ConfigMap: $cm_name"
    fi
}

fix_hpa() {
    local hpa_name=$1
    
    log_info "Syncing HPA: $hpa_name"
    
    # Export from cluster1, remove cluster-specific metadata, apply to cluster2
    local hpa_yaml=$(kubectl_c1 get hpa "$hpa_name" -o yaml 2>/dev/null | \
        sed '/resourceVersion:/d' | \
        sed '/uid:/d' | \
        sed '/creationTimestamp:/d' | \
        sed '/selfLink:/d' | \
        sed '/status:/,$d')
    
    if echo "$hpa_yaml" | kubectl_c2 apply -f - 2>/dev/null; then
        log_fixed "Synced HPA: $hpa_name"
    else
        log_error "Failed to sync HPA: $hpa_name"
    fi
}

fix_secret() {
    local secret_name=$1
    
    log_info "Syncing Secret: $secret_name"
    
    # Export from cluster1, remove cluster-specific metadata, apply to cluster2
    local secret_yaml=$(kubectl_c1 get secret "$secret_name" -o yaml 2>/dev/null | \
        sed '/resourceVersion:/d' | \
        sed '/uid:/d' | \
        sed '/creationTimestamp:/d' | \
        sed '/selfLink:/d')
    
    if echo "$secret_yaml" | kubectl_c2 apply -f - 2>/dev/null; then
        log_fixed "Synced Secret: $secret_name"
    else
        log_error "Failed to sync Secret: $secret_name"
    fi
}

fix_replicas() {
    local deploy_name=$1
    local replicas=$(get_deployment_replicas "$CLUSTER1" "$deploy_name")
    
    log_info "Syncing replicas for $deploy_name to $replicas"
    
    if kubectl_c2 scale deployment "$deploy_name" --replicas="$replicas" 2>/dev/null; then
        log_fixed "Scaled $deploy_name to $replicas replicas"
    else
        log_error "Failed to scale $deploy_name"
    fi
}

# =============================================================================
# OUTPUT FORMATTERS
# =============================================================================

output_json() {
    local deployments_json="["
    local first=true
    
    for deploy in $1; do
        if [[ "$first" != true ]]; then
            deployments_json+=","
        fi
        first=false
        
        local images1=$(get_deployment_images "$CLUSTER1" "$deploy")
        local images2=$(get_deployment_images "$CLUSTER2" "$deploy")
        
        deployments_json+="{\"name\":\"$deploy\","
        deployments_json+="\"cluster1_images\":\"$(echo $images1 | tr '\n' ' ')\","
        deployments_json+="\"cluster2_images\":\"$(echo $images2 | tr '\n' ' ')\"}"
    done
    
    deployments_json+="]"
    
    cat << EOF
{
    "cluster1": "$CLUSTER1",
    "cluster2": "$CLUSTER2",
    "namespace": "$NAMESPACE",
    "total_deployments": $TOTAL_DEPLOYMENTS,
    "differences": $DIFF_COUNT,
    "errors": $ERROR_COUNT,
    "missing": $MISSING_COUNT,
    "fixed": $FIXED_COUNT,
    "deployments": $deployments_json
}
EOF
}

# Output results as CSV (Excel-friendly)
# Columns: name, resource, c1, c2
# Results are grouped by deployment name
output_csv() {
    local d="${CSV_DELIMITER:-,}"    # Default to comma
    local q="${CSV_QUOTE:-}"         # Default to no quote
    
    # Print header
    echo "${q}name${q}${d}${q}resource${q}${d}${q}c1${q}${d}${q}c2${q}"
    
    # Sort results by deployment name (first field) to keep deployments together
    # Using a simple approach: print all, sort, then format
    local sorted_results=$(printf '%s\n' "${TABLE_RESULTS[@]}" | sort -t'|' -k1,1)
    
    while IFS= read -r row; do
        if [[ -z "$row" ]]; then
            continue
        fi
        IFS='|' read -r name resource c1 c2 <<< "$row"
        echo "${q}${name}${q}${d}${q}${resource}${q}${d}${q}${c1}${q}${d}${q}${c2}${q}"
    done <<< "$sorted_results"
}

print_summary() {
    echo ""
    echo -e "${BOLD}${BLUE}═══════════════════════════════════════════════════════════════${NC}"
    echo -e "${BOLD}${BLUE}  SUMMARY${NC}"
    echo -e "${BOLD}${BLUE}═══════════════════════════════════════════════════════════════${NC}"
    echo ""
    echo -e "  Cluster1 (source):  ${CYAN}$CLUSTER1${NC}"
    echo -e "  Cluster2 (target):  ${CYAN}$CLUSTER2${NC}"
    echo -e "  Namespace:          ${CYAN}$NAMESPACE${NC}"
    echo -e "  Mode:               ${CYAN}$(if [[ "$FIX_MODE" == true ]]; then echo "FIX"; else echo "DRY-RUN"; fi)${NC}"
    echo -e "  Sync Resources:     ${CYAN}$SYNC_RESOURCES${NC}"
    echo ""
    echo -e "  ${BOLD}Results:${NC}"
    echo -e "    Total Deployments:  $TOTAL_DEPLOYMENTS"
    echo -e "    Differences:        $(if [[ $DIFF_COUNT -gt 0 ]]; then echo -e "${RED}$DIFF_COUNT${NC}"; else echo -e "${GREEN}$DIFF_COUNT${NC}"; fi)"
    echo -e "    Missing Resources:  $(if [[ $MISSING_COUNT -gt 0 ]]; then echo -e "${YELLOW}$MISSING_COUNT${NC}"; else echo "$MISSING_COUNT"; fi)"
    echo -e "    Errors:             $(if [[ $ERROR_COUNT -gt 0 ]]; then echo -e "${RED}$ERROR_COUNT${NC}"; else echo "$ERROR_COUNT"; fi)"
    if [[ "$FIX_MODE" == true ]]; then
        echo -e "    Fixed:              $(if [[ $FIXED_COUNT -gt 0 ]]; then echo -e "${GREEN}$FIXED_COUNT${NC}"; else echo "$FIXED_COUNT"; fi)"
    fi
    echo ""
    
    # Print all issues at the end
    if [[ ${#ISSUES[@]} -gt 0 ]]; then
        echo -e "${BOLD}${YELLOW}  Issues Found:${NC}"
        for issue in "${ISSUES[@]}"; do
            echo -e "    ${YELLOW}•${NC} $issue"
        done
        echo ""
    fi
    
    # Print all errors at the end
    if [[ ${#ERRORS[@]} -gt 0 ]]; then
        echo -e "${BOLD}${RED}  Errors:${NC}"
        for error in "${ERRORS[@]}"; do
            echo -e "    ${RED}•${NC} $error"
        done
        echo ""
    fi
    
    echo -e "${BOLD}${BLUE}═══════════════════════════════════════════════════════════════${NC}"
}

# =============================================================================
# MAIN PROCESS
# =============================================================================

process_deployment() {
    local deploy_name=$1
    local has_diff=false
    
    # Derive base name by removing deployment suffix
    # e.g., nginx-web-prod -> nginx-web (when SUFFIX_DEPLOYMENT="-prod")
    local base_name="${deploy_name%${SUFFIX_DEPLOYMENT}}"
    
    echo ""
    echo -e "${BOLD}━━━ Checking deployment: $deploy_name ━━━${NC}"
    log_verbose "Base name: $base_name"
    
    # Compare images (if deployment sync is enabled)
    if should_sync "deployment"; then
        if ! compare_images "$deploy_name"; then
            has_diff=true
            if [[ "$FIX_MODE" == true ]]; then
                fix_deployment_image "$deploy_name"
            fi
        else
            log_success "Images match"
        fi
    else
        log_verbose "Skipping deployment sync (not in --sync list)"
    fi
    
    # Compare labels (if enabled)
    if [[ "$COMPARE_LABELS" == true ]]; then
        if ! compare_labels "$deploy_name"; then
            has_diff=true
            # Labels sync would require full deployment replace - skip for safety
            log_warning "Label sync not implemented (requires full deployment replace)"
        else
            log_success "Labels match"
        fi
    fi
    
    # Compare resources (if enabled)
    if [[ "$COMPARE_RESOURCES" == true ]]; then
        if ! compare_resources "$deploy_name"; then
            has_diff=true
            # Resource sync would require patch - complex, skip for now
            log_warning "Resource sync not implemented (use kubectl patch manually)"
        else
            log_success "Resources match"
        fi
    fi
    
    # Compare replicas (if enabled)
    if [[ "$COMPARE_REPLICAS" == true ]]; then
        if ! compare_replicas "$deploy_name"; then
            has_diff=true
            if [[ "$FIX_MODE" == true ]]; then
                fix_replicas "$deploy_name"
            fi
        else
            log_success "Replicas match"
        fi
    fi
    
    # Compare ConfigMap (using base name + configmap suffix) - if configmap sync is enabled
    if should_sync "configmap"; then
        local cm_name="${base_name}${SUFFIX_CONFIGMAP}"
        echo -e "${CYAN}  Checking ConfigMap: $cm_name${NC}"
        if ! compare_configmap "$cm_name" "$base_name"; then
            has_diff=true
            if [[ "$FIX_MODE" == true ]]; then
                fix_configmap "$cm_name"
            fi
        else
            log_success "ConfigMap matches (or not present)"
        fi
    else
        log_verbose "Skipping ConfigMap sync (not in --sync list)"
    fi
    
    # Compare Secret (using base name + secret suffix) - if secret sync is enabled
    if should_sync "secret"; then
        local secret_name="${base_name}${SUFFIX_SECRET}"
        echo -e "${CYAN}  Checking Secret: $secret_name${NC}"
        if ! compare_secret "$secret_name" "$base_name"; then
            has_diff=true
            if [[ "$FIX_MODE" == true ]]; then
                fix_secret "$secret_name"
            fi
        else
            log_success "Secret feature flags match (or not present)"
        fi
    else
        log_verbose "Skipping Secret sync (not in --sync list)"
    fi
    
    # Compare HPA (using base name + hpa suffix) - if hpa sync is enabled
    if should_sync "hpa"; then
        local hpa_name="${base_name}${SUFFIX_HPA}"
        echo -e "${CYAN}  Checking HPA: $hpa_name${NC}"
        if ! compare_hpa "$hpa_name" "$base_name"; then
            has_diff=true
            if [[ "$FIX_MODE" == true ]]; then
                fix_hpa "$hpa_name"
            fi
        else
            log_success "HPA matches (or not present)"
        fi
    else
        log_verbose "Skipping HPA sync (not in --sync list)"
    fi
    
    return $(if [[ "$has_diff" == true ]]; then echo 1; else echo 0; fi)
}

main() {
    parse_args "$@"
    validate_args
    
    if [[ "$OUTPUT_FORMAT" == "table" ]]; then
        print_header
    fi
    
    check_prerequisites
    
    # Get deployments list
    log_info "Fetching deployments from cluster1..."
    local deployments=$(get_deployments "$CLUSTER1")
    
    if [[ -z "$deployments" ]]; then
        if [[ -n "$DEPLOYMENT" ]]; then
            log_error "Deployment '$DEPLOYMENT' not found in cluster1"
        else
            log_error "No deployments found in namespace '$NAMESPACE' on cluster1"
        fi
        exit 2
    fi
    
    TOTAL_DEPLOYMENTS=$(echo "$deployments" | wc -w)
    log_info "Found $TOTAL_DEPLOYMENTS deployment(s) to compare"
    
    if [[ "$FIX_MODE" == true ]]; then
        echo ""
        log_warning "FIX MODE ENABLED - Changes will be applied to cluster2"
        echo ""
    fi
    
    # Process each deployment
    for deploy in $deployments; do
        # Check if deployment should be excluded
        if is_excluded "$deploy"; then
            log_verbose "Skipping excluded deployment: $deploy"
            continue
        fi
        process_deployment "$deploy"
    done
    
    # Output based on format
    if [[ "$OUTPUT_FORMAT" == "json" ]]; then
        output_json "$deployments"
    elif [[ "$OUTPUT_FORMAT" == "yaml" ]]; then
        output_json "$deployments" | yq -P 2>/dev/null || output_json "$deployments"
    elif [[ "$OUTPUT_FORMAT" == "csv" ]]; then
        output_csv
    else
        print_summary
    fi
    
    # Exit code
    if [[ $ERROR_COUNT -gt 0 ]]; then
        exit 2
    elif [[ $DIFF_COUNT -gt 0 ]]; then
        exit 1
    else
        exit 0
    fi
}

# Run main
main "$@"
