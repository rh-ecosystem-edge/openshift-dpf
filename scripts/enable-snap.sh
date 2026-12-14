#!/bin/bash
# enable-snap.sh - DOCA SNAP storage for Zero Trust DPF deployments.
#
# SNAP is the one DPU service that cannot simply be added to a running Zero
# Trust deployment: the DPUFlavor is immutable and SNAP changes it (extra
# hugepages and PCI/VirtioFS firmware emulation). This script owns everything
# SNAP-specific and exposes it as an Argus-style command:
#
#   enable-snap.sh prepare   Render the SNAP manifests (post-install.sh also calls this)
#   enable-snap.sh apply     Apply the SNAP CRs and the host-side Helm releases
#   enable-snap.sh verify    Run the SNAP verification checks
#   enable-snap.sh enable    prepare + apply + verify, refusing a stale DPUFlavor
#   enable-snap.sh disable   Uninstall the host-side Helm releases
#
# Enabling SNAP on a cluster provisioned without it requires `make redeploy-dpu`
# first: the flavor is immutable, so the DPU has to be reprovisioned with the
# SNAP flavor. `enable` detects that case and refuses instead of applying a
# stack that cannot start.
#
# The provisioning fragments under manifests/post-installation/zero-trust/snap/
# fragments are read by the callers that render the DPUFlavor, HBN and
# DPUDeployment templates, so those templates no longer embed SNAP YAML in
# shell quoting.

set -e
set -o pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "${SCRIPT_DIR}/utils.sh"
source "${SCRIPT_DIR}/tools.sh"
source "${SCRIPT_DIR}/validate-env.sh"

GENERATED_ZT_SERVICE_DIR="${GENERATED_ZT_SERVICE_DIR:-"${GENERATED_DIR}/zero-trust-services"}"
SNAP_MANIFEST_DIR="${ZERO_TRUST_POST_INSTALL_DIR}/snap"
SNAP_FRAGMENTS_DIR="${SNAP_MANIFEST_DIR}/fragments"

# The SNAP host-side charts, the credential secret and the SNAP CRs all live in
# the DPF operator namespace; the manifests hard-code it.
SNAP_NAMESPACE="dpf-operator-system"

snap_enabled() {
    [ "${SNAP_ENABLED:-false}" = "true" ]
}

# Print a manifest fragment from SNAP_FRAGMENTS_DIR, indented for the
# placeholder it replaces. The files are stored unindented so they stay
# readable, and only ${NODES_MTU} is expanded inside them.
snap_fragment() {
    local fragment="$1" indent="${2:-0}" path text

    path="${SNAP_FRAGMENTS_DIR}/${fragment}"
    if [ ! -f "${path}" ]; then
        log [ERROR] "SNAP fragment not found: ${path}"
        return 1
    fi

    text=$(envsubst '${NODES_MTU}' < "${path}") || return 1
    if [ "${indent}" -gt 0 ]; then
        text=$(printf '%s\n' "${text}" | sed -e "s/^/$(printf '%*s' "${indent}" '')/")
    fi
    printf '%s' "${text}"
}

# Fragments consumed by post-install.sh when it renders the DPUFlavor, HBN and
# DPUDeployment templates. Sets SNAP_* globals; callers use them as placeholder
# replacements.
# shellcheck disable=SC2034  # consumed by the caller that renders the templates
snap_provisioning_fragments() {
    SNAP_DPU_HUGEPAGES="${DPU_HUGEPAGES_2MI}"
    SNAP_NVCONFIG_PARAMS=$(snap_fragment dpuflavor-nvconfig.yaml 8) || return 1
    SNAP_BF_CONF_EXTRA=$(snap_fragment dpuflavor-bfconf.conf 8) || return 1
    SNAP_SERVICES=$(snap_fragment dpudeployment-services.yaml 4) || return 1
    SNAP_SERVICE_CHAINS=$(snap_fragment dpudeployment-servicechains.yaml 6) || return 1
    SNAP_HBN_INTERFACE=$(snap_fragment hbn-access-port.yaml 18) || return 1
    SNAP_HBN_NETWORK_INTERFACE=$(snap_fragment hbn-network-interface.yaml 2) || return 1
}

# The SNAP manifests applied after the common Zero Trust service manifests.
snap_service_manifests() {
    printf '%s\n' \
        "${GENERATED_ZT_SERVICE_DIR}/dpuservicenad-storage.yaml" \
        "${GENERATED_ZT_SERVICE_DIR}/dpuserviceipam-storage.yaml" \
        "${GENERATED_ZT_SERVICE_DIR}/dpu-storage-vendor.yaml" \
        "${GENERATED_ZT_SERVICE_DIR}/dpu-storage-policy.yaml" \
        "${GENERATED_ZT_SERVICE_DIR}/doca-snap-dpuservicetemplate.yaml" \
        "${GENERATED_ZT_SERVICE_DIR}/doca-snap-dpuserviceconfiguration.yaml" \
        "${GENERATED_ZT_SERVICE_DIR}/snap-node-driver-dpuservicetemplate.yaml" \
        "${GENERATED_ZT_SERVICE_DIR}/snap-node-driver-dpuserviceconfiguration.yaml" \
        "${GENERATED_ZT_SERVICE_DIR}/fs-storage-dpu-plugin-dpuservicetemplate.yaml" \
        "${GENERATED_ZT_SERVICE_DIR}/fs-storage-dpu-plugin-dpuserviceconfiguration.yaml" \
        "${GENERATED_ZT_SERVICE_DIR}/nfs-csi-controller-dpu-dpuservicetemplate.yaml" \
        "${GENERATED_ZT_SERVICE_DIR}/nfs-csi-controller-dpu-dpuserviceconfiguration.yaml"
}

# Render the SNAP DPU service manifests into the Zero Trust service dir.
snap_prepare_service_manifests() {
    if [ ! -d "${SNAP_MANIFEST_DIR}" ]; then
        log [ERROR] "SNAP manifest directory not found: ${SNAP_MANIFEST_DIR}"
        return 1
    fi
    mkdir -p "${GENERATED_ZT_SERVICE_DIR}"

    local manifest
    local snap_hugepages="$(( SNAP_HUGEPAGES_2MI * 2 ))Mi"
    for manifest in "${SNAP_MANIFEST_DIR}"/*.yaml; do
        [ -f "${manifest}" ] || continue
        update_file_multi_replace \
            "${manifest}" \
            "${GENERATED_ZT_SERVICE_DIR}/$(basename "${manifest}")" \
            "<SNAP_HUGEPAGES>" "${snap_hugepages}" \
            "<SNAP_NGC_IMAGE_URL>" "${SNAP_NGC_IMAGE_URL}" \
            "<SNAP_IMAGE_TAG>" "${SNAP_IMAGE_TAG}" \
            "<SNAP_HELM_REPO_URL>" "${SNAP_HELM_REPO_URL}" \
            "<SNAP_HELM_CHART_VERSION>" "${SNAP_HELM_CHART_VERSION}" \
            "<SNAP_NFS_CSI_CHART_REPO>" "${SNAP_NFS_CSI_CHART_REPO}" \
            "<SNAP_NFS_CSI_CHART_VERSION>" "${SNAP_NFS_CSI_CHART_VERSION}" \
            "<SNAP_NFS_CSI_SECRET_NAME>" "${SNAP_NFS_CSI_SECRET_NAME}" \
            "<SNAP_DPU_CLUSTER_NAME>" "${SNAP_DPU_CLUSTER_NAME}" \
            "<SNAP_DPU_CLUSTER_NAMESPACE>" "${SNAP_DPU_CLUSTER_NAMESPACE}" \
            "<SNAP_NFS_SERVER_IP>" "${SNAP_NFS_SERVER_IP}" \
            "<SNAP_NFS_EXPORT>" "${SNAP_NFS_EXPORT}" \
            "<SNAP_STORAGE_SUBNET>" "${SNAP_STORAGE_SUBNET}" \
            "<SNAP_STORAGE_GATEWAY>" "${SNAP_STORAGE_GATEWAY}"
    done

    log [INFO] "Prepared SNAP storage service manifests in ${GENERATED_ZT_SERVICE_DIR}"
}

# In Zero Trust the host cluster is the cluster running the DPF operator.
snap_deploy_host_controller() {
    ensure_helm_installed
    get_kubeconfig

    local chart_ref
    if [[ "${SNAP_HELM_REPO_URL}" == oci://* ]]; then
        chart_ref="${SNAP_HELM_REPO_URL}/dpf-storage"
    else
        if ! helm repo add nvidia-doca "${SNAP_HELM_REPO_URL}" --force-update >/dev/null 2>&1 ||
           ! helm repo update nvidia-doca >/dev/null 2>&1; then
            log [ERROR] "Failed to configure Helm repository ${SNAP_HELM_REPO_URL}"
            return 1
        fi
        chart_ref="nvidia-doca/dpf-storage"
    fi

    local -a version_args=()
    if [ -n "${SNAP_HELM_CHART_VERSION}" ]; then
        version_args=(--version "${SNAP_HELM_CHART_VERSION}")
    fi

    log [INFO] "Installing snap-host-controller on the host cluster (chart ${chart_ref})..."
    if ! helm upgrade --install snap-host-controller "${chart_ref}" \
        "${version_args[@]}" \
        --namespace "${SNAP_NAMESPACE}" \
        --disable-openapi-validation \
        --values "${HELM_CHARTS_DIR}/snap-host-controller-values.yaml" \
        --wait; then
        log [ERROR] "Failed to install snap-host-controller"
        return 1
    fi

    log [INFO] "snap-host-controller installed successfully"
}

snap_wait_for_nfs_csi_credentials() {
    log [INFO] "Waiting for NFS CSI credential secret ${SNAP_NFS_CSI_SECRET_NAME}..."
    if ! retry 60 10 oc get secret "${SNAP_NFS_CSI_SECRET_NAME}" \
        -n "${SNAP_NAMESPACE}" >/dev/null 2>&1; then
        log [ERROR] "Secret ${SNAP_NFS_CSI_SECRET_NAME} was not created by the DPUServiceCredentialRequest"
        return 1
    fi
}

# The NFS CSI controller runs on the host cluster and talks to the DPU cluster
# with the token created by the DPUServiceCredentialRequest.
snap_deploy_nfs_csi_controller() {
    ensure_helm_installed
    get_kubeconfig

    log [INFO] "Installing nfs-csi-controller on the host cluster..."
    local -a version_args=()
    if [ -n "${SNAP_NFS_CSI_CHART_VERSION}" ]; then
        version_args=(--version "${SNAP_NFS_CSI_CHART_VERSION}")
    fi
    if ! helm upgrade --install nfs-csi-controller \
        "${SNAP_NFS_CSI_CHART_REPO}/nfs-csi-controller" \
        "${version_args[@]}" \
        --namespace "${SNAP_NAMESPACE}" \
        --set host.enabled=true \
        --set "host.config.dpuClusterSecret=${SNAP_NFS_CSI_SECRET_NAME}" \
        --wait; then
        log [ERROR] "Failed to install nfs-csi-controller"
        return 1
    fi

    log [INFO] "nfs-csi-controller installed successfully"
}

# Apply the host-side prerequisites for SNAP: credentials, the SNAP host
# controller and the NFS CSI controller. Must run before the DPU-side services.
snap_apply_host_stack() {
    local credential_manifest="${GENERATED_ZT_SERVICE_DIR}/dpuservicecredentialrequest-nfs-csi.yaml"
    if [ ! -f "${credential_manifest}" ]; then
        log [ERROR] "SNAP credential request manifest not found: ${credential_manifest}"
        return 1
    fi

    log [INFO] "Applying SNAP NFS CSI credential request..."
    retry 5 30 apply_manifest "${credential_manifest}" true || return 1

    snap_wait_for_nfs_csi_credentials || return 1
    snap_deploy_host_controller || return 1
    snap_deploy_nfs_csi_controller || return 1
}

# The host-side resources are Helm-owned, so deleting the CRs leaves them behind
# (and they keep reconciling against deleted objects). Uninstall the SNAP host
# controller first, then the NFS CSI controller, which owns the storage class and
# may still hold volume finalizers.
snap_undeploy_host_stack() {
    if ! snap_enabled; then
        log [INFO] "SNAP_ENABLED is not true; skipping SNAP host-side cleanup"
        return 0
    fi

    get_kubeconfig
    local release
    for release in snap-host-controller nfs-csi-controller; do
        if helm status "${release}" -n "${SNAP_NAMESPACE}" &>/dev/null; then
            log [INFO] "Uninstalling helm release ${release}..."
            helm uninstall "${release}" -n "${SNAP_NAMESPACE}" || {
                log [WARN] "Failed to uninstall helm release ${release}"
            }
        fi
    done
}

# Convert a Kubernetes hugepages-2Mi quantity (e.g. 4Gi) to a page count.
# Returns non-zero on a quantity it cannot parse so callers report a clear error
# instead of an arithmetic failure.
snap_hugepages_qty_to_pages() {
    local qty="${1:-0}"
    local value

    case "$qty" in
        "")   echo 0; return 0 ;;
        *Gi)  value="${qty%Gi}" ;;
        *Mi)  value="${qty%Mi}" ;;
        *Ki)  value="${qty%Ki}" ;;
        *)    value="$qty" ;;
    esac

    if ! [[ "$value" =~ ^[0-9]+$ ]]; then
        log [ERROR] "Unsupported hugepages-2Mi quantity: ${qty}"
        return 1
    fi

    case "$qty" in
        *Gi) echo $(( 10#${value} * 512 )) ;;
        *Mi) echo $(( 10#${value} / 2 )) ;;
        *Ki) echo $(( 10#${value} / 2048 )) ;;
        *)   echo $(( 10#${value} / 2097152 )) ;;
    esac
}

# SNAP is opt-in; when disabled this is a no-op so the Zero Trust flow is
# unchanged.
snap_verify_storage() {
    if ! snap_enabled; then
        log "INFO" "=== SNAP storage (disabled) ==="
        log "INFO" "SNAP_ENABLED is not true, skipping SNAP verification"
        return 0
    fi

    log "INFO" "=== SNAP storage ==="
    local failed=0

    local entry resource name
    local -a snap_resources=(
        "dpuservicetemplates.svc.dpu.nvidia.com doca-snap"
        "dpuservicetemplates.svc.dpu.nvidia.com snap-node-driver"
        "dpuservicetemplates.svc.dpu.nvidia.com fs-storage-dpu-plugin"
        "dpuservicetemplates.svc.dpu.nvidia.com nfs-csi-controller-dpu"
        "dpuserviceconfigurations.svc.dpu.nvidia.com doca-snap"
        "dpuserviceconfigurations.svc.dpu.nvidia.com snap-node-driver"
        "dpuserviceconfigurations.svc.dpu.nvidia.com fs-storage-dpu-plugin"
        "dpuserviceconfigurations.svc.dpu.nvidia.com nfs-csi-controller-dpu"
        "dpuserviceipams.svc.dpu.nvidia.com storage-pool"
        "dpuservicenads.svc.dpu.nvidia.com mybrsfc-storage"
        "dpustoragevendors.storage.dpu.nvidia.com nfs-csi"
        "dpustoragepolicies.storage.dpu.nvidia.com policy-fs"
        "dpuservicecredentialrequests.svc.dpu.nvidia.com nfs-csi-controller-credentials"
    )
    for entry in "${snap_resources[@]}"; do
        read -r resource name <<< "$entry"
        if oc get "$resource" "$name" -n "${SNAP_NAMESPACE}" &>/dev/null; then
            log "INFO" "Found ${resource}/${name}"
        else
            log "ERROR" "Missing SNAP resource: ${resource}/${name}"
            failed=1
        fi
    done

    local available
    available=$(oc get deployment snap-host-controller-controller \
        -n "${SNAP_NAMESPACE}" -o jsonpath='{.status.availableReplicas}' 2>/dev/null || true)
    if [ "${available:-0}" -lt 1 ]; then
        log "ERROR" "snap-host-controller Deployment is not available in ${SNAP_NAMESPACE}"
        failed=1
    else
        log "INFO" "snap-host-controller is available (${available} replica(s))"
    fi

    if oc get secret "${SNAP_NFS_CSI_SECRET_NAME}" -n "${SNAP_NAMESPACE}" &>/dev/null; then
        log "INFO" "Found NFS CSI credential secret ${SNAP_NFS_CSI_SECRET_NAME}"
    else
        log "ERROR" "Missing NFS CSI credential secret ${SNAP_NFS_CSI_SECRET_NAME}"
        failed=1
    fi

    local nfs_deployments
    nfs_deployments=$(oc get deployment -n "${SNAP_NAMESPACE}" -o name 2>/dev/null || true)
    # Anchor the match: the DPU-side service is named nfs-csi-controller-dpu and
    # lives in the hosted cluster, so a substring match would not prove the
    # host-side controller exists.
    if grep -qE '(^|/)nfs-csi-controller(-controller)?$' <<< "${nfs_deployments}"; then
        log "INFO" "nfs-csi-controller Deployment found on the host cluster"
    else
        log "ERROR" "nfs-csi-controller Deployment not found on the host cluster"
        failed=1
    fi

    ensure_hosted_kubeconfig
    local rc=$?
    if [ "$rc" -eq 1 ]; then
        log "ERROR" "Hosted cluster kubeconfig not available; cannot verify hugepages"
        return 1
    elif [ "$rc" -ne 0 ]; then
        return 1
    fi

    local minimum_pages=$(( OVS_HUGEPAGES_2MI + SNAP_HUGEPAGES_2MI ))
    local node capacity allocatable capacity_pages allocatable_pages
    local hpg_rows
    hpg_rows=$(KUBECONFIG="$HOSTED_KUBECONFIG" oc get nodes \
        -o jsonpath='{range .items[*]}{.metadata.name}{"|"}{.status.capacity.hugepages-2Mi}{"|"}{.status.allocatable.hugepages-2Mi}{"\n"}{end}' \
        2>/dev/null || true)
    if [ -z "$hpg_rows" ]; then
        log "ERROR" "Could not read hugepages-2Mi from the hosted cluster nodes"
        return 1
    fi
    while IFS='|' read -r node capacity allocatable; do
        [ -n "$node" ] || continue
        if ! capacity_pages=$(snap_hugepages_qty_to_pages "$capacity") ||
           ! allocatable_pages=$(snap_hugepages_qty_to_pages "$allocatable"); then
            log "ERROR" "Node ${node}: cannot parse hugepages-2Mi capacity '${capacity}' / allocatable '${allocatable}'"
            failed=1
            continue
        fi
        # The node's hugepages pool has to hold both the OVS holder
        # (OVS_HUGEPAGES_2MI) and DOCA SNAP (SNAP_HUGEPAGES_2MI). Pod requests
        # do not lower node.status.allocatable for extended resources, so this
        # is a sizing check, not a free-space check.
        if [ "$capacity_pages" -lt "$minimum_pages" ] ||
           [ "$allocatable_pages" -lt "$minimum_pages" ]; then
            log "ERROR" "Node ${node}: hugepages-2Mi capacity ${capacity_pages} pages, allocatable ${allocatable_pages}; need both >= ${minimum_pages} (OVS ${OVS_HUGEPAGES_2MI} + SNAP ${SNAP_HUGEPAGES_2MI})"
            failed=1
        else
            log "INFO" "Node ${node}: hugepages-2Mi capacity ${capacity_pages} pages, allocatable ${allocatable_pages} pages"
        fi
    done <<< "$hpg_rows"

    local reservation_qty reservation_pages
    reservation_qty=$(KUBECONFIG="$HOSTED_KUBECONFIG" oc get daemonsets \
        -n openshift-doca-hugepages-holder ovs-hugepages-reservation \
        -o jsonpath='{.spec.template.spec.containers[0].resources.requests.hugepages-2Mi}' \
        2>/dev/null || true)
    if [ -z "$reservation_qty" ]; then
        log "ERROR" "OVS hugepages reservation DaemonSet not found in the hosted cluster"
        failed=1
    else
        if ! reservation_pages=$(snap_hugepages_qty_to_pages "$reservation_qty"); then
            failed=1
        elif [ "$reservation_pages" -ne "$OVS_HUGEPAGES_2MI" ]; then
            log "ERROR" "OVS hugepages reservation holds ${reservation_pages} pages, expected OVS_HUGEPAGES_2MI=${OVS_HUGEPAGES_2MI}; if the HCP provisioner reserves a different ovsHugepagesAmount, set OVS_HUGEPAGES_2MI to match"
            failed=1
        else
            log "INFO" "OVS hugepages reservation holds ${reservation_pages} pages"
        fi
    fi

    return "$failed"
}

# True when the deployed DPUFlavor carries the SNAP firmware emulation, i.e. it
# was generated with SNAP_ENABLED=true.
snap_flavor_is_enabled() {
    oc get dpuflavors.provisioning.dpu.nvidia.com flavor-zt -n "${SNAP_NAMESPACE}" -o yaml 2>/dev/null |
        grep -q 'PCI_SWITCH_EMULATION_ENABLE=1'
}

snap_verify() {
    if ! snap_enabled; then
        log "INFO" "SNAP_ENABLED is not true, skipping SNAP verification"
        return 0
    fi
    validate_snap_configuration || return 1
    get_kubeconfig
    snap_verify_storage
}

# Enable SNAP on a deployment whose DPUs were already provisioned with the SNAP
# flavor, or reprovision them when --reprovision is given.
snap_enable() {
    local reprovision=false
    [ "${1:-}" = "--reprovision" ] && reprovision=true

    validate_snap_configuration || return 1
    if ! snap_enabled; then
        log [ERROR] "SNAP_ENABLED must be true to enable SNAP storage"
        return 1
    fi

    get_kubeconfig
    if ! oc get dpuflavors.provisioning.dpu.nvidia.com flavor-zt -n "${SNAP_NAMESPACE}" &>/dev/null; then
        log [ERROR] "DPUFlavor flavor-zt not found in ${SNAP_NAMESPACE}; deploy the Zero Trust DPUs first"
        return 1
    fi

    if ! snap_flavor_is_enabled; then
        if [ "${reprovision}" != "true" ]; then
            log [ERROR] "The deployed flavor-zt was created without SNAP: it has no PCI/VirtioFS emulation."
            log [ERROR] "DPUFlavor is immutable, so the DPUs must be reprovisioned with the SNAP flavor first:"
            log [ERROR] "  make redeploy-dpu"
            log [ERROR] "or re-run this command with SNAP_REPROVISION=true to do it now."
            return 1
        fi
        log [INFO] "Reprovisioning the DPUs with the SNAP DPUFlavor..."
        "${SCRIPT_DIR}/post-install.sh" redeploy || return 1
    else
        log [INFO] "DPUFlavor already includes the SNAP emulation; applying the SNAP services..."
        "${SCRIPT_DIR}/post-install.sh" prepare || return 1
        "${SCRIPT_DIR}/post-install.sh" apply-zt-services || return 1
    fi

    snap_verify_storage
}

snap_disable() {
    if ! snap_enabled; then
        log [ERROR] "SNAP_ENABLED is not true; nothing to disable"
        return 1
    fi
    snap_undeploy_host_stack
    log [INFO] "SNAP host-side controllers removed. The SNAP CRs and the reprovisioned DPUFlavor are left in place;"
    log [INFO] "run 'make redeploy-dpu' without SNAP_ENABLED to return the DPUs to the standard flavor."
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    case "${1:-}" in
        prepare)
            validate_snap_configuration || exit 1
            snap_prepare_service_manifests
            ;;
        apply)
            validate_snap_configuration || exit 1
            get_kubeconfig
            snap_apply_host_stack
            ;;
        verify)
            snap_verify
            ;;
        enable)
            snap_enable "${@:2}"
            ;;
        disable)
            snap_disable
            ;;
        *)
            log [ERROR] "Usage: $0 <prepare|apply|verify|enable|disable>"
            exit 1
            ;;
    esac
fi
