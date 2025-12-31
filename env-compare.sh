#!/bin/bash
#
# env-compare.sh - Compare Kubernetes resources across multiple environments
# 
# Compares resources across sit, stg, nft, uat clusters.
# Report-only mode - no fixes applied.
#
# Comparison rules:
#   - deployment: sit = stg = nft
#   - configmap:  sit = stg = nft
#   - secret:     sit = stg = nft
#   - hpa:        nft = uat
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
MAGENTA='\033[0;35m'
BOLD='\033[1m'
NC='\033[0m' # No Color

# =============================================================================
# DEFAULT PARAMETERS - Edit these to set your defaults
# =============================================================================
DEFAULT_NAMESPACE=""              # e.g., "myapp"
DEFAULT_SIT="sit"                 # SIT cluster context
DEFAULT_STG="stg"                 # STG cluster context
DEFAULT_NFT="nft"                 # NFT cluster context
DEFAULT_UAT="uat"                 # UAT cluster context
DEFAULT_EXCLUDE=""                # Comma-separated deployments to exclude
DEFAULT_OUTPUT="table"            # Output format: table, json, csv
DEFAULT_VERBOSE=false             # Verbose mode
DEFAULT_CSV_DELIMITER=","         # CSV column delimiter
DEFAULT_CSV_QUOTE=""              # CSV quote character (empty = no quotes)
DEFAULT_INNER_SEPARATOR=" "       # Separator for multiple keys within a cell (space, comma, etc.)

# =============================================================================
# GLOBALS
# =============================================================================
VERSION="1.0.0"

# Cluster contexts - initialized from defaults
CLUSTER_SIT="${DEFAULT_SIT}"
CLUSTER_STG="${DEFAULT_STG}"
CLUSTER_NFT="${DEFAULT_NFT}"
CLUSTER_UAT="${DEFAULT_UAT}"

NAMESPACE="${DEFAULT_NAMESPACE}"
DEPLOYMENT=""
VERBOSE="${DEFAULT_VERBOSE}"
OUTPUT_FORMAT="${DEFAULT_OUTPUT}"
EXCLUDE_DEPLOYMENTS="${DEFAULT_EXCLUDE}"

# Resource types to compare: 'all' or comma-separated list of: deployment,configmap,secret,hpa
COMPARE_RESOURCES="all"

# Paths to exclude from YAML comparison (comma-separated, e.g., "mongo.*,metadata.creationTimestamp")
EXCLUDE_PATHS=""

# Resource naming suffixes (matching kube-sync.sh conventions)
SUFFIX_DEPLOYMENT="-deployment-prod"
SUFFIX_CONFIGMAP="-cm"
SUFFIX_SECRET="-secret"
SUFFIX_HPA="-deployment-prod"

# Valid resource types for comparison
declare -a VALID_RESOURCES=("deployment" "configmap" "hpa" "secret")

# Counters for summary
TOTAL_DEPLOYMENTS=0
DIFF_COUNT=0
ERROR_COUNT=0
MISSING_COUNT=0

# Arrays to store issues for end report
declare -a ISSUES=()
declare -a ERRORS=()

# Table results storage for CSV output
declare -a TABLE_RESULTS=()

# CSV output options
CSV_DELIMITER="${DEFAULT_CSV_DELIMITER}"
CSV_QUOTE="${DEFAULT_CSV_QUOTE}"
CSV_OUTPUT_FILE=""
INNER_SEPARATOR="${DEFAULT_INNER_SEPARATOR}"

# =============================================================================
# HELPER FUNCTIONS
# =============================================================================

print_header() {
    echo -e "${BOLD}${BLUE}═══════════════════════════════════════════════════════════════${NC}"
    echo -e "${BOLD}${BLUE}  Environment Comparison Tool v${VERSION}${NC}"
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

log_verbose() {
    if [[ "$VERBOSE" == true ]]; then
        echo -e "${CYAN}[VERBOSE]${NC} $1"
    fi
}

# Check if a deployment should be excluded
is_excluded() {
    local deploy_name=$1
    if [[ -z "$EXCLUDE_DEPLOYMENTS" ]]; then
        return 1
    fi
    # Normalize: remove spaces around commas for matching
    local normalized=$(echo "$EXCLUDE_DEPLOYMENTS" | sed 's/ *, */,/g')
    if [[ ",$normalized," == *",$deploy_name,"* ]]; then
        return 0
    fi
    return 1
}

# Check if a resource type should be compared
should_compare() {
    local resource_type=$1
    if [[ "$COMPARE_RESOURCES" == "all" ]]; then
        return 0
    fi
    if [[ ",$COMPARE_RESOURCES," == *",$resource_type,"* ]]; then
        return 0
    fi
    return 1
}

# Extract image tag from full image string
extract_image_tag() {
    local image=$1
    if [[ "$image" == *":"* ]]; then
        echo "${image##*:}"
    else
        echo "latest"
    fi
}

# Apply exclusions to YAML content using yq
apply_exclusions() {
    local content=$1
    if [[ -z "$content" || "$content" == "{}" || -z "$EXCLUDE_PATHS" ]]; then
        echo "$content"
        return
    fi
    
    local yq_filter=""
    IFS=',' read -ra EXCL_ARRAY <<< "$EXCLUDE_PATHS"
    for excl in "${EXCL_ARRAY[@]}"; do
        # Trim whitespace
        excl=$(echo "$excl" | xargs)
        [[ -z "$excl" ]] && continue
        
        # Build yq filter
        if [[ "$excl" == *"*" ]]; then
            # Wildcard: mongo.* -> del(.mongo)
            # Remove .* explicitly
            local prefix="${excl%\.*}"
            if [[ -z "$yq_filter" ]]; then
                yq_filter="del(.$prefix)"
            else
                yq_filter="$yq_filter | del(.$prefix)"
            fi
        else
            # Exact path: del(.path) | del(."path") to handle both styles safely
            # Note: For v4, wrapping in quotes handles special chars in keys
            if [[ -z "$yq_filter" ]]; then
                yq_filter="del(.$excl) | del(.\"$excl\")"
            else
                yq_filter="$yq_filter | del(.$excl) | del(.\"$excl\")"
            fi
        fi
    done
    
    if [[ -n "$yq_filter" ]]; then
        echo "$content" | yq e "$yq_filter" - 2>/dev/null
    else
        echo "$content"
    fi
}

# Escape values that might trigger Excel formulas (prefix with space if starts with =, +, -, ~, @)
escape_excel() {
    local val="$1"
    if [[ "$val" =~ ^[=+\-~@] ]]; then
        echo " $val"
    else
        echo "$val"
    fi
}

# Record a comparison result for CSV output
record_result() {
    local name=$1
    local resource=$2
    local sit_value=$3
    local stg_value=$4
    local nft_value=$5
    local uat_value=${6:-"N/A"}
    
    # Escape Excel formula triggers for configmap and secret
    if [[ "$resource" == "configmap" || "$resource" == "secret" ]]; then
        sit_value=$(escape_excel "$sit_value")
        stg_value=$(escape_excel "$stg_value")
        nft_value=$(escape_excel "$nft_value")
        uat_value=$(escape_excel "$uat_value")
    fi
    
    # Encode values: escape pipes for storage
    local sit_enc=$(echo "$sit_value" | sed 's/|/¦/g')
    local stg_enc=$(echo "$stg_value" | sed 's/|/¦/g')
    local nft_enc=$(echo "$nft_value" | sed 's/|/¦/g')
    local uat_enc=$(echo "$uat_value" | sed 's/|/¦/g')
    TABLE_RESULTS+=("${name}|${resource}|${sit_enc}|${stg_enc}|${nft_enc}|${uat_enc}")
}

show_usage() {
    echo -e "${BOLD}Usage:${NC}
    $(basename "$0") --namespace <ns> [OPTIONS]

${BOLD}Description:${NC}
    Compare Kubernetes resources across 4 environments (sit, stg, nft, uat).
    Report-only mode - identifies differences but does not apply fixes.

${BOLD}Comparison Rules:${NC}
    deployment:  sit = stg = nft
    configmap:   sit = stg = nft
    secret:      sit = stg = nft
    hpa:         nft = uat

${BOLD}Options:${NC}
    --namespace, -n <namespace>  Namespace to compare (default: $DEFAULT_NAMESPACE)

${BOLD}Cluster Context Options:${NC}
    --sit <context>              SIT cluster context (default: sit)
    --stg <context>              STG cluster context (default: stg)
    --nft <context>              NFT cluster context (default: nft)
    --uat <context>              UAT cluster context (default: uat)

${BOLD}Options:${NC}
    --deployment, -d <name>      Compare specific deployment only
    --verbose, -v                Show detailed diff output
    --output, -o <format>        Output format: table, json, csv (default: table)
    --exclude, -e <deployments>  Comma-separated list of deployments to exclude
    --resources, -r <list>       Comma-separated list of resources to compare (default: all)
                                 Valid: deployment, configmap, secret, hpa
    --exclude-paths, -ep <paths> Comma-separated list of paths to exclude (e.g. mongo.*,key.sub)
    --csv-delimiter <char>       CSV column delimiter: ',' (default) or '|'
    --csv-quote <char>           CSV quote character: empty (default), \"'\" or '\"'
    --inner-separator <str>      Separator for keys within a cell (default: space)
    --csv-file <path>            Write CSV output to file
    --help, -h                   Show this help message
    --version                    Show version

${BOLD}Examples:${NC}
    # Compare all deployments in namespace
    $(basename "$0") --namespace myapp

    # Compare only secrets and configmaps
    $(basename "$0") -n myapp -r secret,configmap

    # Verbose comparison for specific deployment
    $(basename "$0") -n myapp -d api-server --verbose

    # CSV output with custom delimiter
    $(basename "$0") -n myapp -o csv --csv-delimiter '|'

    # Use custom cluster contexts
    $(basename "$0") -n myapp --sit sit-cluster --stg stg-cluster

    # Exclude specific deployments
    $(basename "$0") -n myapp --exclude legacy-api,test-app

${BOLD}Exit Codes:${NC}
    0    All resources match
    1    Differences found
    2    Error occurred
"
}

# =============================================================================
# ARGUMENT PARSING
# =============================================================================

parse_args() {
    while [[ $# -gt 0 ]]; do
        case $1 in
            --namespace|-n)
                NAMESPACE="$2"
                shift 2
                ;;
            --sit)
                CLUSTER_SIT="$2"
                shift 2
                ;;
            --stg)
                CLUSTER_STG="$2"
                shift 2
                ;;
            --nft)
                CLUSTER_NFT="$2"
                shift 2
                ;;
            --uat)
                CLUSTER_UAT="$2"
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
            --output|-o)
                OUTPUT_FORMAT="$2"
                shift 2
                ;;
            --exclude|-e)
                EXCLUDE_DEPLOYMENTS="$2"
                shift 2
                ;;
            --resources|-r)
                COMPARE_RESOURCES="$2"
                shift 2
                ;;
            --exclude-paths|-ep)
                EXCLUDE_PATHS="$2"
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
            --csv-file)
                CSV_OUTPUT_FILE="$2"
                shift 2
                ;;
            --inner-separator)
                INNER_SEPARATOR="$2"
                shift 2
                ;;
            --help|-h)
                show_usage
                exit 0
                ;;
            --version)
                echo "env-compare.sh version $VERSION"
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

    # Use default namespace if not provided
    if [[ -z "$NAMESPACE" ]]; then
        NAMESPACE="$DEFAULT_NAMESPACE"
    fi
    
    if [[ -z "$NAMESPACE" ]]; then
        log_error "Missing required argument: --namespace (and no default set)"
        valid=false
    fi

    if [[ "$OUTPUT_FORMAT" != "table" && "$OUTPUT_FORMAT" != "json" && "$OUTPUT_FORMAT" != "csv" ]]; then
        log_error "Invalid output format: $OUTPUT_FORMAT (must be table, json, or csv)"
        valid=false
    fi

    if [[ -n "$CSV_DELIMITER" && "$CSV_DELIMITER" != "," && "$CSV_DELIMITER" != "|" ]]; then
        log_error "Invalid CSV delimiter: $CSV_DELIMITER (must be ',' or '|')"
        valid=false
    fi

    if [[ -n "$CSV_QUOTE" && "$CSV_QUOTE" != "'" && "$CSV_QUOTE" != '"' ]]; then
        log_error "Invalid CSV quote: $CSV_QUOTE (must be single-quote, double-quote, or empty)"
        valid=false
    fi
    
    if [[ -z "$INNER_SEPARATOR" ]]; then
        INNER_SEPARATOR=" "
    fi

    if [[ "$COMPARE_RESOURCES" != "all" ]]; then
        IFS=',' read -ra RESOURCES <<< "$COMPARE_RESOURCES"
        for res in "${RESOURCES[@]}"; do
            local found=false
            for valid_res in "${VALID_RESOURCES[@]}"; do
                if [[ "$res" == "$valid_res" ]]; then
                    found=true
                    break
                fi
            done
            if [[ "$found" == false ]]; then
                log_error "Invalid resource type: $res (valid: ${VALID_RESOURCES[*]})"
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

    # Check required tools
    local missing_tools=()
    
    # Check kubectl
    if ! command -v kubectl &> /dev/null; then
        missing_tools+=("kubectl")
    else
        log_verbose "kubectl found: $(which kubectl)"
    fi
    
    # Check jq
    if ! command -v jq &> /dev/null; then
        missing_tools+=("jq")
    else
        log_verbose "jq found: $(which jq) (version: $(jq --version 2>/dev/null))"
    fi
    
    # Check yq (mikefarah/yq v4+)
    if ! command -v yq &> /dev/null; then
        missing_tools+=("yq")
    else
        local yq_version=$(yq --version 2>/dev/null)
        log_verbose "yq found: $(which yq) (version: $yq_version)"
        # Verify it's mikefarah/yq v4+ (not python-yq)
        if ! echo "$yq_version" | grep -qE 'version v?4'; then
            log_warning "yq version may not be compatible. Requires mikefarah/yq v4.x"
        fi
    fi
    
    # Exit if any tools are missing
    if [[ ${#missing_tools[@]} -gt 0 ]]; then
        log_error "Missing required tools: ${missing_tools[*]}"
        echo ""
        echo "Please install the missing tools:"
        for tool in "${missing_tools[@]}"; do
            case $tool in
                kubectl)
                    echo "  kubectl: https://kubernetes.io/docs/tasks/tools/"
                    ;;
                jq)
                    echo "  jq: brew install jq (macOS) or apt install jq (Linux)"
                    ;;
                yq)
                    echo "  yq: brew install yq (macOS) or https://github.com/mikefarah/yq"
                    ;;
            esac
        done
        exit 2
    fi

    # Check all 4 cluster contexts
    local clusters=("$CLUSTER_SIT" "$CLUSTER_STG" "$CLUSTER_NFT" "$CLUSTER_UAT")
    local cluster_names=("sit" "stg" "nft" "uat")

    for i in "${!clusters[@]}"; do
        if ! kubectl config get-contexts "${clusters[$i]}" &> /dev/null; then
            log_error "Cluster context not found: ${clusters[$i]} (${cluster_names[$i]})"
            exit 2
        fi
        log_verbose "Cluster ${cluster_names[$i]} context valid: ${clusters[$i]}"
    done

    # Check namespace exists in all clusters
    for i in "${!clusters[@]}"; do
        if ! kubectl --context="${clusters[$i]}" get namespace "$NAMESPACE" &> /dev/null; then
            log_error "Namespace '$NAMESPACE' not found in ${cluster_names[$i]} (${clusters[$i]})"
            exit 2
        fi
        log_verbose "Namespace exists in ${cluster_names[$i]}"
    done

    log_success "Prerequisites check passed"
    echo ""
}

kubectl_sit() {
    kubectl --context="$CLUSTER_SIT" -n "$NAMESPACE" "$@"
}

kubectl_stg() {
    kubectl --context="$CLUSTER_STG" -n "$NAMESPACE" "$@"
}

kubectl_nft() {
    kubectl --context="$CLUSTER_NFT" -n "$NAMESPACE" "$@"
}

kubectl_uat() {
    kubectl --context="$CLUSTER_UAT" -n "$NAMESPACE" "$@"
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

get_configmap_data() {
    local context=$1
    local cm_name=$2
    kubectl --context="$context" -n "$NAMESPACE" get configmap "$cm_name" \
        -o jsonpath='{.data}' 2>/dev/null | jq -S '.' 2>/dev/null || echo "{}"
}

get_hpa_spec() {
    local context=$1
    local hpa_name=$2
    kubectl --context="$context" -n "$NAMESPACE" get hpa "$hpa_name" \
        -o jsonpath='{.spec}' 2>/dev/null | jq -S '.' 2>/dev/null || echo "{}"
}

get_secret_data() {
    local context=$1
    local secret_name=$2
    
    # Get the full data map
    kubectl --context="$context" -n "$NAMESPACE" get secret "$secret_name" \
        -o jsonpath='{.data}' 2>/dev/null | jq -S '.' 2>/dev/null || echo "{}"
}

# =============================================================================
# 3-WAY COMPARISON FUNCTIONS (sit = stg = nft)
# =============================================================================

compare_3way_images() {
    local deploy_name=$1
    
    local images_sit=$(get_deployment_images "$CLUSTER_SIT" "$deploy_name")
    local images_stg=$(get_deployment_images "$CLUSTER_STG" "$deploy_name")
    local images_nft=$(get_deployment_images "$CLUSTER_NFT" "$deploy_name")
    
    local has_diff=false
    local missing_clusters=""
    
    # Check for missing deployments
    if [[ -z "$images_sit" ]]; then
        missing_clusters+="sit,"
    fi
    if [[ -z "$images_stg" ]]; then
        missing_clusters+="stg,"
    fi
    if [[ -z "$images_nft" ]]; then
        missing_clusters+="nft,"
    fi
    
    if [[ -n "$missing_clusters" ]]; then
        log_missing "Deployment '$deploy_name' missing in: ${missing_clusters%,}"
        record_result "$deploy_name" "deployment" "${images_sit:-MISSING}" "${images_stg:-MISSING}" "${images_nft:-MISSING}"
        return 1
    fi
    
    # Compare image tags across all 3 clusters
    while IFS= read -r line_sit; do
        local container_name=$(echo "$line_sit" | cut -d'=' -f1)
        local image_sit=$(echo "$line_sit" | cut -d'=' -f2-)
        local image_stg=$(echo "$images_stg" | grep "^${container_name}=" | cut -d'=' -f2-)
        local image_nft=$(echo "$images_nft" | grep "^${container_name}=" | cut -d'=' -f2-)
        
        local tag_sit=$(extract_image_tag "$image_sit")
        local tag_stg=$(extract_image_tag "$image_stg")
        local tag_nft=$(extract_image_tag "$image_nft")
        
        # Record to CSV - show actual tags when diff, "OK" when matching
        if [[ "$tag_sit" != "$tag_stg" || "$tag_stg" != "$tag_nft" ]]; then
            has_diff=true
            record_result "$deploy_name" "deployment:$container_name" "$tag_sit" "$tag_stg" "$tag_nft"
            log_diff "Image mismatch in $deploy_name/$container_name: sit=$tag_sit | stg=$tag_stg | nft=$tag_nft"
            if [[ "$VERBOSE" == true ]]; then
                echo -e "    ${MAGENTA}sit:${NC} $image_sit"
                echo -e "    ${MAGENTA}stg:${NC} $image_stg"
                echo -e "    ${MAGENTA}nft:${NC} $image_nft"
            fi
        else
            record_result "$deploy_name" "deployment:$container_name" "OK" "OK" "OK"
        fi
    done <<< "$images_sit"
    
    if [[ "$has_diff" == true ]]; then
        return 1
    fi
    return 0
}

compare_3way_configmap() {
    local cm_name=$1
    local deploy_name=${2:-$cm_name}
    
    # Get raw data
    local raw_sit=$(get_configmap_data "$CLUSTER_SIT" "$cm_name")
    local raw_stg=$(get_configmap_data "$CLUSTER_STG" "$cm_name")
    local raw_nft=$(get_configmap_data "$CLUSTER_NFT" "$cm_name")
    
    # Apply exclusions
    local data_sit=$(apply_exclusions "$raw_sit")
    local data_stg=$(apply_exclusions "$raw_stg")
    local data_nft=$(apply_exclusions "$raw_nft")
    
    local cm_sit_exists=$(kubectl_sit get configmap "$cm_name" 2>/dev/null)
    local cm_stg_exists=$(kubectl_stg get configmap "$cm_name" 2>/dev/null)
    local cm_nft_exists=$(kubectl_nft get configmap "$cm_name" 2>/dev/null)
    
    local missing_clusters=""
    if [[ -z "$cm_sit_exists" ]]; then
        missing_clusters+="sit,"
    fi
    if [[ -z "$cm_stg_exists" ]]; then
        missing_clusters+="stg,"
    fi
    if [[ -z "$cm_nft_exists" ]]; then
        missing_clusters+="nft,"
    fi
    
    # If all are missing, skip silently
    if [[ -z "$cm_sit_exists" && -z "$cm_stg_exists" && -z "$cm_nft_exists" ]]; then
        log_verbose "ConfigMap '$cm_name' not found in any cluster (skipping)"
        return 0
    fi
    
    # If some are missing, log it and show keys from existing environments
    if [[ -n "$missing_clusters" ]]; then
        log_missing "ConfigMap '$cm_name' missing in: ${missing_clusters%,}"
        
        # Determine output for each environment
        local out_sit="MISSING" out_stg="MISSING" out_nft="MISSING"
        
        # Helper function to extract keys from configmap data (handles embedded YAML)
        extract_cm_keys() {
            local data="$1"
            [[ -z "$data" ]] && return
            
            local keys=$(echo "$data" | yq e 'keys | .[]' - 2>/dev/null)
            local result=""
            while IFS= read -r key; do
                [[ -z "$key" ]] && continue
                local val=$(echo "$data" | yq e ".\"$key\"" - 2>/dev/null)
                [[ "$val" == "null" ]] && val=""
                
                # For .yml/.yaml files, extract nested paths
                if [[ "$key" == *.yml || "$key" == *.yaml ]] && [[ -n "$val" ]]; then
                    local final_val=$(apply_exclusions "$val")
                    local paths=$(echo "$final_val" | yq e '.. | path | join(".")' - 2>/dev/null | grep -v '^$' | sort -u)
                    while IFS= read -r path; do
                        [[ -z "$path" ]] && continue
                        local pval=$(echo "$final_val" | yq e ".$path" - 2>/dev/null)
                        # Skip maps/arrays
                        [[ "$pval" == *$'\n'* ]] && continue
                        [[ -n "$result" ]] && result+="$INNER_SEPARATOR"
                        result+="$path"
                    done <<< "$paths"
                else
                    [[ -n "$result" ]] && result+="$INNER_SEPARATOR"
                    result+="$key"
                fi
            done <<< "$keys"
            echo "$result"
        }
        
        [[ -n "$cm_sit_exists" ]] && out_sit=$(extract_cm_keys "$data_sit")
        [[ -n "$cm_stg_exists" ]] && out_stg=$(extract_cm_keys "$data_stg")
        [[ -n "$cm_nft_exists" ]] && out_nft=$(extract_cm_keys "$data_nft")
        
        record_result "$deploy_name" "configmap" "$out_sit" "$out_stg" "$out_nft"
        return 1
    fi
    
    # Compare data across all 3 clusters
    if [[ "$data_sit" != "$data_stg" || "$data_stg" != "$data_nft" ]]; then
        log_diff "ConfigMap data mismatch: $cm_name"
        
        # Extract unique keys from all three environments
        local keys_sit=$(echo "$data_sit" | yq e 'keys | .[]' - 2>/dev/null)
        local keys_stg=$(echo "$data_stg" | yq e 'keys | .[]' - 2>/dev/null)
        local keys_nft=$(echo "$data_nft" | yq e 'keys | .[]' - 2>/dev/null)
        local all_keys=$(echo -e "${keys_sit}\n${keys_stg}\n${keys_nft}" | sort -u)
        
        # Collect differing keys per environment
        local diff_keys_sit="" diff_keys_stg="" diff_keys_nft=""
        
        while IFS= read -r key; do
            [[ -z "$key" ]] && continue
            local val_sit=$(echo "$data_sit" | yq e ".\"$key\"" - 2>/dev/null)
            local val_stg=$(echo "$data_stg" | yq e ".\"$key\"" - 2>/dev/null)
            local val_nft=$(echo "$data_nft" | yq e ".\"$key\"" - 2>/dev/null)
            
            # null handling
            [[ "$val_sit" == "null" ]] && val_sit=""
            [[ "$val_stg" == "null" ]] && val_stg=""
            [[ "$val_nft" == "null" ]] && val_nft=""

            # Check if key ends with .yml or .yaml (embedded YAML file) -> drill into nested paths
            if [[ "$key" == *.yml || "$key" == *.yaml ]]; then
                # Apply exclusions to the YAML content
                local final_sit=$(apply_exclusions "$val_sit")
                local final_stg=$(apply_exclusions "$val_stg")
                local final_nft=$(apply_exclusions "$val_nft")
                
                if [[ "$final_sit" != "$final_stg" || "$final_stg" != "$final_nft" ]]; then
                    # Get all leaf paths from all three YAML contents
                    local paths_sit=$(echo "$final_sit" | yq e '.. | path | join(".")' - 2>/dev/null | grep -v '^$' | sort -u)
                    local paths_stg=$(echo "$final_stg" | yq e '.. | path | join(".")' - 2>/dev/null | grep -v '^$' | sort -u)
                    local paths_nft=$(echo "$final_nft" | yq e '.. | path | join(".")' - 2>/dev/null | grep -v '^$' | sort -u)
                    local all_paths=$(echo -e "${paths_sit}\n${paths_stg}\n${paths_nft}" | sort -u)
                    
                    while IFS= read -r path; do
                        [[ -z "$path" ]] && continue
                        
                        local yq_path=".$path"
                        local pval_sit=$(echo "$final_sit" | yq e "$yq_path" - 2>/dev/null)
                        local pval_stg=$(echo "$final_stg" | yq e "$yq_path" - 2>/dev/null)
                        local pval_nft=$(echo "$final_nft" | yq e "$yq_path" - 2>/dev/null)
                        
                        # Skip if value is a map/array (not a leaf)
                        [[ "$pval_sit" == *$'\n'* ]] && continue
                        [[ "$pval_stg" == *$'\n'* ]] && continue
                        [[ "$pval_nft" == *$'\n'* ]] && continue
                        
                        # Normalize nulls
                        [[ "$pval_sit" == "null" ]] && pval_sit=""
                        [[ "$pval_stg" == "null" ]] && pval_stg=""
                        [[ "$pval_nft" == "null" ]] && pval_nft=""
                        
                        # Collect differing paths with prefix
                        if [[ "$pval_sit" != "$pval_stg" || "$pval_stg" != "$pval_nft" ]]; then
                            local pfx_sit="~" pfx_stg="~" pfx_nft="~"
                            [[ -z "$pval_sit" ]] && pfx_sit="-"
                            [[ -z "$pval_stg" ]] && pfx_stg="-"
                            [[ -z "$pval_nft" ]] && pfx_nft="-"
                            [[ -z "$pval_stg" && -z "$pval_nft" && -n "$pval_sit" ]] && pfx_sit="+"
                            [[ -z "$pval_sit" && -z "$pval_nft" && -n "$pval_stg" ]] && pfx_stg="+"
                            [[ -z "$pval_sit" && -z "$pval_stg" && -n "$pval_nft" ]] && pfx_nft="+"
                            
                            [[ -n "$diff_keys_sit" ]] && diff_keys_sit+="$INNER_SEPARATOR"
                            [[ -n "$diff_keys_stg" ]] && diff_keys_stg+="$INNER_SEPARATOR"
                            [[ -n "$diff_keys_nft" ]] && diff_keys_nft+="$INNER_SEPARATOR"
                            diff_keys_sit+="${pfx_sit}${path}"
                            diff_keys_stg+="${pfx_stg}${path}"
                            diff_keys_nft+="${pfx_nft}${path}"
                        fi
                    done <<< "$all_paths"
                    
                    if [[ "$VERBOSE" == true ]]; then
                        echo -e "    ${CYAN}Diff in $key (sit vs stg):${NC}"
                        diff <(echo "$final_sit") <(echo "$final_stg") | head -10 | sed 's/^/        /' || true
                    fi
                fi
            else
                # Non-YAML keys: compare as-is with prefix notation
                if [[ "$val_sit" != "$val_stg" || "$val_stg" != "$val_nft" ]]; then
                    local prefix_sit="~" prefix_stg="~" prefix_nft="~"
                    [[ -z "$val_sit" ]] && prefix_sit="-"
                    [[ -z "$val_stg" ]] && prefix_stg="-"
                    [[ -z "$val_nft" ]] && prefix_nft="-"
                    # Mark as + if only this env has the key
                    [[ -z "$val_stg" && -z "$val_nft" && -n "$val_sit" ]] && prefix_sit="+"
                    [[ -z "$val_sit" && -z "$val_nft" && -n "$val_stg" ]] && prefix_stg="+"
                    [[ -z "$val_sit" && -z "$val_stg" && -n "$val_nft" ]] && prefix_nft="+"
                    
                    [[ -n "$diff_keys_sit" ]] && diff_keys_sit+="$INNER_SEPARATOR"
                    [[ -n "$diff_keys_stg" ]] && diff_keys_stg+="$INNER_SEPARATOR"
                    [[ -n "$diff_keys_nft" ]] && diff_keys_nft+="$INNER_SEPARATOR"
                    diff_keys_sit+="${prefix_sit}${key}"
                    diff_keys_stg+="${prefix_stg}${key}"
                    diff_keys_nft+="${prefix_nft}${key}"
                fi
            fi
        done <<< "$all_keys"
        
        record_result "$deploy_name" "configmap" "$diff_keys_sit" "$diff_keys_stg" "$diff_keys_nft"
        if [[ "$VERBOSE" == true ]]; then
            echo -e "    ${CYAN}sit vs stg:${NC}"
            diff <(echo "$data_sit") <(echo "$data_stg") | head -20 | sed 's/^/        /' || true
            echo -e "    ${CYAN}stg vs nft:${NC}"
            diff <(echo "$data_stg") <(echo "$data_nft") | head -20 | sed 's/^/        /' || true
        fi
        return 1
    fi
    
    # Record OK result for non-diff items
    record_result "$deploy_name" "configmap" "OK" "OK" "OK"
    return 0
}

compare_3way_secret() {
    local secret_name=$1
    local deploy_name=${2:-$secret_name}
    
    local data_sit=$(get_secret_data "$CLUSTER_SIT" "$secret_name")
    local data_stg=$(get_secret_data "$CLUSTER_STG" "$secret_name")
    local data_nft=$(get_secret_data "$CLUSTER_NFT" "$secret_name")
    
    local secret_sit_exists=$(kubectl_sit get secret "$secret_name" 2>/dev/null)
    local secret_stg_exists=$(kubectl_stg get secret "$secret_name" 2>/dev/null)
    local secret_nft_exists=$(kubectl_nft get secret "$secret_name" 2>/dev/null)
    
    local missing_clusters=""
    if [[ -z "$secret_sit_exists" ]]; then
        missing_clusters+="sit,"
    fi
    if [[ -z "$secret_stg_exists" ]]; then
        missing_clusters+="stg,"
    fi
    if [[ -z "$secret_nft_exists" ]]; then
        missing_clusters+="nft,"
    fi
    
    # If all are missing, skip silently
    if [[ -z "$secret_sit_exists" && -z "$secret_stg_exists" && -z "$secret_nft_exists" ]]; then
        log_verbose "Secret '$secret_name' not found in any cluster (skipping)"
        return 0
    fi
    
    # If some are missing, log it and show keys from existing environments
    if [[ -n "$missing_clusters" ]]; then
        log_missing "Secret '$secret_name' missing in: ${missing_clusters%,}"
        
        # Determine output for each environment
        local out_sit="MISSING" out_stg="MISSING" out_nft="MISSING"
        
        # Helper function to extract keys from secret data (handles config.secret.yml)
        extract_secret_keys() {
            local data="$1"
            [[ -z "$data" ]] && return
            
            local keys=$(echo "$data" | jq -r 'keys[]' 2>/dev/null)
            local result=""
            while IFS= read -r key; do
                [[ -z "$key" ]] && continue
                local val=$(echo "$data" | jq -r ".\"$key\" // empty" 2>/dev/null)
                
                # For config.secret.yml, decode and extract nested paths
                if [[ "$key" == "config.secret.yml" ]] && [[ -n "$val" ]]; then
                    local decoded=$(echo "$val" | base64 -d 2>/dev/null)
                    local final_val=$(apply_exclusions "$decoded")
                    local paths=$(echo "$final_val" | yq e '.. | path | join(".")' - 2>/dev/null | grep -v '^$' | sort -u)
                    while IFS= read -r path; do
                        [[ -z "$path" ]] && continue
                        local pval=$(echo "$final_val" | yq e ".$path" - 2>/dev/null)
                        # Skip maps/arrays
                        [[ "$pval" == *$'\n'* ]] && continue
                        [[ -n "$result" ]] && result+="$INNER_SEPARATOR"
                        result+="$path"
                    done <<< "$paths"
                else
                    [[ -n "$result" ]] && result+="$INNER_SEPARATOR"
                    result+="$key"
                fi
            done <<< "$keys"
            echo "$result"
        }
        
        [[ -n "$secret_sit_exists" ]] && out_sit=$(extract_secret_keys "$data_sit")
        [[ -n "$secret_stg_exists" ]] && out_stg=$(extract_secret_keys "$data_stg")
        [[ -n "$secret_nft_exists" ]] && out_nft=$(extract_secret_keys "$data_nft")
        
        record_result "$deploy_name" "secret" "$out_sit" "$out_stg" "$out_nft"
        return 1
    fi
    
    # Identify all keys from all environments
    local keys_sit=$(echo "$data_sit" | jq -r 'keys[]' 2>/dev/null)
    local keys_stg=$(echo "$data_stg" | jq -r 'keys[]' 2>/dev/null)
    local keys_nft=$(echo "$data_nft" | jq -r 'keys[]' 2>/dev/null)
    local all_keys=$(echo -e "${keys_sit}\n${keys_stg}\n${keys_nft}" | sort -u)
    
    local has_diff=false
    # Collect all differing paths into comma-separated lists
    local diff_paths_sit="" diff_paths_stg="" diff_paths_nft=""

    while IFS= read -r key; do
        [[ -z "$key" ]] && continue
        
        # Get base64 values
        local val_sit=$(echo "$data_sit" | jq -r ".\"$key\" // empty" 2>/dev/null)
        local val_stg=$(echo "$data_stg" | jq -r ".\"$key\" // empty" 2>/dev/null)
        local val_nft=$(echo "$data_nft" | jq -r ".\"$key\" // empty" 2>/dev/null)
        
        local final_sit="$val_sit"
        local final_stg="$val_stg"
        local final_nft="$val_nft"
        
        # Special handling for config.secret.yml -> DECODE + APPLY EXCLUSIONS + KEY-LEVEL DIFF
        if [[ "$key" == "config.secret.yml" ]]; then
            if [[ -n "$val_sit" ]]; then
                final_sit=$(echo "$val_sit" | base64 -d 2>/dev/null)
                final_sit=$(apply_exclusions "$final_sit")
            fi
            if [[ -n "$val_stg" ]]; then
                final_stg=$(echo "$val_stg" | base64 -d 2>/dev/null)
                final_stg=$(apply_exclusions "$final_stg")
            fi
            if [[ -n "$val_nft" ]]; then
                final_nft=$(echo "$val_nft" | base64 -d 2>/dev/null)
                final_nft=$(apply_exclusions "$final_nft")
            fi
            
            # If there's a difference, drill down to find which keys differ
            if [[ "$final_sit" != "$final_stg" || "$final_stg" != "$final_nft" ]]; then
                has_diff=true
                
                # Get all leaf paths from all three YAML contents
                local paths_sit=$(echo "$final_sit" | yq e '.. | path | join(".")' - 2>/dev/null | grep -v '^$' | sort -u)
                local paths_stg=$(echo "$final_stg" | yq e '.. | path | join(".")' - 2>/dev/null | grep -v '^$' | sort -u)
                local paths_nft=$(echo "$final_nft" | yq e '.. | path | join(".")' - 2>/dev/null | grep -v '^$' | sort -u)
                local all_paths=$(echo -e "${paths_sit}\n${paths_stg}\n${paths_nft}" | sort -u)
                
                while IFS= read -r path; do
                    [[ -z "$path" ]] && continue
                    
                    local yq_path=".$path"
                    local pval_sit=$(echo "$final_sit" | yq e "$yq_path" - 2>/dev/null)
                    local pval_stg=$(echo "$final_stg" | yq e "$yq_path" - 2>/dev/null)
                    local pval_nft=$(echo "$final_nft" | yq e "$yq_path" - 2>/dev/null)
                    
                    # Skip if value is a map/array (not a leaf)
                    [[ "$pval_sit" == *$'\n'* ]] && continue
                    [[ "$pval_stg" == *$'\n'* ]] && continue
                    [[ "$pval_nft" == *$'\n'* ]] && continue
                    
                    # Normalize nulls
                    [[ "$pval_sit" == "null" ]] && pval_sit=""
                    [[ "$pval_stg" == "null" ]] && pval_stg=""
                    [[ "$pval_nft" == "null" ]] && pval_nft=""
                    
                    # Collect differing paths with prefix: + = only here, - = missing here, ~ = differs
                    if [[ "$pval_sit" != "$pval_stg" || "$pval_stg" != "$pval_nft" ]]; then
                        local pfx_sit="~" pfx_stg="~" pfx_nft="~"
                        [[ -z "$pval_sit" ]] && pfx_sit="-"
                        [[ -z "$pval_stg" ]] && pfx_stg="-"
                        [[ -z "$pval_nft" ]] && pfx_nft="-"
                        [[ -z "$pval_stg" && -z "$pval_nft" && -n "$pval_sit" ]] && pfx_sit="+"
                        [[ -z "$pval_sit" && -z "$pval_nft" && -n "$pval_stg" ]] && pfx_stg="+"
                        [[ -z "$pval_sit" && -z "$pval_stg" && -n "$pval_nft" ]] && pfx_nft="+"
                        
                        [[ -n "$diff_paths_sit" ]] && diff_paths_sit+="$INNER_SEPARATOR"
                        [[ -n "$diff_paths_stg" ]] && diff_paths_stg+="$INNER_SEPARATOR"
                        [[ -n "$diff_paths_nft" ]] && diff_paths_nft+="$INNER_SEPARATOR"
                        diff_paths_sit+="${pfx_sit}${path}"
                        diff_paths_stg+="${pfx_stg}${path}"
                        diff_paths_nft+="${pfx_nft}${path}"
                    fi
                done <<< "$all_paths"
                
                if [[ "$VERBOSE" == true ]]; then
                    echo -e "    ${CYAN}Diff in $key (sit vs stg):${NC}"
                    diff <(echo "$final_sit") <(echo "$final_stg") | head -10 | sed 's/^/        /' || true
                fi
            fi
        else
            # Non-config.secret.yml keys: compare as-is
            if [[ "$final_sit" != "$final_stg" || "$final_stg" != "$final_nft" ]]; then
                has_diff=true
                local pfx_sit="~" pfx_stg="~" pfx_nft="~"
                [[ -z "$final_sit" ]] && pfx_sit="-"
                [[ -z "$final_stg" ]] && pfx_stg="-"
                [[ -z "$final_nft" ]] && pfx_nft="-"
                [[ -z "$final_stg" && -z "$final_nft" && -n "$final_sit" ]] && pfx_sit="+"
                [[ -z "$final_sit" && -z "$final_nft" && -n "$final_stg" ]] && pfx_stg="+"
                [[ -z "$final_sit" && -z "$final_stg" && -n "$final_nft" ]] && pfx_nft="+"
                
                [[ -n "$diff_paths_sit" ]] && diff_paths_sit+="$INNER_SEPARATOR"
                [[ -n "$diff_paths_stg" ]] && diff_paths_stg+="$INNER_SEPARATOR"
                [[ -n "$diff_paths_nft" ]] && diff_paths_nft+="$INNER_SEPARATOR"
                diff_paths_sit+="${pfx_sit}${key}"
                diff_paths_stg+="${pfx_stg}${key}"
                diff_paths_nft+="${pfx_nft}${key}"
            fi
        fi
    done <<< "$all_keys"
    
    if [[ "$has_diff" == true ]]; then
        log_diff "Secret data mismatch: $secret_name"
        record_result "$deploy_name" "secret" "$diff_paths_sit" "$diff_paths_stg" "$diff_paths_nft"
        return 1
    fi
    
    # Record OK result for non-diff items
    record_result "$deploy_name" "secret" "OK" "OK" "OK"
    return 0
}

# =============================================================================
# 2-WAY COMPARISON FUNCTION (nft = uat)
# =============================================================================

compare_2way_hpa() {
    local hpa_name=$1
    local deploy_name=${2:-$hpa_name}
    
    local spec_nft=$(get_hpa_spec "$CLUSTER_NFT" "$hpa_name")
    local spec_uat=$(get_hpa_spec "$CLUSTER_UAT" "$hpa_name")
    
    local hpa_nft_exists=$(kubectl_nft get hpa "$hpa_name" 2>/dev/null)
    local hpa_uat_exists=$(kubectl_uat get hpa "$hpa_name" 2>/dev/null)
    
    # If both are missing, skip silently
    if [[ -z "$hpa_nft_exists" && -z "$hpa_uat_exists" ]]; then
        log_verbose "HPA '$hpa_name' not found in nft or uat (skipping)"
        return 0
    fi
    
    # If one is missing, log it
    if [[ -z "$hpa_nft_exists" ]]; then
        log_missing "HPA '$hpa_name' missing in nft"
        record_result "$deploy_name" "hpa" "N/A" "N/A" "MISSING" "exists"
        return 1
    fi
    if [[ -z "$hpa_uat_exists" ]]; then
        log_missing "HPA '$hpa_name' missing in uat"
        record_result "$deploy_name" "hpa" "N/A" "N/A" "exists" "MISSING"
        return 1
    fi
    
    # Compare specs between nft and uat
    if [[ "$spec_nft" != "$spec_uat" ]]; then
        log_diff "HPA spec mismatch: $hpa_name (nft vs uat)"
        
        # Extract key scalar values for simplified output
        local diff_nft="" diff_uat=""
        
        # Check maxReplicas
        local max_nft=$(echo "$spec_nft" | jq -r '.maxReplicas // empty' 2>/dev/null)
        local max_uat=$(echo "$spec_uat" | jq -r '.maxReplicas // empty' 2>/dev/null)
        if [[ "$max_nft" != "$max_uat" ]]; then
            diff_nft+="maxReplicas=$max_nft"
            diff_uat+="maxReplicas=$max_uat"
        fi
        
        # Check minReplicas
        local min_nft=$(echo "$spec_nft" | jq -r '.minReplicas // empty' 2>/dev/null)
        local min_uat=$(echo "$spec_uat" | jq -r '.minReplicas // empty' 2>/dev/null)
        if [[ "$min_nft" != "$min_uat" ]]; then
            [[ -n "$diff_nft" ]] && diff_nft+="; "
            [[ -n "$diff_uat" ]] && diff_uat+="; "
            diff_nft+="minReplicas=$min_nft"
            diff_uat+="minReplicas=$min_uat"
        fi
        
        # Check CPU utilization from metrics array
        local cpu_nft=$(echo "$spec_nft" | jq -r '.metrics[]? | select(.resource.name=="cpu") | .resource.target.averageUtilization // empty' 2>/dev/null)
        local cpu_uat=$(echo "$spec_uat" | jq -r '.metrics[]? | select(.resource.name=="cpu") | .resource.target.averageUtilization // empty' 2>/dev/null)
        if [[ "$cpu_nft" != "$cpu_uat" ]]; then
            [[ -n "$diff_nft" ]] && diff_nft+="; "
            [[ -n "$diff_uat" ]] && diff_uat+="; "
            diff_nft+="cpu=$cpu_nft%"
            diff_uat+="cpu=$cpu_uat%"
        fi
        
        # Check memory utilization from metrics array
        local mem_nft=$(echo "$spec_nft" | jq -r '.metrics[]? | select(.resource.name=="memory") | .resource.target.averageUtilization // empty' 2>/dev/null)
        local mem_uat=$(echo "$spec_uat" | jq -r '.metrics[]? | select(.resource.name=="memory") | .resource.target.averageUtilization // empty' 2>/dev/null)
        if [[ "$mem_nft" != "$mem_uat" ]]; then
            [[ -n "$diff_nft" ]] && diff_nft+="; "
            [[ -n "$diff_uat" ]] && diff_uat+="; "
            diff_nft+="memory=$mem_nft%"
            diff_uat+="memory=$mem_uat%"
        fi
        
        # Check scaleTargetRef.apiVersion (often differs between clusters)
        local api_nft=$(echo "$spec_nft" | jq -r '.scaleTargetRef.apiVersion // empty' 2>/dev/null)
        local api_uat=$(echo "$spec_uat" | jq -r '.scaleTargetRef.apiVersion // empty' 2>/dev/null)
        if [[ "$api_nft" != "$api_uat" ]]; then
            [[ -n "$diff_nft" ]] && diff_nft+="; "
            [[ -n "$diff_uat" ]] && diff_uat+="; "
            diff_nft+="apiVersion=$api_nft"
            diff_uat+="apiVersion=$api_uat"
        fi
        
        # If no specific diffs found, fall back to generic "DIFF"
        [[ -z "$diff_nft" ]] && diff_nft="DIFF"
        [[ -z "$diff_uat" ]] && diff_uat="DIFF"
        
        record_result "$deploy_name" "hpa" "N/A" "N/A" "$diff_nft" "$diff_uat"
        if [[ "$VERBOSE" == true ]]; then
            echo -e "    ${CYAN}nft vs uat:${NC}"
            diff <(echo "$spec_nft") <(echo "$spec_uat") | head -20 | sed 's/^/        /' || true
        fi
        return 1
    fi
    
    # Record OK result for non-diff items
    record_result "$deploy_name" "hpa" "N/A" "N/A" "OK" "OK"
    return 0
}

# =============================================================================
# OUTPUT FORMATTERS
# =============================================================================

output_json() {
    cat <<EOF
{
    "clusters": {
        "sit": "$CLUSTER_SIT",
        "stg": "$CLUSTER_STG",
        "nft": "$CLUSTER_NFT",
        "uat": "$CLUSTER_UAT"
    },
    "namespace": "$NAMESPACE",
    "total_deployments": $TOTAL_DEPLOYMENTS,
    "differences": $DIFF_COUNT,
    "errors": $ERROR_COUNT,
    "missing": $MISSING_COUNT,
    "comparison_rules": {
        "deployment": "sit = stg = nft",
        "configmap": "sit = stg = nft",
        "secret": "sit = stg = nft",
        "hpa": "nft = uat"
    }
}
EOF
}

output_csv() {
    local d="${CSV_DELIMITER:-,}"
    local q="${CSV_QUOTE:-}"
    
    # Build CSV content
    local csv_content=""
    
    # Header
    csv_content+="${q}name${q}${d}${q}resource${q}${d}${q}sit${q}${d}${q}stg${q}${d}${q}nft${q}${d}${q}uat${q}"$'\n'
    
    local sorted_results=$(printf '%s\n' "${TABLE_RESULTS[@]}" | sort -t'|' -k1,1)
    
    while IFS= read -r row; do
        if [[ -z "$row" ]]; then
            continue
        fi
        IFS='|' read -r name resource sit stg nft uat <<< "$row"
        # Decode values: restore pipes
        sit=$(echo "$sit" | sed 's/¦/|/g')
        stg=$(echo "$stg" | sed 's/¦/|/g')
        nft=$(echo "$nft" | sed 's/¦/|/g')
        uat=$(echo "$uat" | sed 's/¦/|/g')
        csv_content+="${q}${name}${q}${d}${q}${resource}${q}${d}${q}${sit}${q}${d}${q}${stg}${q}${d}${q}${nft}${q}${d}${q}${uat}${q}"$'\n'
    done <<< "$sorted_results"
    
    # Output to file or stdout
    if [[ -n "$CSV_OUTPUT_FILE" ]]; then
        echo -n "$csv_content" > "$CSV_OUTPUT_FILE"
        log_info "CSV output written to: $CSV_OUTPUT_FILE"
    else
        echo -n "$csv_content"
    fi
}

print_summary() {
    echo ""
    echo -e "${BOLD}${BLUE}═══════════════════════════════════════════════════════════════${NC}"
    echo -e "${BOLD}${BLUE}  SUMMARY${NC}"
    echo -e "${BOLD}${BLUE}═══════════════════════════════════════════════════════════════${NC}"
    echo ""
    echo -e "  Namespace:          ${CYAN}$NAMESPACE${NC}"
    echo -e "  Clusters:           ${CYAN}sit=${CLUSTER_SIT}, stg=${CLUSTER_STG}, nft=${CLUSTER_NFT}, uat=${CLUSTER_UAT}${NC}"
    echo ""
    echo -e "  ${BOLD}Comparison Rules:${NC}"
    echo -e "    deployment:  ${MAGENTA}sit = stg = nft${NC}"
    echo -e "    configmap:   ${MAGENTA}sit = stg = nft${NC}"
    echo -e "    secret:      ${MAGENTA}sit = stg = nft${NC}"
    echo -e "    hpa:         ${MAGENTA}nft = uat${NC}"
    echo ""
    echo -e "  ${BOLD}Results:${NC}"
    echo -e "    Total Deployments:  $TOTAL_DEPLOYMENTS"
    echo -e "    Differences:        $(if [[ $DIFF_COUNT -gt 0 ]]; then echo -e "${RED}$DIFF_COUNT${NC}"; else echo -e "${GREEN}$DIFF_COUNT${NC}"; fi)"
    echo -e "    Missing Resources:  $(if [[ $MISSING_COUNT -gt 0 ]]; then echo -e "${YELLOW}$MISSING_COUNT${NC}"; else echo "$MISSING_COUNT"; fi)"
    echo -e "    Errors:             $(if [[ $ERROR_COUNT -gt 0 ]]; then echo -e "${RED}$ERROR_COUNT${NC}"; else echo "$ERROR_COUNT"; fi)"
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
    local base_name="${deploy_name%${SUFFIX_DEPLOYMENT}}"
    
    echo ""
    echo -e "${BOLD}━━━ Checking: $deploy_name ━━━${NC}"
    log_verbose "Base name: $base_name"
    
    # Compare deployment images (sit=stg=nft)
    if should_compare "deployment"; then
        echo -e "  ${CYAN}deployment (sit=stg=nft):${NC}"
        if ! compare_3way_images "$deploy_name"; then
            has_diff=true
        else
            log_success "Deployment images match across sit, stg, nft"
        fi
    fi
    
    # Compare ConfigMap (sit=stg=nft)
    if should_compare "configmap"; then
        local cm_name="${base_name}${SUFFIX_CONFIGMAP}"
        echo -e "  ${CYAN}configmap (sit=stg=nft): $cm_name${NC}"
        if ! compare_3way_configmap "$cm_name" "$base_name"; then
            has_diff=true
        else
            log_success "ConfigMap matches across sit, stg, nft (or not present)"
        fi
    fi
    
    # Compare Secret (sit=stg=nft)
    if should_compare "secret"; then
        local secret_name="${base_name}${SUFFIX_SECRET}"
        echo -e "  ${CYAN}secret (sit=stg=nft): $secret_name${NC}"
        if ! compare_3way_secret "$secret_name" "$base_name"; then
            has_diff=true
        else
            log_success "Secret features match across sit, stg, nft (or not present)"
        fi
    fi
    
    # Compare HPA (nft=uat)
    if should_compare "hpa"; then
        local hpa_name="${base_name}${SUFFIX_HPA}"
        echo -e "  ${CYAN}hpa (nft=uat): $hpa_name${NC}"
        if ! compare_2way_hpa "$hpa_name" "$base_name"; then
            has_diff=true
        else
            log_success "HPA matches between nft and uat (or not present)"
        fi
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
    
    # Use SIT cluster as the source for deployment list
    log_info "Fetching deployments from sit cluster..."
    local deployments=$(get_deployments "$CLUSTER_SIT")
    
    if [[ -z "$deployments" ]]; then
        if [[ -n "$DEPLOYMENT" ]]; then
            log_error "Deployment '$DEPLOYMENT' not found in sit cluster"
        else
            log_error "No deployments found in namespace '$NAMESPACE' on sit cluster"
        fi
        exit 2
    fi
    
    TOTAL_DEPLOYMENTS=$(echo "$deployments" | wc -w)
    log_info "Found $TOTAL_DEPLOYMENTS deployment(s) to compare"
    
    # Process each deployment
    for deploy in $deployments; do
        if is_excluded "$deploy"; then
            log_verbose "Skipping excluded deployment: $deploy"
            continue
        fi
        process_deployment "$deploy"
    done
    
    # Output based on format
    if [[ "$OUTPUT_FORMAT" == "json" ]]; then
        output_json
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
