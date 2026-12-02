#!/bin/bash
# utils.sh - Common utilities for DPF cluster management

# Exit on error
set -e
set -o pipefail

# Source environment variables
source "$(dirname "${BASH_SOURCE[0]}")/env.sh"

# -----------------------------------------------------------------------------
# Logging utility
# -----------------------------------------------------------------------------
log() {
    local level=${1:-INFO}
    shift
    local message="$*"
    local timestamp=$(date '+%Y-%m-%d %H:%M:%S')
    local script_name=$(basename "$0")

    # Debugging output

    # Skip empty messages
    if [ -z "$message" ]; then
        echo "DEBUG: log function received an empty message, skipping..." >&2
        return
    fi

    case "$level" in
        "INFO")
            echo -e "\033[0;32m[${timestamp}] [${script_name}] [INFO] ${message}\033[0m"
            ;;
        "WARN")
            echo -e "\033[0;33m[${timestamp}] [${script_name}] [WARN] ${message}\033[0m"
            ;;
        "ERROR")
            echo -e "\033[0;31m[${timestamp}] [${script_name}] [ERROR] ${message}\033[0m" >&2
            ;;
        "DEBUG")
            if [ "${DEBUG:-false}" = "true" ]; then
                echo -e "\033[0;36m[${timestamp}] [${script_name}] [DEBUG] ${message}\033[0m"
            fi
            ;;
        *)
            echo -e "[${timestamp}] [${script_name}] [${level}] ${message}"
            ;;
    esac
}

# -----------------------------------------------------------------------------
# File verification functions
# -----------------------------------------------------------------------------
function verify_files() {
    log "INFO" "Verifying required files..."
    
    if [ ! -f "${OPENSHIFT_PULL_SECRET}" ]; then
        log "ERROR" "${OPENSHIFT_PULL_SECRET} not found"
        exit 1
    fi

    if is_dpf_profile && [ ! -f "${DPF_PULL_SECRET}" ]; then
        log "ERROR" "${DPF_PULL_SECRET} not found"
        exit 1
    fi

    log "INFO" "All required files verified successfully"
}

# -----------------------------------------------------------------------------
# Resource waiting functions
# -----------------------------------------------------------------------------
function wait_for_resource() {
    local namespace=$1
    local resource_type=$2
    local resource_name=$3
    local max_attempts=${4:-30}
    local delay=${5:-5}

    log "INFO" "Waiting for $resource_type/$resource_name in namespace $namespace..."

    for i in $(seq 1 "$max_attempts"); do
        if oc get "$resource_type" -n "$namespace" "$resource_name" &>/dev/null; then
            log "INFO" "$resource_type/$resource_name found in namespace $namespace"
            return 0
        fi
        log "INFO" "Waiting for $resource_type/$resource_name (attempt $i/$max_attempts)..."
        sleep "$delay"
    done

    log "ERROR" "Timed out waiting for $resource_type/$resource_name in namespace $namespace"
    return 1
}

# Print the name of the single DPUDevice whose spec.bmcIp is <ip>. Fails when
# discovery has not created it yet or more than one DPUDevice uses the address.
function zero_trust_dpudevice_name() {
    local bmc_ip="$1"
    local names

    names=$(oc get dpudevices.provisioning.dpu.nvidia.com -n dpf-operator-system -o json | \
        jq -r --arg ip "${bmc_ip}" '.items[] | select(.spec.bmcIp == $ip) | .metadata.name') || return 1
    [ -n "${names}" ] && [ "$(wc -l <<< "${names}")" -eq 1 ] || return 1
    echo "${names}"
}

function zero_trust_dpudevice_exists() {
    zero_trust_dpudevice_name "$1" >/dev/null
}

function wait_for_secret_with_data() {
    local namespace=$1
    local secret_name=$2
    local key=$3
    local max_attempts=${4:-30}
    local delay=${5:-5}

    log "INFO" "Waiting for secret/$secret_name with valid data for key $key in namespace $namespace..."

    # Use retry to check for secret data existence
    retry "$max_attempts" "$delay" bash -c '
        ns="$1"; secret="$2"; key="$3"
        data=$(oc get secret -n "$ns" "$secret" -o jsonpath="{.data.${key}}" 2>/dev/null)
        [ -n "$data" ]
    ' _ "$namespace" "$secret_name" "$key"
}

# DPFHCPProvisioner reached its terminal success state.
dpfhcp_provisioner_is_ready() {
    local namespace="$1"
    local name="$2"
    local phase

    phase=$(oc get dpfhcpprovisioner.provisioning.dpu.hcp.io "${name}" \
        -n "${namespace}" -o jsonpath='{.status.phase}' 2>/dev/null || true)
    [ "${phase}" = "Ready" ]
}

# Wait for the DPFHCPProvisioner that backs the DPU HostedCluster. Outside Zero
# Trust it is not installed, and its absence is not an error.
function wait_for_dpfhcp_provisioner_ready() {
    local get_output
    if ! get_output=$(oc get dpfhcpprovisioner.provisioning.dpu.hcp.io \
        "${HOSTED_CLUSTER_NAME}" \
        -n "${CLUSTERS_NAMESPACE}" -o name 2>&1); then
        if ! grep -Eq 'NotFound|not found|doesn.t have a resource type' <<< "${get_output}"; then
            log [ERROR] "Failed to query DPFHCPProvisioner: ${get_output}"
            return 1
        fi
        if [ "${DPF_DEPLOYMENT_MODE}" = "zero-trust" ]; then
            log [ERROR] "DPFHCPProvisioner ${CLUSTERS_NAMESPACE}/${HOSTED_CLUSTER_NAME} was not found"
            return 1
        fi
        log [INFO] "DPFHCPProvisioner is not configured; skipping its readiness check"
        return 0
    fi

    log [INFO] "Waiting for DPFHCPProvisioner ${CLUSTERS_NAMESPACE}/${HOSTED_CLUSTER_NAME} to become Ready..."
    if ! retry 180 10 dpfhcp_provisioner_is_ready "${CLUSTERS_NAMESPACE}" "${HOSTED_CLUSTER_NAME}"; then
        log [ERROR] "DPFHCPProvisioner ${HOSTED_CLUSTER_NAME} did not become Ready within 30 minutes"
        oc get dpfhcpprovisioner.provisioning.dpu.hcp.io "${HOSTED_CLUSTER_NAME}" \
            -n "${CLUSTERS_NAMESPACE}" -o yaml || true
        oc get dpucluster.provisioning.dpu.nvidia.com "${HOSTED_CLUSTER_NAME}" \
            -n dpf-operator-system -o yaml || true
        return 1
    fi

    oc get dpfhcpprovisioner.provisioning.dpu.hcp.io \
        "${HOSTED_CLUSTER_NAME}" -n "${CLUSTERS_NAMESPACE}"
}

# Management-cluster kubeconfig: use KUBECONFIG from env, or download via aicli when missing.
get_kubeconfig() {
    local kubeconfig_path copy_error=""
    log "INFO" "Getting kubeconfig..."

    kubeconfig_path="${KUBECONFIG:-}"
    if [ -z "${kubeconfig_path}" ]; then
        log "INFO" "KUBECONFIG not set in environment"
        kubeconfig_path="${KUBECONFIG:-}"
    fi

    kubeconfig_path=$(echo "$kubeconfig_path" | sed 's/^[[:space:]]*//;s/[[:space:]]*$//')

    if [ -n "${kubeconfig_path}" ] && [ ! -f "$kubeconfig_path" ]; then
        log "INFO" "Downloading kubeconfig for ${CLUSTER_NAME}"
        (umask 077; aicli download kubeconfig "$CLUSTER_NAME")
        chmod 600 "kubeconfig.${CLUSTER_NAME}" 2>/dev/null || true
        copy_error=$(umask 077; cp "kubeconfig.${CLUSTER_NAME}" "$kubeconfig_path" 2>&1) || true
    elif [ -n "${kubeconfig_path}" ]; then
        log "INFO" "Using existing kubeconfig at: ${kubeconfig_path}"
    fi

    if [ -n "${kubeconfig_path}" ] && [ -f "${kubeconfig_path}" ] && [ -r "${kubeconfig_path}" ]; then
        export KUBECONFIG="${kubeconfig_path}"
        log "INFO" "Using KUBECONFIG: ${KUBECONFIG}"
        return 0
    fi

    log "ERROR" "KUBECONFIG file not found or inaccessible: ${kubeconfig_path}${copy_error:+ (Copy error: ${copy_error})}"
    return 1
}

# Returns 0 on success, 1 if secret missing (skip hosted checks), 2 on error.
ensure_hosted_kubeconfig() {
    if [[ -f "$HOSTED_KUBECONFIG" ]] && [[ -s "$HOSTED_KUBECONFIG" ]]; then
        chmod 600 "$HOSTED_KUBECONFIG"
        return 0
    fi

    log "INFO" "Fetching DPUCluster kubeconfig..."
    local secret_name="${HOSTED_CLUSTER_NAME}-admin-kubeconfig"
    local get_output
    if ! get_output=$(oc get secret -n "${CLUSTERS_NAMESPACE}" "$secret_name" -o name 2>&1); then
        if echo "$get_output" | grep -q "NotFound"; then
            log "WARN" "DPUCluster kubeconfig secret not found"
            return 1
        fi
        log "ERROR" "Failed to query secret ${secret_name}: ${get_output}"
        return 2
    fi

    local tmpfile="${HOSTED_KUBECONFIG}.tmp"
    if ! (umask 077; oc get secret -n "${CLUSTERS_NAMESPACE}" "$secret_name" \
        -o jsonpath='{.data.kubeconfig}' | base64 -d > "$tmpfile"); then
        log "ERROR" "Failed to decode kubeconfig from secret ${secret_name}"
        rm -f "$tmpfile"
        return 2
    fi

    if [[ ! -s "$tmpfile" ]]; then
        log "ERROR" "Decoded kubeconfig from secret ${secret_name} is empty"
        rm -f "$tmpfile"
        return 2
    fi

    mv "$tmpfile" "$HOSTED_KUBECONFIG"
}

_check_hosted_cluster_api_ready() {
    local kubeconfig_path="$1"
    KUBECONFIG="$kubeconfig_path" oc get --raw /readyz >/dev/null 2>&1
}

# Wait until the hosted cluster API accepts requests (kubeconfig file must exist).
wait_for_hosted_cluster_api() {
    local kubeconfig_path="$1"
    local max_attempts="${2:-${VERIFY_MAX_RETRIES:-60}}"
    local delay="${3:-${VERIFY_SLEEP_SECONDS:-30}}"

    if [[ ! -f "$kubeconfig_path" || ! -s "$kubeconfig_path" ]]; then
        log "ERROR" "Hosted cluster kubeconfig not found or empty: ${kubeconfig_path}"
        return 1
    fi

    log "INFO" "Waiting for hosted cluster API to become reachable (${kubeconfig_path})..."
    if retry "$max_attempts" "$delay" --no-dump-on-failure _check_hosted_cluster_api_ready "$kubeconfig_path"; then
        log "INFO" "Hosted cluster API is reachable"
        return 0
    fi

    log "ERROR" "Timed out waiting for hosted cluster API (${kubeconfig_path})"
    return 1
}

function wait_for_pods() {
    local namespace=$1
    local label=$2
    local max_attempts=$3
    local delay=$4

    for i in $(seq 1 "$max_attempts"); do
        # Display pod status (tolerate API timeouts during cluster finalizing)
        oc get pods -n "$namespace" -l "$label" 2>/dev/null || true

        local pod_count
        pod_count=$(oc get pods -n "$namespace" -l "$label" --no-headers 2>/dev/null | wc -l || echo "0")
        pod_count=$(echo "$pod_count" | tr -d '[:space:]')
        [[ -z "$pod_count" ]] && pod_count=0

        if [[ "$pod_count" -eq 0 ]]; then
            log "INFO" "No pods found with label $label yet (attempt $i/$max_attempts)..."
            sleep "$delay"
            continue
        fi

        local ready_pods
        ready_pods=$(oc get pods -n "$namespace" -l "$label" -o jsonpath='{.items[*].status.conditions[?(@.type=="Ready")].status}' 2>/dev/null | grep -o "True" | wc -l || echo "0")
        ready_pods=$(echo "$ready_pods" | tr -d '[:space:]')
        [[ -z "$ready_pods" ]] && ready_pods=0

        if [[ "$ready_pods" -eq "$pod_count" ]]; then
            log "INFO" "All $pod_count $label pods are ready (all containers running)"
            return 0
        fi

        log "INFO" "Waiting for $label pods to be ready: $ready_pods/$pod_count ready (attempt $i/$max_attempts)..."
        sleep "$delay"
    done

    log "ERROR" "$label pods failed to become ready after $max_attempts attempts"
    oc get pods -n "$namespace" -l "$label" || true
    oc describe pod -n "$namespace" -l "$label" || true
    oc get pvc -n "$namespace" || true
    oc get events -n "$namespace" --sort-by='.lastTimestamp' 2>/dev/null | tail -40 || true
    exit 1
}

# -----------------------------------------------------------------------------
# Resource checking functions
# -----------------------------------------------------------------------------
function check_namespace_exists() {
    local namespace=$1
    if oc get namespace "$namespace" &>/dev/null; then
        log [INFO] "Namespace $namespace already exists"
        return 0
    fi
    return 1
}

function check_crd_exists() {
    local crd=$1
    if oc get crd "$crd" &>/dev/null; then
        log [INFO] "CRD $crd already exists"
        return 0
    fi
    return 1
}

function check_secret_exists() {
    local namespace=$1
    local secret=$2
    if oc get secret -n "$namespace" "$secret" &>/dev/null; then
        log [INFO] "Secret $secret already exists in namespace $namespace"
        return 0
    fi
    return 1
}

function check_helm_release_exists() {
    local namespace=$1
    local release_name=$2
    if helm list -n "$namespace" 2>/dev/null | grep -q "^${release_name}[[:space:]].*deployed"; then
        log "INFO" "Helm release $release_name already exists in namespace $namespace"
        return 0
    fi
    return 1
}

function check_resource_exists() {
    local file=$1
    local resource_type=$(grep -m 1 "kind:" "$file" | awk '{print $2}')
    local resource_name=$(grep -m 1 "name:" "$file" | awk '{print $2}')
    local namespace=$(grep -m 1 "namespace:" "$file" | awk '{print $2}')
    
    if [ -n "$namespace" ]; then
        if oc get "$resource_type" -n "$namespace" "$resource_name" &>/dev/null; then
            log "INFO" "$resource_type/$resource_name already exists in namespace $namespace."
            return 0
        fi
    else
        if oc get "$resource_type" "$resource_name" &>/dev/null; then
            log "INFO" "$resource_type/$resource_name already exists."
            return 0
        fi
    fi
    return 1
}

# -----------------------------------------------------------------------------
# OLM operator removal
# -----------------------------------------------------------------------------

# Remove an OLM-managed operator: delete the Subscription, then find and delete
# the associated ClusterServiceVersion. Both steps use soft failure so partial
# cleanup still progresses.
#   Usage: delete_olm_operator <namespace> <subscription-name>
function delete_olm_operator() {
    local namespace=$1
    local subscription_name=$2

    log "INFO" "Removing OLM operator ${subscription_name} from ${namespace}..."

    # Delete the Subscription (stops future updates)
    oc delete subscription -n "${namespace}" "${subscription_name}" --ignore-not-found || {
        log "WARN" "Failed to delete subscription ${subscription_name} in ${namespace}"
    }

    # Find and delete the CSV installed by this subscription
    local csv_name
    csv_name=$(oc get csv -n "${namespace}" \
        -l "operators.coreos.com/${subscription_name}.${namespace}=" \
        -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)

    if [[ -n "${csv_name}" ]]; then
        log "INFO" "Deleting CSV ${csv_name} from ${namespace}..."
        oc delete csv -n "${namespace}" "${csv_name}" --ignore-not-found || {
            log "WARN" "Failed to delete CSV ${csv_name} in ${namespace}"
        }
    else
        log "INFO" "No CSV found for subscription ${subscription_name} in ${namespace}"
    fi
}

# -----------------------------------------------------------------------------
# Manifest application functions
# -----------------------------------------------------------------------------
function apply_manifest() {
    local file=$1
    local apply_always=${2:-false}

    # Skip existence check if apply_always is true
    if [ "$apply_always" != "true" ]; then
        if check_resource_exists "$file"; then
            log "INFO" "Skipping application of $file as it already exists."
            return 0
        fi
    else
        log "INFO" "Applying $file (apply_always=true)..."
    fi
    
    log "INFO" "Applying $file..."
    oc apply -f "$file"
    local exit_code=$?
    if [ $exit_code -ne 0 ]; then
        log "ERROR" "Failed to apply $file (exit code: $exit_code)"
        return $exit_code
    fi
    return 0
}

_dump_oc_section() {
    local title="$1"
    shift
    log "WARN" "--- ${title} ---"
    "$@" 2>&1 || log "WARN" "Failed to collect: ${title}"
}

# Print a snapshot of management + hosted cluster health (best-effort; never fails).
dump_system_status() {
    local reason="${1:-unspecified}"
    local divider="================================================================================"

    log "WARN" "${divider}"
    log "WARN" "SYSTEM STATUS DUMP (${reason})"
    log "WARN" "${divider}"

    (
        set +e

        _dump_oc_section "Management cluster: nodes" oc get nodes -o wide

        _dump_oc_section "Management cluster: cluster operators (non-healthy)" \
            bash -c 'oc get co --no-headers 2>/dev/null | awk '\''$3!="True" || $4!="False" || $5!="False" {print}'\'''

        _dump_oc_section "Management cluster: pending CSRs" \
            bash -c 'oc get csr 2>/dev/null | grep -i pending || echo "(none pending)"'

        _dump_oc_section "Management cluster: BareMetalHosts (all namespaces)" \
            oc get bmh -A -o wide

        _dump_oc_section "Management cluster: machines" \
            oc get machines -n openshift-machine-api

        if [[ -n "${CLUSTERS_NAMESPACE:-}" && -n "${HOSTED_CLUSTER_NAME:-}" ]]; then
            _dump_oc_section "Hosted cluster: HostedCluster / DPFHCPProvisioner" \
                bash -c "oc get hostedcluster -n '${CLUSTERS_NAMESPACE}' '${HOSTED_CLUSTER_NAME}' -o wide 2>/dev/null; oc get dpfhcpprovisioner -n '${CLUSTERS_NAMESPACE}' '${HOSTED_CLUSTER_NAME}' -o wide 2>/dev/null"
        fi

        _dump_oc_section "DPF: DPU / DPUDeployment / DPUService" \
            bash -c 'oc get dpu,dpudeployment,dpuservice -A 2>/dev/null'

        _dump_oc_section "DPF operator pods" \
            oc get pods -n dpf-operator-system -o wide

        _dump_oc_section "Machine API pods" \
            oc get pods -n openshift-machine-api -o wide

        if ensure_hosted_kubeconfig; then
            _dump_oc_section "Hosted cluster: nodes" \
                env KUBECONFIG="$HOSTED_KUBECONFIG" oc get nodes -o wide
            _dump_oc_section "Hosted cluster: cluster operators (non-healthy)" \
                env KUBECONFIG="$HOSTED_KUBECONFIG" bash -c 'oc get co --no-headers 2>/dev/null | awk '\''$3!="True" || $4!="False" || $5!="False" {print}'\'''
            _dump_oc_section "Hosted cluster: OVN-Kubernetes pods" \
                env KUBECONFIG="$HOSTED_KUBECONFIG" oc get pods -n openshift-ovn-kubernetes -o wide
        else
            log "WARN" "Hosted cluster kubeconfig not available for status dump"
        fi
    )

    log "WARN" "${divider}"
    log "WARN" "END SYSTEM STATUS DUMP"
    log "WARN" "${divider}"
}

function retry() {
    local retries=$1
    local delay=$2
    shift 2
    local dump_on_failure=true
    if [[ "${1:-}" == "--no-dump-on-failure" ]]; then
        dump_on_failure=false
        shift
    fi
    local attempt=0

    while (( attempt < retries )); do
        if "$@"; then
            return 0
        fi
        attempt=$(( attempt + 1 ))
        echo "Attempt $attempt failed. Retrying in $delay seconds..."
        sleep "$delay"
    done

    if [[ "$dump_on_failure" == true ]]; then
        dump_system_status "all ${retries} retry attempts failed: $*"
    fi
    echo "All $retries attempts failed."
    return 1
}

# -----------------------------------------------------------------------------
# Helper functions
# -----------------------------------------------------------------------------
# Escape string for safe use in sed replacement
escape_sed_replacement() {
    local str="$1"
    # Escape backslashes first, then ampersands, then forward slashes
    printf '%s' "$str" | sed 's/\\/\\\\/g; s/&/\\&/g; s/\//\\\//g'
}

# -----------------------------------------------------------------------------
# Template processing functions
# -----------------------------------------------------------------------------
function process_template() {
    local template_file=$1
    local output_file=$2
    shift 2
    
    log "INFO" "Processing template: $(basename "$template_file")"
    
    # Validate input file exists
    if [ ! -f "$template_file" ]; then
        log "ERROR" "Template file not found: $template_file"
        return 1
    fi
    
    # Ensure output directory exists
    local output_dir=$(dirname "$output_file")
    if [ ! -d "$output_dir" ]; then
        mkdir -p "$output_dir" || {
            log "ERROR" "Failed to create output directory: $output_dir"
            return 1
        }
    fi
    
    # Copy template to output
    cp "$template_file" "$output_file" || {
        log "ERROR" "Failed to copy $template_file to $output_file"
        return 1
    }
    
    # Apply each substitution
    while [ $# -gt 0 ]; do
        local placeholder=$1
        local value=$2
        # Escape the replacement value for sed
        local escaped_value=$(escape_sed_replacement "$value")
        sed -i "s|${placeholder}|${escaped_value}|g" "$output_file"
        log "DEBUG" "Replaced ${placeholder} with ${value} in $(basename "$output_file")"
        shift 2
    done
    
    log "INFO" "Template processed successfully: $(basename "$output_file")"
}

# -----------------------------------------------------------------------------
# File copying and processing functions
# -----------------------------------------------------------------------------

# Function to update a file with multiple replacements
# Uses pure bash string replacement - handles both single-line and multi-line values
update_file_multi_replace() {
    local source_file=$1
    local target_file=$2
    shift 2
    local pairs=("$@")

    log [INFO] "Updating ${source_file} with multiple replacements..."
        
    # Read the entire source file content
    local content
    content=$(<"${source_file}")
    
    local i=0
    while [ $i -lt ${#pairs[@]} ]; do
        local placeholder="${pairs[$i]}"
        local value="${pairs[$((i+1))]}"
	# check for api keys or secrets e.g. NGC_API_KEY or PULL_SECRET_BASE64, and ensure we don't output their values in log files
	if [[ "${placeholder^^}" == *API_KEY* || "${placeholder^^}" == *SECRET* ]]; then
            log [INFO] "Replacing ${placeholder} with [REDACTED] in ${target_file}"
        else
            log [INFO] "Replacing ${placeholder} with ${value} in ${target_file}"
        fi

        # Use bash parameter expansion for replacement (handles multi-line naturally)
        content="${content//${placeholder}/${value}}"
        
        log [INFO] "Replaced ${placeholder} in ${target_file}"
        i=$((i+2))
    done
    
    # Write the modified content to target file
    printf '%s\n' "${content}" > "${target_file}"
    
    log [INFO] "Updated ${source_file} with all replacements successfully"
}

# Function to check if a file is in an exclusion list
is_file_excluded() {
    local filename=$1
    shift
    local excluded_files=("$@")
    
    for excluded_file in "${excluded_files[@]}"; do
        if [[ "${filename}" == "${excluded_file}" ]]; then
            return 0
        fi
    done
    return 1
}

# Copy manifest files from source to target directory, excluding specified files
# Usage: copy_manifests_with_exclusions SOURCE_DIR TARGET_DIR [EXCLUDED_FILE1 EXCLUDED_FILE2 ...]
copy_manifests_with_exclusions() {
    local source_dir=$1
    local target_dir=$2
    shift 2
    local excluded_files=("$@")
    
    log "INFO" "Copying manifests from $(basename "$source_dir") to $(basename "$target_dir")..."
    
    # Track counts for summary
    
    # Copy all yaml/yml files except excluded ones
    for file in "$source_dir"/*.yaml "$source_dir"/*.yml; do
        # Skip if glob didn't match any files
        [ -f "$file" ] || continue
        
        local filename=$(basename "$file")
        
        if is_file_excluded "$filename" "${excluded_files[@]}"; then
            log "INFO" "Skipping excluded file: ${filename}"
        else
            cp "$file" "$target_dir/" || {
                log "ERROR" "Failed to copy ${filename}"
                return 1
            }
            log "INFO" "Copied manifest: ${filename}"
        fi
    done
    
    log "INFO" "Manifest copy complete"
    return 0
}

# Compare two OpenShift version strings (major.minor only).
# Returns 0 (true) if $1 >= $2, 1 (false) otherwise.
# Usage: ocp_version_gte "4.22.1" "4.22" && echo "yes"
ocp_version_gte() {
    printf '%s\n%s\n' "$2" "$1" | sort -V -C
}

function ensure_ssh_key_in_home() {
    if [ ! -f "${SSH_KEY}" ]; then
        log "ERROR" "SSH public key file not found: ${SSH_KEY}. Set SSH_KEY in .env and place your .pub key there."
        return 1
    fi
    if [[ "${SSH_KEY}" != *.pub ]]; then
        log "ERROR" "SSH_KEY must point to a .pub file, got: ${SSH_KEY}"
        return 1
    fi
}

# -----------------------------------------------------------------------------
# Cleanup functions
# -----------------------------------------------------------------------------
function clean_resources() {
    log "INFO" "Cleaning up resources..."
    
    # Clean up generated files
    rm -rf "$GENERATED_DIR" || true
    rm -f "kubeconfig.$CLUSTER_NAME" || true
    rm -f "$HOSTED_CLUSTER_NAME.kubeconfig" || true
    rm -f "$KUBECONFIG" || true
    
    log "INFO" "Cleanup complete"
}

# -----------------------------------------------------------------------------
# Remote libvirt helpers
# -----------------------------------------------------------------------------
libvirt_uri() {
    if [ -n "${LIBVIRT_HOST:-}" ]; then
        echo "qemu+ssh://${LIBVIRT_HOST}/system"
    else
        echo "qemu:///system"
    fi
}

is_remote_libvirt() {
    [ -n "${LIBVIRT_HOST:-}" ]
}

libvirt_host_cmd() {
    if is_remote_libvirt; then
        ssh "${LIBVIRT_HOST}" -- "$(printf '%q ' "$@")"
    else
        "$@"
    fi
}

# Map uname -m to the value aicli expects for cpu_architecture.
arch_for_aicli() {
    case "$1" in
        aarch64) echo "arm64" ;;
        *)       echo "$1" ;;
    esac
}

# Check whether OPENSHIFT_VERSION denotes a multi-arch release (e.g. "4.22.7-multi").
is_multi_arch_version() {
    [[ "${OPENSHIFT_VERSION}" == *-multi ]]
}

# Return the complementary architecture (aarch64 <-> x86_64).
get_alt_arch() {
    case "$1" in
        aarch64) echo "x86_64" ;;
        x86_64)  echo "aarch64" ;;
        *)       log "ERROR" "Unknown architecture: $1"; return 1 ;;
    esac
}

# Wraps virsh with the correct connection URI (local or remote).
# Callers don't need to know about LIBVIRT_URI.
lvirsh() {
    virsh -c "${LIBVIRT_URI}" "$@"
}

# Wraps virt-install with the correct connection URI.
lvirt_install() {
    virt-install --connect "${LIBVIRT_URI}" "$@"
}

# Run a local script on the libvirt host. Passes env vars as prefix and
# streams the script via stdin when remote, or executes it directly when local.
# Usage: libvirt_host_script "VAR1=val1 VAR2=val2" /path/to/script.sh [args...]
libvirt_host_script() {
    local env_prefix="$1"; shift
    local script="$1"; shift
    if is_remote_libvirt; then
        local escaped_args
        escaped_args=$(printf '%q ' "$@")
        ssh "${LIBVIRT_HOST}" "${env_prefix} bash -s -- ${escaped_args}" < "${script}"
    else
        env ${env_prefix} "${script}" "$@"
    fi
}

# Note: LIBVIRT_URI and ARCH are computed at source time. This relies on
# env.sh being sourced first (which sets LIBVIRT_HOST). If any script
# sources utils.sh before setting LIBVIRT_HOST, the URI will silently
# fall back to local and ARCH to the local machine's architecture.
LIBVIRT_URI=$(libvirt_uri)

if [ -z "${ARCH:-}" ]; then
    ARCH=$(libvirt_host_cmd uname -m)
fi

generate_mac_from_machine_id() {
    local vm_name="$1"

    # Get machine-id from /etc/machine-id
    if [ ! -f "/etc/machine-id" ]; then
        log "ERROR" "Could not find /etc/machine-id file."
        exit 1
    fi

    local machine_id
    read -r machine_id < /etc/machine-id
    local combined="${machine_id}-${vm_name}"
    local hash
    hash=$(printf "%s" "$combined" | sha256sum | cut -c1-10)

    # Use QEMU's standard locally administered MAC prefix (52:54:00)
    local mac="52:54:00:$(echo "$hash" | sed 's/\(..\)\(..\)\(..\).*/\1:\2:\3/')"

    echo "$mac"
}

# If script is executed directly (not sourced), handle commands
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    command=$1
    case $command in
        verify-files)
            verify_files
            ;;
        dump-system-status)
            dump_system_status "${2:-manual}"
            ;;
        *)
            log "ERROR" "Unknown command: $command"
            echo "Available commands: verify-files, dump-system-status [reason]"
            exit 1
            ;;
    esac
fi 
