#!/bin/bash
# post-install.sh - Prepare and apply post-installation manifests to the cluster

# Exit on error and catch pipe failures
set -e
set -o pipefail

# Source common utilities and configuration
source "$(dirname "${BASH_SOURCE[0]}")/utils.sh"
source "$(dirname "${BASH_SOURCE[0]}")/env.sh"
source "$(dirname "${BASH_SOURCE[0]}")/cluster.sh"

# Configuration (POST_INSTALL_* paths and NUM_VFS validated in env.sh)
GENERATED_DIR=${GENERATED_DIR:-"$MANIFESTS_DIR/generated"}
GENERATED_POST_INSTALL_DIR="${GENERATED_DIR}/post-install"
GENERATED_ZT_SERVICE_DIR="${GENERATED_DIR}/zero-trust-services"
ZT_PASSTHROUGH_TEMPLATES="${ZERO_TRUST_POST_INSTALL_DIR}/passthrough"
OBSERVABILITY_DIR="${MANIFESTS_DIR}/observability"

source "$(dirname "${BASH_SOURCE[0]}")/enable-argus.sh"

# BFB Configuration with defaults
BFB_URL=${BFB_URL:-"http://10.8.2.236/bfb/rhcos_4.19.0-ec.4_installer_2025-04-23_07-48-42.bfb"}

# CIDR pool for OVN-Kubernetes VTEPs on the high-speed fabric
VTEP_CIDR=${VTEP_CIDR:-"10.0.120.0/22"}

# Ensure directories exist
mkdir -p "${GENERATED_POST_INSTALL_DIR}"
mkdir -p "${GENERATED_ZT_SERVICE_DIR}"

# List of files that need special processing (excluded from direct copy)
HOST_TRUSTED_SPECIAL_FILES=(
    "hbn-ovn-ipam.yaml"
    "dpu-service-nads.yaml"
    "dpuflavor-1500.yaml"
    "dpuflavor-9000.yaml"
    "dpuflavor.yaml"
    "ovn-configuration.yaml"
    "hbn-configuration.yaml"
    "dpu-node-ipam-controller.yaml"
    "dpudeployment.yaml"
    "nodesriovdevicepluginconfig.yaml"
)

function prepare_zero_trust_provisioning_manifests() {
    log [INFO] "Preparing Zero Trust ${ZT_DPU_NETWORKING} provisioning manifests..."

    local flavor_name=flavor-zt hbn_ovs_config=""
    if [ "${ZT_DPU_NETWORKING}" = "passthrough" ]; then
        flavor_name=flavor-zt-passthrough
    else
        hbn_ovs_config=$(cat <<'EOF'
      _ovs-vsctl set Interface p0 external_ids:hbn_uplink=p0_if
      _ovs-vsctl set Interface p1 external_ids:hbn_uplink=p1_if
      _ovs-vsctl --if-exists del-br br-hbn
      _ovs-vsctl --may-exist add-br br-hbn
      _ovs-vsctl set bridge br-hbn datapath_type=netdev
      _ovs-vsctl set bridge br-hbn fail_mode=secure
EOF
        )
    fi

    update_file_multi_replace \
        "${ZERO_TRUST_POST_INSTALL_DIR}/dpuflavor.yaml" \
        "${GENERATED_POST_INSTALL_DIR}/dpuflavor.yaml" \
        "<DPU_FLAVOR_NAME>" "${flavor_name}" \
        "<HBN_OVS_CONFIG>" "${hbn_ovs_config}" \
        "<NUM_VFS>" "${NUM_VFS}"

    resolve_bfb_versions || return 1
    update_file_multi_replace \
        "${COMMON_POST_INSTALL_DIR}/bfb.yaml" \
        "${GENERATED_POST_INSTALL_DIR}/bfb.yaml" \
        "<BFB_URL>" "${BFB_URL}" \
        "<BFB_ATF_VERSION>" "${BFB_VERSIONS[0]}" \
        "<BFB_BSP_VERSION>" "${BFB_VERSIONS[1]}" \
        "<BFB_DOCA_VERSION>" "${BFB_VERSIONS[2]}" \
        "<BFB_UEFI_VERSION>" "${BFB_VERSIONS[3]}"

    if [ "${ZT_DPU_NETWORKING}" = "passthrough" ]; then
        cp "${ZT_PASSTHROUGH_TEMPLATES}/dpuset.yaml" "${GENERATED_POST_INSTALL_DIR}/dpuset.yaml"
    else
        update_file_multi_replace \
            "${ZERO_TRUST_POST_INSTALL_DIR}/dpudeployment.yaml" \
            "${GENERATED_POST_INSTALL_DIR}/dpudeployment.yaml" \
            "<NODES_MTU>" "${NODES_MTU}"
    fi

    log [INFO] "Zero Trust provisioning manifests prepared successfully"
}

function zero_trust_hbn_loopback_pool() {
    local pool_name="loopback-${CLUSTER_NAME}" pool_cidr
    case "${CLUSTER_NAME}" in
        doca1)  pool_cidr=11.41.0.0/24 ;;
        doca2)  pool_cidr=11.42.0.0/24 ;;
        doca3)  pool_cidr=11.43.0.0/24 ;;
        doca4)  pool_cidr=11.44.0.0/24 ;;
        doca5)  pool_cidr=11.45.0.0/24 ;;
        doca8)  pool_cidr=11.48.0.0/24 ;;
        doca10) pool_cidr=11.40.0.0/24 ;;
        *)
            pool_name=loopback-global
            pool_cidr=11.55.0.0/24
            ;;
    esac
    printf '%s %s\n' "${pool_name}" "${pool_cidr}"
}

function prepare_zero_trust_service_manifests() {
    if [ "${DPF_DEPLOYMENT_MODE}" != "zero-trust" ]; then
        log [ERROR] "Zero Trust service manifests require DPF_DEPLOYMENT_MODE=zero-trust"
        return 1
    fi

    log [INFO] "Preparing Zero Trust DPU service manifests..."

    # Keep Zero Trust service outputs isolated from the trusted post-install set.
    find "${GENERATED_ZT_SERVICE_DIR}" -maxdepth 1 -type f -name "*.yaml" -delete

    cp "${COMMON_POST_INSTALL_DIR}/dpu-services-scc.yaml" "${GENERATED_ZT_SERVICE_DIR}/dpu-services-scc.yaml"

    if [ "${ZT_DPU_NETWORKING}" = "passthrough" ]; then
        cp "${ZT_PASSTHROUGH_TEMPLATES}/dpuserviceinterface.yaml" \
            "${GENERATED_ZT_SERVICE_DIR}/dpuserviceinterface-zero-trust.yaml"
        update_file_multi_replace \
            "${ZT_PASSTHROUGH_TEMPLATES}/dpuservicechain.yaml" \
            "${GENERATED_ZT_SERVICE_DIR}/dpuservicechain-passthrough.yaml" \
            "<NODES_MTU>" "${NODES_MTU}"
        return
    fi

    cp "${ZERO_TRUST_POST_INSTALL_DIR}/dpuserviceinterface.yaml" \
        "${GENERATED_ZT_SERVICE_DIR}/dpuserviceinterface-zero-trust.yaml"
    get_kubeconfig

    local dpu_values=""
    local dpu_entry host bmc_ip device position vlan1 vlan2 autonomous_system
    while IFS= read -r host; do
        position=0
        while IFS= read -r bmc_ip; do
            if ! retry 60 10 --no-dump-on-failure zero_trust_dpudevice_exists "${bmc_ip}" ||
               ! device=$(zero_trust_dpudevice_name "${bmc_ip}"); then
                log [ERROR] "No single DPUDevice found for WORKER_${host} DPU BMC ${bmc_ip}; DPU discovery must create it before the HBN configuration"
                return 1
            fi

            # WORKER_1 -> VLANs 11/21, AS 65101; WORKER_2 -> VLANs 12/22, AS 65201.
            # Additional DPUs of a host keep its VLANs and take the next AS
            # numbers in DPU BMC IP order, since every DPU needs its own BGP AS.
            vlan1=$((10 + host))
            vlan2=$((20 + host))
            autonomous_system=$((65001 + (host * 100) + position))
            position=$((position + 1))

            printf -v dpu_entry \
                '            - hostnamePattern: "%s-%s*"\n              values:\n                vlan1: %d\n                vlan2: %d\n                bgp_autonomous_system: %d' \
                "$(zero_trust_dpu_node_name "${host}")" "${device}" "${vlan1}" "${vlan2}" "${autonomous_system}"
            if [ -n "${dpu_values}" ]; then
                dpu_values+=$'\n'
            fi
            dpu_values+="${dpu_entry}"
            log [INFO] "Adding WORKER_${host} DPU ${device} (BMC ${bmc_ip}) to the Zero Trust HBN configuration"
        done < <(list_zero_trust_host_dpu_bmc_ips "${host}" | sort -V)
    done < <(list_zero_trust_dpu_hosts)

    local hbn_helm_repo_url="${HBN_HELM_REPO_URL:-https://helm.ngc.nvidia.com/nvidia/doca}"
    local hbn_helm_chart_version="${HBN_HELM_CHART_VERSION:-3.4.0}"
    local hbn_image_repo="${HBN_IMAGE_REPO:-nvcr.io/nvidia/doca/doca_hbn}"
    local hbn_image_tag="${HBN_IMAGE_TAG:-3.4.0-doca3.4.0}"
    local loopback_pool_name loopback_pool_cidr
    read -r loopback_pool_name loopback_pool_cidr <<< "$(zero_trust_hbn_loopback_pool)"

    update_file_multi_replace \
        "${ZERO_TRUST_POST_INSTALL_DIR}/dpuserviceipam.yaml" \
        "${GENERATED_ZT_SERVICE_DIR}/dpuserviceipam-zero-trust.yaml" \
        "<HBN_LOOPBACK_POOL_NAME>" "${loopback_pool_name}" \
        "<HBN_LOOPBACK_POOL_CIDR>" "${loopback_pool_cidr}"

    update_file_multi_replace \
        "${ZERO_TRUST_POST_INSTALL_DIR}/dpuservicetemplate.yaml" \
        "${GENERATED_ZT_SERVICE_DIR}/dpuservicetemplate-zero-trust.yaml" \
        "<HBN_HELM_REPO_URL>" "${hbn_helm_repo_url}" \
        "<HBN_HELM_CHART_VERSION>" "${hbn_helm_chart_version}" \
        "<HBN_IMAGE_REPO>" "${hbn_image_repo}" \
        "<HBN_IMAGE_TAG>" "${hbn_image_tag}" \
        "<HBN_LOOPBACK_POOL_NAME>" "${loopback_pool_name}" \
        "<DPU_VALUES>" "${dpu_values}"

    cp "${ZERO_TRUST_POST_INSTALL_DIR}/dpuservicenad.yaml" \
        "${GENERATED_ZT_SERVICE_DIR}/dpuservicenad-zero-trust.yaml"

    log [INFO] "Zero Trust DPU service manifests prepared successfully"
}

function zero_trust_dpudeployment_has_expected_phase() {
    local condition ready_status ready_reason
    condition=$(oc get dpudeployments.svc.dpu.nvidia.com dpudeployment \
        -n dpf-operator-system \
        -o 'jsonpath={.status.conditions[?(@.type=="Ready")].status}{"|"}{.status.conditions[?(@.type=="Ready")].reason}' \
        2>/dev/null || true)
    ready_status="${condition%%|*}"
    ready_reason="${condition#*|}"

    [ "${ready_reason}" = "Pending" ] || [ "${ready_status}" = "True" ]
}

function verify_zero_trust_dpudeployment_created() {
    if ! oc get dpudeployments.svc.dpu.nvidia.com dpudeployment \
        -n dpf-operator-system &>/dev/null; then
        log [ERROR] "Zero Trust DPUDeployment was not created"
        return 1
    fi

    log [INFO] "Waiting for Zero Trust DPUDeployment to reach the expected Pending phase..."
    if ! retry 60 5 zero_trust_dpudeployment_has_expected_phase; then
        log [ERROR] "DPUDeployment did not reach Pending within 5 minutes"
        oc get dpudeployments.svc.dpu.nvidia.com dpudeployment \
            -n dpf-operator-system \
            -o yaml || true
        return 1
    fi

    local ready_status
    ready_status=$(oc get dpudeployments.svc.dpu.nvidia.com dpudeployment \
        -n dpf-operator-system \
        -o 'jsonpath={.status.conditions[?(@.type=="Ready")].status}')
    if [ "${ready_status}" = "True" ]; then
        log [INFO] "Zero Trust DPUDeployment is already Ready (advanced beyond Pending)"
    else
        log [INFO] "Zero Trust DPUDeployment is Pending as expected before DPU service configuration"
    fi
    oc get dpudeployments.svc.dpu.nvidia.com dpudeployment \
        -n dpf-operator-system
}

# wait_for_dpfhcp_provisioner_ready() lives in utils.sh, shared with the tenant flow.

function apply_zero_trust_provisioning_manifests() {
    local flavor_manifest="${GENERATED_POST_INSTALL_DIR}/dpuflavor.yaml"
    local bfb_manifest="${GENERATED_POST_INSTALL_DIR}/bfb.yaml"
    local provisioning_manifest="${GENERATED_POST_INSTALL_DIR}/dpudeployment.yaml"
    if [ "${ZT_DPU_NETWORKING}" = "passthrough" ]; then
        provisioning_manifest="${GENERATED_POST_INSTALL_DIR}/dpuset.yaml"
    fi

    for manifest in "${flavor_manifest}" "${bfb_manifest}" "${provisioning_manifest}"; do
        if [ ! -f "${manifest}" ]; then
            log [ERROR] "Zero Trust provisioning manifest not found: ${manifest}"
            return 1
        fi
    done

    log [INFO] "Applying Zero Trust DPUFlavor..."
    retry 5 30 apply_manifest "${flavor_manifest}" true

    log [INFO] "Applying Zero Trust BFB..."
    retry 5 30 apply_manifest "${bfb_manifest}" true

    log [INFO] "Waiting for Zero Trust BFB bf-bundle to become Ready..."
    if ! retry 60 10 bash -c \
        'test "$(oc get bfb bf-bundle -n dpf-operator-system -o jsonpath="{.status.phase}" 2>/dev/null)" = Ready'; then
        log [ERROR] "BFB bf-bundle did not become Ready within 10 minutes"
        return 1
    fi

    log [INFO] "Applying ${provisioning_manifest##*/}..."
    apply_manifest "${provisioning_manifest}" true
    if [ "${ZT_DPU_NETWORKING}" = "hbn" ]; then
        verify_zero_trust_dpudeployment_created
    fi
    wait_for_dpfhcp_provisioner_ready

    log [INFO] "Zero Trust DPU provisioning resources applied successfully"
}

function wait_for_zero_trust_service_reconciliation() {
    log [INFO] "Waiting for Zero Trust DPUService applications to reconcile..."
    retry 120 10 oc wait \
        --for=condition=ApplicationsReconciled \
        --timeout=10s \
        --namespace dpf-operator-system \
        dpuservices.svc.dpu.nvidia.com --all

    log [INFO] "Waiting for Zero Trust DPUServiceIPAM resources to reconcile..."
    retry 120 10 oc wait \
        --for=condition=DPUIPAMObjectReconciled \
        --timeout=10s \
        --namespace dpf-operator-system \
        dpuserviceipams.svc.dpu.nvidia.com --all

    log [INFO] "Waiting for Zero Trust DPUServiceInterface resources to reconcile..."
    retry 120 10 oc wait \
        --for=condition=ServiceInterfaceSetReconciled \
        --timeout=10s \
        --namespace dpf-operator-system \
        dpuserviceinterfaces.svc.dpu.nvidia.com --all

    log [INFO] "Waiting for Zero Trust DPUServiceChain resources to reconcile..."
    retry 120 10 oc wait \
        --for=condition=ServiceChainSetReconciled \
        --timeout=10s \
        --namespace dpf-operator-system \
        dpuservicechains.svc.dpu.nvidia.com --all

    oc get dpuservices.svc.dpu.nvidia.com -n dpf-operator-system
    oc get dpuserviceipams.svc.dpu.nvidia.com -n dpf-operator-system
    oc get dpuserviceinterfaces.svc.dpu.nvidia.com -n dpf-operator-system
    oc get dpuservicechains.svc.dpu.nvidia.com -n dpf-operator-system
}

function apply_zero_trust_hosted_cluster_authorization() {
    local rbac_manifest="${GENERATED_ZT_SERVICE_DIR}/dpu-services-scc.yaml"

    if ! ensure_hosted_kubeconfig; then
        log [ERROR] "Hosted-cluster kubeconfig is required for Zero Trust authorization"
        return 1
    fi
    wait_for_hosted_cluster_api "${HOSTED_KUBECONFIG}" 60 10 || return 1

    if [ ! -f "${rbac_manifest}" ]; then
        log [ERROR] "Zero Trust hosted-cluster RBAC manifest not found: ${rbac_manifest}"
        return 1
    fi

    log [INFO] "Applying authorization to the hosted DPU cluster..."
    retry 5 30 oc --kubeconfig="${HOSTED_KUBECONFIG}" apply -f "${rbac_manifest}"

    oc --kubeconfig="${HOSTED_KUBECONFIG}" get clusterrolebinding \
        dpf-system-scc-privileged
}

function print_zero_trust_dpu_provisioning_instructions() {
    local dpu_node dpu_node_names
    local dpu_nodes=()

    if ! dpu_node_names=$(oc get dpunodes.provisioning.dpu.nvidia.com \
        -n dpf-operator-system \
        -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}'); then
        log [WARN] "Unable to read DPUNode names for the reboot Job instructions"
        dpu_node_names=""
    fi

    while IFS= read -r dpu_node; do
        [ -n "${dpu_node}" ] || continue
        dpu_nodes+=("${dpu_node}")
    done <<< "${dpu_node_names}"

    echo ""
    echo "================================================================================"
    echo "DPU provisioning is running with scripted DPUNode reboot handling"
    echo "================================================================================"
    echo "Monitor progress:"
    echo "  oc get dpu -A -w"
    echo ""
    echo "Monitor the reboot Jobs created when a DPU reaches Rebooting:"
    if [ "${#dpu_nodes[@]}" -gt 0 ]; then
        for dpu_node in "${dpu_nodes[@]}"; do
            printf '  oc -n dpf-operator-system logs -f job/%s-script-job\n' "${dpu_node}"
        done
    else
        echo "  oc -n dpf-operator-system get jobs -w"
    fi
    echo "The reboot Job resets or power-cycles the matching physical host BMC with ipmitool."
    echo "================================================================================"
}

function apply_zero_trust_service_manifests() {
    if [ "${DPF_DEPLOYMENT_MODE}" != "zero-trust" ]; then
        log [ERROR] "Zero Trust DPU services require DPF_DEPLOYMENT_MODE=zero-trust"
        return 1
    fi

    get_kubeconfig

    local manifests
    if [ "${ZT_DPU_NETWORKING}" = "passthrough" ]; then
        manifests=(
            "${GENERATED_ZT_SERVICE_DIR}/dpuserviceinterface-zero-trust.yaml"
            "${GENERATED_ZT_SERVICE_DIR}/dpuservicechain-passthrough.yaml"
        )
    else
        manifests=(
            "${GENERATED_ZT_SERVICE_DIR}/dpuservicetemplate-zero-trust.yaml"
            "${GENERATED_ZT_SERVICE_DIR}/dpuserviceinterface-zero-trust.yaml"
            "${GENERATED_ZT_SERVICE_DIR}/dpuservicenad-zero-trust.yaml"
            "${GENERATED_ZT_SERVICE_DIR}/dpuserviceipam-zero-trust.yaml"
        )
    fi
    local manifest
    for manifest in "${manifests[@]}"; do
        if [ ! -f "${manifest}" ]; then
            log [ERROR] "Zero Trust service manifest not found: ${manifest}"
            return 1
        fi
        log [INFO] "Applying Zero Trust service manifest: $(basename "${manifest}")"
        retry 5 30 apply_manifest "${manifest}" true
    done

    if [ "${ZT_DPU_NETWORKING}" = "hbn" ]; then
        wait_for_zero_trust_service_reconciliation
    fi
    apply_zero_trust_hosted_cluster_authorization
    if [ "${ZT_DPU_NETWORKING}" = "passthrough" ]; then
        log [INFO] "Waiting for the Zero Trust passthrough chain..."
        retry 120 10 oc wait --for=condition=Ready --timeout=10s -n dpf-operator-system \
            dpuservicechain.svc.dpu.nvidia.com/zt-passthrough
    fi
    log [INFO] "Zero Trust DPU services and authorization completed successfully"
    print_zero_trust_dpu_provisioning_instructions
}

function update_zero_trust_hbn_configuration() {
    if [ "${DPF_DEPLOYMENT_MODE}" != "zero-trust" ]; then
        log [ERROR] "Zero Trust HBN configuration requires DPF_DEPLOYMENT_MODE=zero-trust"
        return 1
    fi
    if [ "${ZT_DPU_NETWORKING}" = "passthrough" ]; then
        return 0
    fi

    get_kubeconfig

    local ipam_manifest="${GENERATED_ZT_SERVICE_DIR}/dpuserviceipam-zero-trust.yaml"
    retry 5 30 apply_manifest "${ipam_manifest}" true || return 1
    local manifest="${GENERATED_ZT_SERVICE_DIR}/dpuservicetemplate-zero-trust.yaml"
    log [INFO] "Applying Zero Trust HBN configuration"
    retry 5 30 apply_manifest "${manifest}" true

    local per_dpu_values host bmc_ip device pattern
    per_dpu_values=$(oc get dpuserviceconfiguration.svc.dpu.nvidia.com hbn \
        -n dpf-operator-system \
        -o jsonpath='{.spec.serviceConfiguration.helmChart.values.configuration.perDPUValuesYAML}')
    while IFS= read -r host; do
        while IFS= read -r bmc_ip; do
            device=$(zero_trust_dpudevice_name "${bmc_ip}") || device="unknown"
            pattern="$(zero_trust_dpu_node_name "${host}")-${device}*"
            if ! grep -Fq "hostnamePattern: \"${pattern}\"" <<< "${per_dpu_values}"; then
                log [ERROR] "Applied HBN configuration is missing WORKER_${host} DPU BMC ${bmc_ip} (${pattern})"
                return 1
            fi
        done < <(list_zero_trust_host_dpu_bmc_ips "${host}")
    done < <(list_zero_trust_dpu_hosts)

    log [INFO] "Zero Trust HBN per-DPU configuration applied successfully"
}

# DPF compares the BFB's UEFI and BSP versions with the DPU firmware in Zero Trust,
# and its DOCA version with DPUServiceTemplate constraints. The DPU's DOCA and ATF/UEFI
# firmware come from the BlueField OCP layer (the DOCA layer), so take the versions
# from the layer's labels.
# Sets BFB_VERSIONS=(atf bsp doca uefi).
function resolve_bfb_versions() {
    BFB_VERSIONS=(4.15.0-4-g419fbf393 4.15.0.13998 3.4.1 4.15.0-19-g37c6f5adb2)

    # Without BLUEFIELD_OCP_IMAGE the provisioner looks the layer up itself; same precedence as its ignition.
    local image=${BLUEFIELD_OCP_IMAGE:-}
    if [ -z "${image}" ]; then
        image=$(oc get dpfhcpprovisioner "${HOSTED_CLUSTER_NAME}" -n "${CLUSTERS_NAMESPACE}" -o json 2>/dev/null |
            jq -r '.spec.machineOSURL // .status.blueFieldOCPLayerImage // empty' || true)
    fi

    local -a registry_flags=()
    if [ -f "${OPENSHIFT_PULL_SECRET:-}" ]; then
        registry_flags=(--registry-config="${OPENSHIFT_PULL_SECRET}")
    fi
    local labels
    if [ -n "${image}" ] &&
        labels=$(oc image info "${registry_flags[@]}" --filter-by-os=linux/arm64 "${image}" -o json |
            jq -er '.config.config.Labels // {}
                | [."NVIDIA.ATF.version", ."NVIDIA.BSP.version", ."NVIDIA.DOCA.version", ."NVIDIA.UEFI.version"]
                | select(all(type == "string" and length > 0)) | @tsv'); then
        IFS=$'\t' read -r -a BFB_VERSIONS <<< "${labels}"
        log "INFO" "BFB versions from ${image} labels: atf=${BFB_VERSIONS[0]} bsp=${BFB_VERSIONS[1]} doca=${BFB_VERSIONS[2]} uefi=${BFB_VERSIONS[3]}"
    elif [ "${DPF_DEPLOYMENT_MODE}" = "zero-trust" ]; then
        log "ERROR" "Zero Trust needs the NVIDIA.{ATF,BSP,DOCA,UEFI}.version labels of the BlueField OCP layer (${image:-not set and not resolved by the DPFHCPProvisioner}) to set the BFB versions"
        return 1
    else
        log "WARN" "Cannot read NVIDIA.*.version labels of the BlueField OCP layer (${image:-not set and not resolved by the DPFHCPProvisioner}); using default BFB versions"
    fi
}

# Function to update BFB manifest
function update_bfb_manifest() {
    log [INFO] "Updating BFB manifest..."
    resolve_bfb_versions || return 1
    # Update the manifest with custom values using update_file_multi_replace
    update_file_multi_replace \
        "${COMMON_POST_INSTALL_DIR}/bfb.yaml" \
        "${GENERATED_POST_INSTALL_DIR}/bfb.yaml" \
        "<BFB_URL>" "\"${BFB_URL}\"" \
        "<BFB_ATF_VERSION>" "${BFB_VERSIONS[0]}" \
        "<BFB_BSP_VERSION>" "${BFB_VERSIONS[1]}" \
        "<BFB_DOCA_VERSION>" "${BFB_VERSIONS[2]}" \
        "<BFB_UEFI_VERSION>" "${BFB_VERSIONS[3]}"
    log [INFO] "BFB manifest updated successfully"
}

# Function to update HBN OVN manifests
function update_hbn_ovn_manifests() {
    log [INFO] "Updating HBN OVN manifests..."

    # DPU_HOST_CIDR must be set by user
    if [ -z "${DPU_HOST_CIDR}" ]; then
        log [ERROR] "DPU_HOST_CIDR environment variable is not set. Please set it to the DPU nodes subnet (e.g., 10.6.135.0/24)"
        return 1
    fi
    # Update hbn-ovn-ipam.yaml
    update_file_multi_replace \
        "${HOST_TRUSTED_POST_INSTALL_DIR}/hbn-ovn-ipam.yaml" \
        "${GENERATED_POST_INSTALL_DIR}/hbn-ovn-ipam.yaml" \
        "<VTEP_CIDR>" \
        "${VTEP_CIDR}"

    # Update ovn-configuration.yaml for DPUDeployment
    if [ -f "${HOST_TRUSTED_POST_INSTALL_DIR}/ovn-configuration.yaml" ]; then
        # OVN-Kubernetes uses 100 bytes of overhead for Geneve encapsulation.
        local ovn_mtu=$((NODES_MTU - 100))

        log "INFO" "ovn-configuration will be set with MTU:$ovn_mtu"
        update_file_multi_replace \
            "${HOST_TRUSTED_POST_INSTALL_DIR}/ovn-configuration.yaml" \
            "${GENERATED_POST_INSTALL_DIR}/ovn-configuration.yaml" \
            "<VTEP_CIDR>" "${VTEP_CIDR}" \
            "<HOST_CLUSTER_API>" "${HOST_CLUSTER_API}" \
            "<DPU_HOST_CIDR>" "${DPU_HOST_CIDR}" \
            "<NODES_MTU>" "${ovn_mtu}"
    fi

    # Update hbn-configuration.yaml
    if [ -f "${HOST_TRUSTED_POST_INSTALL_DIR}/hbn-configuration.yaml" ]; then
        update_file_multi_replace \
            "${HOST_TRUSTED_POST_INSTALL_DIR}/hbn-configuration.yaml" \
            "${GENERATED_POST_INSTALL_DIR}/hbn-configuration.yaml"
    fi

    log [INFO] "HBN OVN manifests updated successfully"
}

# Function to update VF configuration
function update_vf_configuration() {
    log [INFO] "Updating VF configuration in manifests..."

    # Calculate VF range upper bound
    local vf_range_upper=$((NUM_VFS - 1))

    if [ "$NODES_MTU" == "1500" ]; then
        mtu_source_file="dpuflavor-1500.yaml"
    else
        mtu_source_file="dpuflavor-9000.yaml"
    fi

    log "INFO" "Creating unified dpuflavor.yaml from $mtu_source_file for MTU $NODES_MTU"

    # Copy and process the appropriate source file as dpuflavor.yaml
    update_file_multi_replace \
        "${HOST_TRUSTED_POST_INSTALL_DIR}/$mtu_source_file" \
        "${GENERATED_POST_INSTALL_DIR}/dpuflavor.yaml" \
        "<NUM_VFS>" "${NUM_VFS}"


    log [INFO] "VF configuration updated successfully"
}

# Function to update service template versions
function generate_dpuservicetemplate_overrides() {
    local major_minor
    major_minor=$(echo "${DPF_VERSION#v}" | cut -d. -f1-2)

    local overrides
    overrides=$(jq -n -f "$(dirname "${BASH_SOURCE[0]}")/dpuservicetemplate-overrides.jq" \
        --arg major_minor "${major_minor}" \
        --arg ovn_chart_url "${OVN_CHART_URL:-}" \
        --arg ovn_chart_version "${OVN_CHART_VERSION:-}" \
        --arg hbn_helm_repo_url "${HBN_HELM_REPO_URL:-}" \
        --arg hbn_helm_chart_version "${HBN_HELM_CHART_VERSION:-}" \
        --arg hbn_image_repo "${HBN_IMAGE_REPO:-}" \
        --arg hbn_image_tag "${HBN_IMAGE_TAG:-}" \
        --arg dts_helm_repo_url "${DTS_HELM_REPO_URL:-}" \
        --arg dts_helm_chart_version "${DTS_HELM_CHART_VERSION:-}" \
        --arg dts_image "${DTS_IMAGE:-}")

    if [[ "${overrides}" == "null" ]]; then
        log [INFO] "No DPUServiceTemplate overrides to apply"
        return
    fi

    log [INFO] "Creating DPUServiceTemplate overrides configmap in namespace ${DPF_HCP_PROVISIONER_OPERATOR_NAMESPACE}"
    oc create configmap dpuservicetemplate-overrides \
        -n "${DPF_HCP_PROVISIONER_OPERATOR_NAMESPACE}" \
        --from-literal=overrides.json="${overrides}" \
        --dry-run=client -o yaml | oc apply -f -
}

function update_ipam_controller() {
    # Update IPAM controller manifest (skip for OCP >= 4.22 where Hypershift handles node CIDR allocation natively)
    if ocp_version_gte "${OPENSHIFT_VERSION}" "4.22"; then
        log [INFO] "OCP ${OPENSHIFT_VERSION} >= 4.22: skipping dpu-node-ipam-controller (node CIDR allocation handled by Hypershift)"
    elif [ -f "${HOST_TRUSTED_POST_INSTALL_DIR}/dpu-node-ipam-controller.yaml" ]; then
        update_file_multi_replace \
            "${HOST_TRUSTED_POST_INSTALL_DIR}/dpu-node-ipam-controller.yaml" \
            "${GENERATED_POST_INSTALL_DIR}/dpu-node-ipam-controller.yaml" \
            "<HOSTED_CONTROL_PLANE_NAMESPACE>" "${HOSTED_CONTROL_PLANE_NAMESPACE}" \
            "<HOSTED_CLUSTER_NAME>" "${HOSTED_CLUSTER_NAME}"
        log [INFO] "Updated dpu-node-ipam-controller.yaml with namespace and cluster name"
    fi
}



function update_dpu_service_nad() {
   local svc_file="dpu-service-nads.yaml"

   if [ -f "${HOST_TRUSTED_POST_INSTALL_DIR}/${svc_file}" ]; then
       update_file_multi_replace \
         "${HOST_TRUSTED_POST_INSTALL_DIR}/${svc_file}" \
         "${GENERATED_POST_INSTALL_DIR}/${svc_file}" \
         "<SVC_MTU>" "${NODES_MTU}"
   fi

   log [INFO] "Updated ${svc_file} with MTU: ${NODES_MTU}"
}

function update_nodesriov_device_plugin_config() {
    local src_dp_config="${HOST_TRUSTED_POST_INSTALL_DIR}/nodesriovdevicepluginconfig.yaml"
    if [ ! -f "${src_dp_config}" ]; then
        log [ERROR] "nodesriovdevicepluginconfig.yaml not found in ${HOST_TRUSTED_POST_INSTALL_DIR}"
        return 1
    fi
    local dst_dp_config="${GENERATED_POST_INSTALL_DIR}/nodesriovdevicepluginconfig.yaml"
    local vf_range_end=$((NUM_VFS - 1))
    # PF0 VF0 is in no pool and VF1 is the management pool; regular PF0 VFs start at 2.
    local pf0_regular_start=2
    local kata_sriov_pool=""
    if [ "${KATA_ENABLED}" = "true" ]; then
        if ! [[ "${KATA_NUM_VFS}" =~ ^[1-9][0-9]*$ ]]; then
            log [ERROR] "KATA_NUM_VFS must be a positive integer when KATA_ENABLED=true"
            return 1
        fi
        if [ $((pf0_regular_start + KATA_NUM_VFS)) -ge "${NUM_VFS}" ]; then
            log [ERROR] "KATA_NUM_VFS (${KATA_NUM_VFS}) must be less than NUM_VFS - ${pf0_regular_start} ($((NUM_VFS - pf0_regular_start)))"
            return 1
        fi
        # Low PF0 indices: Argus introspects PF0 VFs only and scans them in index order.
        local kata_vf_start=${pf0_regular_start}
        local kata_vf_end=$((pf0_regular_start + KATA_NUM_VFS - 1))
        pf0_regular_start=$((kata_vf_end + 1))
        log [INFO] "KATA_ENABLED=true: kata pool ${KATA_SRIOV_DP_CONFIG_NAME} PF0 VFs ${kata_vf_start}-${kata_vf_end}, PF0 regular VFs ${pf0_regular_start}-${vf_range_end}"
        # Template already has the list-item indent before <KATA_SRIOV_POOL>.
        kata_sriov_pool="- name: ${KATA_SRIOV_DP_CONFIG_NAME}
      type: vf
      ranges:
        - pfIndex: 0
          start: ${kata_vf_start}
          end: ${kata_vf_end}"
    else
        log [INFO] "KATA_ENABLED=${KATA_ENABLED:-false}: skipping kata VF pool (PF0 and PF1 use their full regular ranges)"
    fi
    update_file_multi_replace \
        "${src_dp_config}" \
        "${dst_dp_config}" \
        "<SRIOV_DP_CONFIG_NAME>" "${SRIOV_DP_CONFIG_NAME}" \
        "<SRIOV_DP_CONFIG_CR_NAME>" "${SRIOV_DP_CONFIG_CR_NAME}" \
        "<SRIOV_DP_MGMT_POOL_NAME>" "${SRIOV_DP_MGMT_POOL_NAME}" \
        "<PF0_REGULAR_VF_START>" "${pf0_regular_start}" \
        "<NUM_VFS_END>" "${vf_range_end}" \
        "<KATA_SRIOV_POOL>" "${kata_sriov_pool}"
}

# Function to prepare post-installation manifests
function prepare_post_installation() {
    log [INFO] "Starting post-installation manifest preparation..."

    rm -rf "${GENERATED_POST_INSTALL_DIR}"
    mkdir -p "${GENERATED_POST_INSTALL_DIR}"

    if [ "${DPF_DEPLOYMENT_MODE}" = "zero-trust" ]; then
        prepare_zero_trust_provisioning_manifests
        prepare_zero_trust_service_manifests
        log [INFO] "Post-installation manifest preparation completed successfully"
        return 0
    fi

    # Update manifests with custom values
    update_bfb_manifest
    update_hbn_ovn_manifests
    update_vf_configuration
    update_ipam_controller
    update_dpu_service_nad
    if [ "${GENERATE_DPUSERVICETEMPLATE_OVERRIDES}" = "true" ]; then
        generate_dpuservicetemplate_overrides
    else
        log [INFO] "Skipping DPUServiceTemplate overrides (GENERATE_DPUSERVICETEMPLATE_OVERRIDES=${GENERATE_DPUSERVICETEMPLATE_OVERRIDES:-false})"
    fi

    if [ "${ARGUS_ENABLED}" = "true" ]; then
        render_argus_manifests
    fi

    # Process DPUDeployment template
    if [ -f "${HOST_TRUSTED_POST_INSTALL_DIR}/dpudeployment.yaml" ]; then
        update_file_multi_replace \
            "${HOST_TRUSTED_POST_INSTALL_DIR}/dpudeployment.yaml" \
            "${GENERATED_POST_INSTALL_DIR}/dpudeployment.yaml" \
            "<SRIOV_DP_CONFIG_CR_NAME>" "${SRIOV_DP_CONFIG_CR_NAME}"
    fi

    # Process NodeSRIOVDevicePluginConfig template
    update_nodesriov_device_plugin_config

    # Copy remaining manifests using utility function (exclude special files)
    copy_manifests_with_exclusions \
        "${COMMON_POST_INSTALL_DIR}" \
        "${GENERATED_POST_INSTALL_DIR}" \
        "bfb.yaml"
    copy_manifests_with_exclusions \
        "${HOST_TRUSTED_POST_INSTALL_DIR}" \
        "${GENERATED_POST_INSTALL_DIR}" \
        "${HOST_TRUSTED_SPECIAL_FILES[@]}"

    log [INFO] "Post-installation manifest preparation completed successfully"
}

# Function to apply post-installation manifests
function apply_post_installation() {
    log [INFO] "Starting post-installation manifest application..."

    # Check if generated post-installation directory exists
    if [ ! -d "${GENERATED_POST_INSTALL_DIR}" ]; then
        log [ERROR] "Generated post-installation directory not found: ${GENERATED_POST_INSTALL_DIR}"
        log [ERROR] "Please run prepare-dpu-files first"
        exit 1
    fi

    # Get kubeconfig
    get_kubeconfig

    # Wait for DPF provisioning webhook to be ready before applying manifests
    log [INFO] "Waiting for DPF provisioning webhook service to be ready..."
    local webhook_ready=false
    local max_attempts=120
    local attempt=0

    while [ $attempt -lt $max_attempts ] && [ "$webhook_ready" = "false" ]; do
        attempt=$((attempt + 1))

        # Check if webhook endpoints are available
        if oc get endpoints -n dpf-operator-system dpf-provisioning-webhook-service -o jsonpath='{.subsets[*].addresses[*].ip}' 2>/dev/null | grep -q .; then
            log [INFO] "DPF provisioning webhook service is ready"
            webhook_ready=true
        else
            if [ $attempt -eq 1 ]; then
                log [INFO] "Waiting for webhook endpoints to be available..."
            fi
            sleep 5
        fi
    done

    if [ "$webhook_ready" = "false" ]; then
        log [ERROR] "DPF provisioning webhook service not ready after $max_attempts attempts"
        log [ERROR] "This may cause failures when applying DPU manifests that require webhook validation"
        # Check if we should fail or continue based on environment variable
        if [ "${STRICT_WEBHOOK_CHECK:-true}" = "true" ]; then
            return 1
        else
            log [WARN] "STRICT_WEBHOOK_CHECK is disabled, proceeding anyway..."
        fi
    fi

    if [ "${DPF_DEPLOYMENT_MODE}" = "zero-trust" ]; then
        apply_zero_trust_provisioning_manifests
        apply_zero_trust_service_manifests
        log [INFO] "Post-installation manifest application completed successfully"
        return 0
    fi

    local hosted_kcfg_rc=0
    ensure_hosted_kubeconfig || hosted_kcfg_rc=$?
    if [[ "$hosted_kcfg_rc" -eq 0 ]]; then
        wait_for_hosted_cluster_api "$HOSTED_KUBECONFIG" || return 1
    elif [[ "$hosted_kcfg_rc" -eq 2 ]]; then
        return 1
    fi

    # Apply each YAML file in the generated post-installation directory
    for file in "${GENERATED_POST_INSTALL_DIR}"/*.yaml; do
        if [ -f "$file" ]; then
            local filename=$(basename "$file")
            # Skip dpudeployment.yaml as it will be applied last
            if [[ "${filename}" != "dpudeployment.yaml" ]]; then
                # Special handling for SCC - must be applied to hosted cluster
                if [[ "${filename}" == "dpu-services-scc.yaml" ]]; then
                    if ! ensure_hosted_kubeconfig; then
                        log [ERROR] "Hosted cluster kubeconfig required to apply ${filename}"
                        return 1
                    fi
                    log [INFO] "Applying SCC to hosted cluster: ${filename}"
                    local saved_kubeconfig="${KUBECONFIG}"
                    export KUBECONFIG="${HOSTED_KUBECONFIG}"
                    retry 5 30  apply_manifest "$file" "true"
                    export KUBECONFIG="${saved_kubeconfig}"
                else
                    log [INFO] "Applying post-installation manifest: ${filename}"
                    retry 5 30  apply_manifest "$file" "true"
                fi
            fi
        fi
    done

    # Apply dpudeployment.yaml last if it exists, with apply_always=true
    if [ -f "${GENERATED_POST_INSTALL_DIR}/dpudeployment.yaml" ]; then
        log [INFO] "Applying dpudeployment.yaml (last manifest)..."
        apply_manifest "${GENERATED_POST_INSTALL_DIR}/dpudeployment.yaml" "true"
        if [ "${ARGUS_ENABLED}" = "true" ]; then
            log [INFO] "Adding Argus to DPUDeployment..."
            patch_argus_service
        fi
        wait_for_dpfhcp_provisioner_ready
    else
        log [WARN] "dpudeployment.yaml not found in ${GENERATED_POST_INSTALL_DIR}"
    fi

    log [INFO] "Post-installation manifest application completed successfully"
}

function apply_observability() {
    log [INFO] "Starting observability manifest application..."

    if [ ! -d "${OBSERVABILITY_DIR}" ]; then
        log [ERROR] "Observability directory not found: ${OBSERVABILITY_DIR}"
        exit 1
    fi

    get_kubeconfig

    log [INFO] "Applying observability operator subscriptions..."
    retry 5 30 apply_manifest "${OBSERVABILITY_DIR}/operators" "true"

    log [INFO] "Waiting for Grafana Operator CSV to reach Succeeded..."
    local attempts=0
    local phase=""
    while [ $attempts -lt 60 ]; do
        phase=$(oc -n openshift-operators get csv \
            -l operators.coreos.com/grafana-operator.openshift-operators= \
            -o jsonpath='{.items[0].status.phase}' 2>/dev/null || true)
        if [ "$phase" = "Succeeded" ]; then
            break
        fi
        attempts=$((attempts+1))
        sleep 10
    done
    if [ "$phase" != "Succeeded" ]; then
        log [ERROR] "Grafana Operator CSV did not reach Succeeded after 10 minutes (last phase: '${phase}')"
        return 1
    fi
    log [INFO] "Grafana Operator CSV is Succeeded"

    log [INFO] "Applying DPF metrics manifests..."
    retry 5 30 apply_manifest "${OBSERVABILITY_DIR}/dpf-metrics" "true"

    # Works around a UWM prometheus-operator namespace-cache race where newly
    # applied PodMonitors in dpf-operator-system aren't rendered into the
    # Prometheus scrape config until the operator is kicked. See WA-005.
    log [INFO] "Restarting UWM prometheus-operator to refresh PodMonitor cache..."
    oc -n openshift-user-workload-monitoring rollout restart deploy/prometheus-operator || true
    oc -n openshift-user-workload-monitoring rollout status deploy/prometheus-operator --timeout=120s || true

    log [INFO] "Applying Grafana manifests..."
    retry 5 30 apply_manifest "${OBSERVABILITY_DIR}/grafana" "true"

    # Native OpenShift console dashboards (Observe -> Dashboards). These are
    # ConfigMaps in openshift-config-managed labeled console.openshift.io/dashboard;
    # they render against platform Thanos/UWM with no Grafana dependency.
    if [ -d "${OBSERVABILITY_DIR}/console-dashboards" ]; then
        log [INFO] "Applying OpenShift console dashboards..."
        retry 5 30 apply_manifest "${OBSERVABILITY_DIR}/console-dashboards" "true"
    fi

    # Loki and Fluent Bit are applied with Argus itself (enable-argus.sh); only
    # the Grafana resources depend on the operator installed above.
    if [ "${ARGUS_ENABLED}" = "true" ]; then
        log [INFO] "Applying Argus Grafana datasource and dashboard..."
        retry 5 30 apply_manifest "${OBSERVABILITY_DIR}/argus" "true"
    fi

    log [INFO] "Observability manifest application completed successfully"
}

# =============================================================================
# Undeploy functions (reverse of deploy, for reset-to-base-cluster)
# =============================================================================

function undeploy_dpu_services() {
    log "INFO" "Removing DPU services..."

    get_kubeconfig

    if [ -f "${GENERATED_POST_INSTALL_DIR}/dpuset.yaml" ]; then
        log "INFO" "Deleting the Zero Trust passthrough DPUSet..."
        oc delete -f "${GENERATED_POST_INSTALL_DIR}/dpuset.yaml" --ignore-not-found --timeout=600s || return 1
    fi

    # Delete ZT-specific resources if the directory exists
    if [ -d "${GENERATED_ZT_SERVICE_DIR}" ]; then
        log "INFO" "Deleting zero-trust service manifests..."
        oc delete -f "${GENERATED_ZT_SERVICE_DIR}/" --ignore-not-found --timeout=120s || {
            log "WARN" "Failed to delete some zero-trust service resources"
        }
    fi

    # Delete DPUDeployment first (triggers DPU de-provisioning)
    log "INFO" "Deleting DPUDeployment resources..."
    if oc get dpudeployment -n dpf-operator-system &>/dev/null 2>&1; then
        oc delete dpudeployment --all -n dpf-operator-system --ignore-not-found --timeout=600s || {
            log "WARN" "Failed to delete DPUDeployment resources"
        }

        # Wait for DPUs to be removed
        log "INFO" "Waiting for DPU resources to be deleted..."
        oc wait --for=delete dpu -A --all --timeout=600s 2>/dev/null || {
            log "WARN" "Timeout waiting for DPU deletion (some may not exist)"
        }
    else
        log "INFO" "No DPUDeployment resources found"
    fi

    # Delete SCC from hosted cluster (if kubeconfig is available)
    local scc_file="${GENERATED_POST_INSTALL_DIR}/dpu-services-scc.yaml"
    if [ -f "${scc_file}" ]; then
        if ensure_hosted_kubeconfig 2>/dev/null; then
            log "INFO" "Deleting SCC from hosted cluster..."
            local saved_kubeconfig="${KUBECONFIG}"
            export KUBECONFIG="${HOSTED_KUBECONFIG}"
            oc delete -f "${scc_file}" --ignore-not-found || {
                log "WARN" "Failed to delete SCC from hosted cluster"
            }
            export KUBECONFIG="${saved_kubeconfig}"
        else
            log "INFO" "Hosted cluster kubeconfig not available; skipping SCC cleanup"
        fi
    fi

    # Delete remaining generated post-install manifests
    if [ -d "${GENERATED_POST_INSTALL_DIR}" ]; then
        for file in "${GENERATED_POST_INSTALL_DIR}"/*.yaml; do
            if [ -f "$file" ]; then
                local filename
                filename=$(basename "$file")
                # Skip SCC (handled above with hosted kubeconfig) and already-deleted dpudeployment
                if [[ "${filename}" != "dpu-services-scc.yaml" && "${filename}" != "dpudeployment.yaml" && "${filename}" != "dpuset.yaml" ]]; then
                    log "INFO" "Deleting resources from ${filename}..."
                    oc delete -f "$file" --ignore-not-found --timeout=60s || {
                        log "WARN" "Failed to delete resources from ${filename}"
                    }
                fi
            fi
        done
    fi

    # Clean generated post-install directory
    if [ -d "${GENERATED_POST_INSTALL_DIR}" ]; then
        log "INFO" "Cleaning generated post-install directory..."
        rm -rf "${GENERATED_POST_INSTALL_DIR}"
    fi
    if [ -d "${GENERATED_ZT_SERVICE_DIR}" ]; then
        rm -rf "${GENERATED_ZT_SERVICE_DIR}"
    fi

    log "INFO" "DPU services removal complete"
}

function undeploy_observability() {
    log "INFO" "Removing observability stack..."

    get_kubeconfig

    # Delete Argus Grafana resources (if present)
    if [ -d "${OBSERVABILITY_DIR}/argus" ]; then
        log "INFO" "Deleting Argus Grafana resources..."
        oc delete -f "${OBSERVABILITY_DIR}/argus/" --ignore-not-found || {
            log "WARN" "Failed to delete Argus Grafana resources"
        }
    fi

    # Delete OpenShift console dashboards
    if [ -d "${OBSERVABILITY_DIR}/console-dashboards" ]; then
        log "INFO" "Deleting OpenShift console dashboards..."
        oc delete -f "${OBSERVABILITY_DIR}/console-dashboards/" --ignore-not-found || {
            log "WARN" "Failed to delete console dashboards"
        }
    fi

    # Delete Grafana CRs, dashboards, datasource, RBAC
    if [ -d "${OBSERVABILITY_DIR}/grafana" ]; then
        log "INFO" "Deleting Grafana resources..."
        oc delete -f "${OBSERVABILITY_DIR}/grafana/" --ignore-not-found || {
            log "WARN" "Failed to delete Grafana resources"
        }
    fi

    # Delete DPF metrics (PodMonitors, kube-state-metrics, RBAC)
    if [ -d "${OBSERVABILITY_DIR}/dpf-metrics" ]; then
        log "INFO" "Deleting DPF metrics resources..."
        oc delete -f "${OBSERVABILITY_DIR}/dpf-metrics/" --ignore-not-found || {
            log "WARN" "Failed to delete DPF metrics resources"
        }
    fi

    # Remove Grafana operator
    log "INFO" "Removing Grafana operator..."
    delete_olm_operator "openshift-operators" "grafana-operator"

    log "INFO" "Observability stack removal complete"
}

function redeploy() {
    log [INFO] "Redeploying DPU..."
    prepare_post_installation

    get_kubeconfig

    log [INFO] "Deleting existing manifests..."
    if [ "${DPF_DEPLOYMENT_MODE}" = "zero-trust" ] && [ "${ZT_DPU_NETWORKING}" = "passthrough" ]; then
        oc delete -f "${GENERATED_POST_INSTALL_DIR}/dpuset.yaml" --ignore-not-found --timeout=600s || return 1
    else
        oc delete -f "${GENERATED_POST_INSTALL_DIR}/dpudeployment.yaml" || true
    fi
    oc delete -f "${GENERATED_POST_INSTALL_DIR}/bfb.yaml" || true

    # wait till all dpu are removed
    if ! retry 60 5 oc wait --for=delete dpu -A --all; then
        log [ERROR] "Failed to wait for DPU deletion"
        return 1
    fi

    oc delete -f "${GENERATED_POST_INSTALL_DIR}/dpuflavor.yaml" || true

    apply_post_installation

}

# If script is executed directly (not sourced), run the appropriate function
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    if [ $# -lt 1 ]; then
        log [ERROR] "Usage: $0 <prepare|apply|prepare-zt-services|apply-zt-services|update-zt-hbn-config|print-zt-provisioning-instructions|redeploy|observability|generate-overrides>"
        exit 1
    fi

    case "$1" in
        prepare)
            prepare_post_installation
            ;;
        apply)
            apply_post_installation
            ;;
        prepare-zt-services)
            prepare_zero_trust_service_manifests
            ;;
        apply-zt-services)
            apply_zero_trust_service_manifests
            ;;
        update-zt-hbn-config)
            update_zero_trust_hbn_configuration
            ;;
        print-zt-provisioning-instructions)
            get_kubeconfig
            print_zero_trust_dpu_provisioning_instructions
            ;;
        redeploy)
            redeploy
            ;;
        observability)
            apply_observability
            ;;
        generate-overrides)
            generate_dpuservicetemplate_overrides
            ;;
        undeploy-dpu-services)
            undeploy_dpu_services
            ;;
        undeploy-observability)
            undeploy_observability
            ;;
        *)
            log [ERROR] "Unknown command: $1"
            log [ERROR] "Available commands: prepare, apply, prepare-zt-services, apply-zt-services, update-zt-hbn-config, print-zt-provisioning-instructions, redeploy, observability, generate-overrides, undeploy-dpu-services, undeploy-observability"
            exit 1
            ;;
    esac
fi
