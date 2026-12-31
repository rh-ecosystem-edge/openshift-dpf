#!/bin/bash
# dpf.sh - DPF deployment operations

# Exit on error and catch pipe failures
set -e
set -o pipefail

# Source common utilities
source "$(dirname "${BASH_SOURCE[0]}")/utils.sh"
source "$(dirname "${BASH_SOURCE[0]}")/env.sh"
source "$(dirname "${BASH_SOURCE[0]}")/cluster.sh"
source "$(dirname "${BASH_SOURCE[0]}")/tools.sh"

ETCD_STORAGE_CLASS=${ETCD_STORAGE_CLASS:-"ocs-storagecluster-ceph-rbd"}

# -----------------------------------------------------------------------------
# DPF deployment functions
# -----------------------------------------------------------------------------
function deploy_nfd() {
    if is_nfd_disabled; then
        log [INFO] "Skipping NFD deployment because DISABLE_NFD=true"
        return 0
    fi

    log [INFO] "Managing NFD deployment..."

    get_kubeconfig

    # Check if NFD subscription exists, if not apply it
    if ! oc get subscription -n openshift-nfd nfd &>/dev/null; then
        log [INFO] "NFD subscription not found. Applying NFD subscription..."
        apply_manifest "$MANIFESTS_DIR/cluster-installation/nfd-subscription.yaml"
        
        # Verify operator is ready by checking CSV
        log [INFO] "Verifying NFD operator installation..."
        if ! retry 30 10 bash -c 'oc get csv -n openshift-nfd -o jsonpath="{.items[*].status.phase}" | grep -q "Succeeded"'; then
            log [ERROR] "Timeout: NFD operator installation failed"
            return 1
        fi
        log [INFO] "NFD operator installation verified successfully"
    else
        log [INFO] "NFD subscription already exists. Skipping deployment."
    fi

    log [INFO] "Creating NFD instance..."
    mkdir -p "$GENERATED_DIR"
    cp "$MANIFESTS_DIR/dpf-installation/nfd-cr-template.yaml" "$GENERATED_DIR/nfd-cr-template.yaml"
    echo
    sed -i "s|api.<CLUSTER_FQDN>|$HOST_CLUSTER_API|g" "$GENERATED_DIR/nfd-cr-template.yaml"

    # Apply the NFD CR
    KUBECONFIG=$KUBECONFIG oc apply -f "$GENERATED_DIR/nfd-cr-template.yaml"

    log [INFO] "NFD deployment completed successfully!"
}


function deploy_metallb() {
    # Only deploy MetalLB if HYPERSHIFT_API_IP is configured
    if [ -z "${HYPERSHIFT_API_IP}" ]; then
        log [INFO] "HYPERSHIFT_API_IP not set. Skipping MetalLB deployment."
        return 0
    fi
    
    
    log [INFO] "Deploying MetalLB operator for Hypershift API LoadBalancer..."
    
    get_kubeconfig
    
    # Check if MetalLB subscription already exists
    if oc get subscription -n openshift-operators metallb-operator &>/dev/null; then
        log [INFO] "MetalLB subscription already exists. Skipping subscription deployment."
    else
        log [INFO] "Deploying MetalLB subscription..."
        mkdir -p "$GENERATED_DIR"
        
        # Process subscription template
        process_template \
            "${MANIFESTS_DIR}/metallb/metallb-subscription.yaml" \
            "${GENERATED_DIR}/metallb-subscription.yaml" \
            "<CATALOG_SOURCE_NAME>" "${CATALOG_SOURCE_NAME}"
        
        apply_manifest "${GENERATED_DIR}/metallb-subscription.yaml" true  
    fi
    
    log [INFO] "Waiting for MetalLB operator to be ready..."
    wait_for_pods "openshift-operators" "control-plane=controller-manager" 60 5
    
    log [INFO] "Creating MetalLB instance..."

    # Process MetalLB CR template (only the MetalLB instance, not IPAddressPool/L2Advertisement)
    # Note: IPAddressPool and L2Advertisement are now managed by dpf-hcp-provisioner-operator
    process_template \
        "${MANIFESTS_DIR}/metallb/metallb-objects.yaml" \
        "${GENERATED_DIR}/metallb-objects.yaml"
    
    # Apply MetalLB CR
    retry 5 10 apply_manifest "${GENERATED_DIR}/metallb-objects.yaml" true
            
    log [INFO] "MetalLB operator deployment completed successfully!"
    log [INFO] "Note: IPAddressPool and L2Advertisement will be managed by dpf-hcp-provisioner-operator"
}

function apply_namespaces() {
    log [INFO] "Applying namespaces..."
    for file in "$GENERATED_DIR"/*-ns.yaml; do
        if [ -f "$file" ]; then
            local namespace=$(grep -m 1 "name:" "$file" | awk '{print $2}')
            if [ -z "$namespace" ]; then
                log [ERROR] "Failed to extract namespace from $file"
                return 1
            fi
            if check_namespace_exists "$namespace"; then
                log [INFO] "Skipping namespace $namespace creation"
            else
                apply_manifest "$file"
            fi
        fi
    done
}

function deploy_cert_manager() {
    local cert_manager_file="$GENERATED_DIR/openshift-cert-manager.yaml"
    if [ -f "$cert_manager_file" ]; then
        # Check if cert-manager is already installed
        if oc get deployment -n cert-manager cert-manager &>/dev/null; then
            log [INFO] "Cert-manager already installed. Skipping deployment."
            return 0
        fi
        
        log [INFO] "Deploying cert-manager..."
        apply_manifest "$cert_manager_file"
        
        # Wait for cert-manager namespace to be created by the operator
        log [INFO] "Waiting for cert-manager namespace to be created..."
        local retries=30
        while [ $retries -gt 0 ]; do
            if oc get namespace cert-manager &>/dev/null; then
                log [INFO] "cert-manager namespace found"
                break
            fi
            sleep 5
            retries=$((retries-1))
        done
        
        # Verify namespace was actually created
        if [ $retries -eq 0 ]; then
            log [ERROR] "Timeout: cert-manager namespace was not created after 150 seconds"
            return 1
        fi
        
        # Wait for webhook pod in cert-manager namespace
        wait_for_pods "cert-manager" "app.kubernetes.io/component=webhook" 30 5
        log [INFO] "Waiting for cert-manager to stabilize..."
        sleep 5
    fi
}

function deploy_dpf_hcp_provisioner_operator() {
    log [INFO] "Deploying DPF HCP Provisioner Operator..."

    # Ensure helm is installed
    ensure_helm_installed

    log [INFO] "Installing/upgrading DPF HCP Provisioner Operator..."

    local version_flag=""
    if [[ -n "${DPF_HCP_PROVISIONER_OPERATOR_VERSION}" ]]; then
        version_flag="--version ${DPF_HCP_PROVISIONER_OPERATOR_VERSION}"
    fi

    local manage_dpu_service_templates=true
    if [ "${DPF_DEPLOYMENT_MODE}" = "zero-trust" ]; then
        manage_dpu_service_templates=false
        log [INFO] "Zero Trust mode: using the local HBN DPUServiceTemplate"
    fi

    local -a helm_extra_sets=(
        --set "provisionerConfig.manageDPUServiceTemplates=${manage_dpu_service_templates}"
    )
    if [[ -n "${BLUEFIELD_OCP_LAYER_REPO}" ]]; then
        helm_extra_sets+=(--set "provisionerConfig.blueFieldOCPLayerRepo=${BLUEFIELD_OCP_LAYER_REPO}")
        log [INFO] "Configuring DPFHCPProvisionerConfig blueFieldOCPLayerRepo: ${BLUEFIELD_OCP_LAYER_REPO}"
    fi

    if helm upgrade --install dpf-hcp-provisioner-operator \
        "${DPF_HCP_PROVISIONER_OPERATOR_CHART_URL}" \
        --namespace ${DPF_HCP_PROVISIONER_OPERATOR_NAMESPACE} \
        --create-namespace \
        --disable-openapi-validation \
        --registry-config "${OPENSHIFT_PULL_SECRET}" \
        ${version_flag} \
        --set image.repository=${DPF_HCP_PROVISIONER_OPERATOR_IMAGE_REPO} \
        --set image.pullPolicy=Always \
        --set image.tag=${DPF_HCP_PROVISIONER_OPERATOR_IMAGE_TAG} \
        "${helm_extra_sets[@]}"; then

        log [INFO] "Helm release 'dpf-hcp-provisioner-operator' deployed successfully"
        log [INFO] "DPF HCP Provisioner Operator deployment initiated. Use 'oc get pods -n ${DPF_HCP_PROVISIONER_OPERATOR_NAMESPACE}' to monitor progress."
    else
        log [ERROR] "Helm deployment of DPF HCP Provisioner Operator failed"
        return 1
    fi

    log [INFO] "Waiting for DPF HCP Provisioner Operator to be ready..."
    wait_for_pods "${DPF_HCP_PROVISIONER_OPERATOR_NAMESPACE}" "app.kubernetes.io/name=dpf-hcp-provisioner-operator" 60 10

    log [INFO] "DPF HCP Provisioner Operator is ready!"
}

function deploy_dpu_worker_config() {
    log [INFO] "Deploying DPU Worker Config chart..."

    ensure_helm_installed

    local version_flag=""
    if [[ -n "${DPU_WORKER_CONFIG_CHART_VERSION}" ]]; then
        version_flag="--version ${DPU_WORKER_CONFIG_CHART_VERSION}"
    fi

    if helm upgrade --install dpu-worker-config \
        "${DPU_WORKER_CONFIG_CHART_URL}" \
        --namespace ${DPF_HCP_PROVISIONER_OPERATOR_NAMESPACE} \
        --create-namespace \
        --disable-openapi-validation \
        --registry-config "${OPENSHIFT_PULL_SECRET}" \
        ${version_flag}; then
        log [INFO] "Helm release 'dpu-worker-config' deployed successfully"
    else
        log [ERROR] "Helm deployment of dpu-worker-config failed"
        return 1
    fi
}

function create_dpfhcpprovisioner_secrets() {
    log [INFO] "Creating secrets in ${CLUSTERS_NAMESPACE} namespace..."

    # Create namespace if it doesn't exist
    oc create namespace ${CLUSTERS_NAMESPACE} || true

    # Create pull-secret
    log [INFO] "Creating pull secret ${DPFHCPPROVISIONER_PULL_SECRET_NAME}..."
    oc create secret generic ${DPFHCPPROVISIONER_PULL_SECRET_NAME} \
        --from-file=.dockerconfigjson=${OPENSHIFT_PULL_SECRET} \
        -n ${CLUSTERS_NAMESPACE} \
        --type=Opaque || true

    # Create SSH key secret
    log [INFO] "Creating SSH key secret ${DPFHCPPROVISIONER_SSH_SECRET_NAME}..."
    oc create secret generic ${DPFHCPPROVISIONER_SSH_SECRET_NAME} \
        --from-file=id_rsa.pub=${SSH_KEY} \
        -n ${CLUSTERS_NAMESPACE} \
        --type=Opaque || true

    log [INFO] "Secrets created successfully in ${CLUSTERS_NAMESPACE} namespace"
}

function validate_bluefield_ocp_image() {
    [ -n "${BLUEFIELD_OCP_IMAGE:-}" ] || return 0

    local -a registry_flags=()
    if [ -f "${OPENSHIFT_PULL_SECRET:-}" ]; then
        registry_flags=(--registry-config="${OPENSHIFT_PULL_SECRET}")
    fi
    local release_version bluefield_version
    if ! release_version=$(oc adm release info "${registry_flags[@]}" "${OCP_RELEASE_IMAGE}" -o json |
        jq -er '.metadata.version | select(type == "string" and length > 0)'); then
        log "ERROR" "Cannot determine hosted OCP version from ${OCP_RELEASE_IMAGE}"
        return 1
    fi
    if ! bluefield_version=$(oc image info "${registry_flags[@]}" --filter-by-os=linux/arm64 "${BLUEFIELD_OCP_IMAGE}" -o json |
        jq -er '.config.config.Labels["OCP.version"] | select(type == "string" and length > 0)'); then
        log "ERROR" "Cannot determine OCP.version from BLUEFIELD_OCP_IMAGE=${BLUEFIELD_OCP_IMAGE}"
        return 1
    fi
    if [ "${release_version}" != "${bluefield_version}" ]; then
        log "ERROR" "Hosted OCP ${release_version} does not match BLUEFIELD_OCP_IMAGE ${BLUEFIELD_OCP_IMAGE} (OCP ${bluefield_version}). Set matching images or clear BLUEFIELD_OCP_IMAGE for operator lookup."
        return 1
    fi
}

function create_dpfhcpprovisioner_cr() {
    log [INFO] "Creating DPFHCPProvisioner Custom Resource..."

    # Ensure generated directory exists
    mkdir -p "${GENERATED_DIR}"

    # Ensure namespace exists
    oc create namespace ${CLUSTERS_NAMESPACE} || true

    # Check if DPFHCPProvisioner CR already exists
    if oc get dpfhcpprovisioner -n ${CLUSTERS_NAMESPACE} ${HOSTED_CLUSTER_NAME} &>/dev/null; then
        log [INFO] "DPFHCPProvisioner CR ${HOSTED_CLUSTER_NAME} already exists. Skipping creation."
        return 0
    fi

    validate_bluefield_ocp_image || return 1

    # Determine control plane availability policy based on VM_COUNT
    local control_plane_policy
    if [ "${VM_COUNT}" -gt 1 ]; then
        control_plane_policy="HighlyAvailable"
        log [INFO] "Multi-node cluster (VM_COUNT=${VM_COUNT}). Using HighlyAvailable control plane policy."
    else
        control_plane_policy="SingleReplica"
        log [INFO] "Single-node cluster (VM_COUNT=${VM_COUNT}). Using SingleReplica control plane policy."
    fi

    # Process template to generate DPFHCPProvisioner CR
    local cr_file="${GENERATED_DIR}/dpfhcpprovisioner-${HOSTED_CLUSTER_NAME}.yaml"
    local machine_os_block=""
    if [ -n "${BLUEFIELD_OCP_IMAGE}" ]; then
        # Template placeholder is on its own line; block includes spec-level indent.
        machine_os_block="  # BlueField ocp image layer
  machineOSURL: ${BLUEFIELD_OCP_IMAGE}"
        log [INFO] "Including machineOSURL in DPFHCPProvisioner CR: ${BLUEFIELD_OCP_IMAGE}"
    else
        log [INFO] "BLUEFIELD_OCP_IMAGE not set; omitting machineOSURL from DPFHCPProvisioner CR"
    fi

    update_file_multi_replace \
        "${MANIFESTS_DIR}/dpf-hcp-provisioner-operator/dpfhcpprovisioner-cr-template.yaml" \
        "${cr_file}" \
        "<HOSTED_CLUSTER_NAME>" "${HOSTED_CLUSTER_NAME}" \
        "<CLUSTERS_NAMESPACE>" "${CLUSTERS_NAMESPACE}" \
        "<BASE_DOMAIN>" "${BASE_DOMAIN}" \
        "<ETCD_STORAGE_CLASS>" "${ETCD_STORAGE_CLASS}" \
        "<OCP_RELEASE_IMAGE>" "${OCP_RELEASE_IMAGE}" \
        "<DPFHCPPROVISIONER_PULL_SECRET_NAME>" "${DPFHCPPROVISIONER_PULL_SECRET_NAME}" \
        "<DPFHCPPROVISIONER_SSH_SECRET_NAME>" "${DPFHCPPROVISIONER_SSH_SECRET_NAME}" \
        "<CONTROL_PLANE_POLICY>" "${control_plane_policy}" \
        "<BLUEFIELD_OCP_MACHINE_OS_BLOCK>" "${machine_os_block}"

    # Add virtualIP if HYPERSHIFT_API_IP is set
    if [ -n "${HYPERSHIFT_API_IP}" ]; then
        cat >> "${cr_file}" << EOF

  # Virtual IP for LoadBalancer
  virtualIP: ${HYPERSHIFT_API_IP}
EOF
        log [INFO] "Added virtualIP: ${HYPERSHIFT_API_IP} to DPFHCPProvisioner CR"
    fi

    # Apply the DPFHCPProvisioner CR using apply_manifest
    log [INFO] "Applying DPFHCPProvisioner CR from ${cr_file}..."
    apply_manifest "${cr_file}" true

    log [INFO] "DPFHCPProvisioner CR ${HOSTED_CLUSTER_NAME} created successfully!"
    log [INFO] "Monitoring DPFHCPProvisioner status..."

    # Show initial status
    oc get dpfhcpprovisioner -n ${CLUSTERS_NAMESPACE} ${HOSTED_CLUSTER_NAME} || true
}

function deploy_hosted_cluster() {
    deploy_hypershift
}

function deploy_dpfhcp() {
    log [INFO] "================================================================================"
    log [INFO] "Deploying DPF HCP Provisioner"
    log [INFO] "================================================================================"

    if [ "${DPF_DEPLOYMENT_MODE}" = "zero-trust" ]; then
        log [INFO] "Zero Trust mode: skipping host DPU worker configuration"
    else
        deploy_dpu_worker_config
    fi
    deploy_dpf_hcp_provisioner_operator
}

function create_hosted_cluster() {
    log [INFO] "================================================================================"
    log [INFO] "Creating Hosted Cluster via DPFHCPProvisioner"
    log [INFO] "================================================================================"

    if [ -n "${HYPERSHIFT_API_IP}" ]; then
        log [INFO] "HYPERSHIFT_API_IP configured. Deploying MetalLB operator for LoadBalancer support..."
        deploy_metallb
    elif [ "${VM_COUNT}" -gt 1 ]; then
        log [WARN] "Multi-node cluster detected but HYPERSHIFT_API_IP not set."
        log [WARN] "Hypershift API will use NodePort instead of LoadBalancer."
    fi

    create_dpfhcpprovisioner_secrets
    create_dpfhcpprovisioner_cr

    log [INFO] "Waiting for DPF HCP Provisioner Operator to create HostedCluster..."
    if ! retry 5 30 oc get hostedcluster -n ${CLUSTERS_NAMESPACE} ${HOSTED_CLUSTER_NAME} &>/dev/null; then
        log [ERROR] "Timeout: HostedCluster was not created after 2.5 minutes"
        log [ERROR] "Check DPFHCPProvisioner CR status:"
        oc get dpfhcpprovisioner -n ${CLUSTERS_NAMESPACE} ${HOSTED_CLUSTER_NAME} -o yaml
        return 1
    fi

    log [INFO] "HostedCluster ${HOSTED_CLUSTER_NAME} created by operator in ${CLUSTERS_NAMESPACE}"

    if [ -n "${CNO_HCP_IMAGE}" ]; then
        add_cno_image_override
    fi

    log [INFO] "Waiting for hosted control plane namespace ${HOSTED_CONTROL_PLANE_NAMESPACE}..."
    retry 30 10 bash -c "oc get namespace ${HOSTED_CONTROL_PLANE_NAMESPACE} &>/dev/null"

    log [INFO] "Checking hosted control plane pods..."
    oc -n ${HOSTED_CONTROL_PLANE_NAMESPACE} get pods || true

    log [INFO] "Waiting for etcd StorageClass ${ETCD_STORAGE_CLASS} before expecting etcd pods to schedule..."
    wait_for_storage_class "${ETCD_STORAGE_CLASS}" || return 1

    log [INFO] "Waiting for etcd pods..."
    wait_for_pods ${HOSTED_CONTROL_PLANE_NAMESPACE} "app=etcd" 60 10

    configure_hypershift

    log [INFO] "================================================================================"
    log [INFO] "Hosted Cluster deployment via DPF HCP Provisioner Operator completed!"
    log [INFO] "================================================================================"
}

function deploy_hypershift() {
    log [INFO] "================================================================================"
    log [INFO] "Deploying Hosted Cluster using DPF HCP Provisioner Operator"
    log [INFO] "================================================================================"

    if oc get deployment -n hypershift operator &>/dev/null; then
        log [INFO] "Hypershift operator already installed. Skipping deployment."
    else
        case "${HYPERSHIFT_INSTALL_METHOD}" in
            mce)
                log [INFO] "Installing Hypershift via MultiCluster Engine (MCE)..."
                install_hypershift_via_mce
                ;;
            binary)
                log [INFO] "Installing latest hypershift operator via binary..."
                install_hypershift
                wait_for_pods "hypershift" "app=operator" 60 10
                ;;
            *)
                log [ERROR] "Unknown HYPERSHIFT_INSTALL_METHOD: ${HYPERSHIFT_INSTALL_METHOD}. Valid values: binary, mce"
                return 1
                ;;
        esac
    fi

    deploy_dpfhcp
    create_hosted_cluster
}

function add_cno_image_override() {
    log [INFO] "Adding CNO image override annotation..."
    local max_retries=10
    local retry_count=0
    while [ $retry_count -lt $max_retries ]; do
        if oc annotate hostedcluster -n ${CLUSTERS_NAMESPACE} ${HOSTED_CLUSTER_NAME} \
           hypershift.openshift.io/image-overrides=cluster-network-operator=${CNO_HCP_IMAGE} \
           --overwrite; then
            log [INFO] "Successfully added CNO image override annotation"
            break
        else
            retry_count=$((retry_count + 1))
            if [ $retry_count -lt $max_retries ]; then
                log [WARN] "Failed to annotate hosted cluster (attempt $retry_count/$max_retries), retrying in 5s..."
                sleep 5
            else
                log [ERROR] "Failed to annotate hosted cluster after $max_retries attempts"
            fi
        fi
    done
}

function configure_hypershift() {
    log [INFO] "Creating kubeconfig for Hypershift hosted cluster..."

    local secret_retries=180

    # Wait for the HostedCluster resource to create the admin-kubeconfig secret with valid data
    wait_for_secret_with_data "${CLUSTERS_NAMESPACE}" "${HOSTED_CLUSTER_NAME}-admin-kubeconfig" "kubeconfig" "${secret_retries}" 10

    log [INFO] "Generating kubeconfig file for ${HOSTED_CLUSTER_NAME}..."
    local max_attempts=5
    local delay=10
    retry "$max_attempts" "$delay" bash -c '
        ns="$1"; name="$2"
        hypershift create kubeconfig --namespace "$ns" --name "$name" > "$name.kubeconfig" && \
        grep -q "apiVersion: v1" "$name.kubeconfig" && \
        grep -q "kind: Config" "$name.kubeconfig"
    ' _ "${CLUSTERS_NAMESPACE}" "${HOSTED_CLUSTER_NAME}"

    # Wait for the dpf-hcp-provisioner-operator to copy the secret to dpf-operator-system namespace
    log [INFO] "Waiting for dpf-hcp-provisioner-operator to create kubeconfig secret in dpf-operator-system..."
    if ! retry "${secret_retries}" 10 oc get secret -n dpf-operator-system "${HOSTED_CLUSTER_NAME}-admin-kubeconfig" &>/dev/null; then
        log [ERROR] "Timeout: dpf-hcp-provisioner-operator did not create kubeconfig secret in dpf-operator-system"
        return 1
    fi
    log [INFO] "Kubeconfig secret successfully created by dpf-hcp-provisioner-operator in dpf-operator-system"
}

function apply_remaining() {
    log [INFO] "Applying remaining manifests..."
    for file in "$GENERATED_DIR"/*.yaml; do
        # Patches are handled explicitly with oc patch, not oc apply.
        # Also skip copies left in the generated directory by earlier runs.
        if [[ "$file" == *.patch.yaml ]]; then
            log [INFO] "Skipping patch file: $file"
            continue
        fi

        # deploy_nfd and prepare_nfd_subscription own these resources. Never
        # apply them a second time through the generic manifest path.
        if [[ "$file" =~ /(nfd-subscription|nfd-cr-template|dpf-nfd)\.yaml$ ]]; then
            log [INFO] "Skipping explicitly managed NFD manifest: ${file}"
            continue
        fi

        if [[ ! "$file" =~ .*(-ns)\.yaml$ && \
              ! "$file" =~ .*(-crd)\.yaml$ && \
              "$file" != "$GENERATED_DIR/cert-manager-manifests.yaml" ]]; then
            retry 5 30 apply_manifest "$file" true
            if [[ "$file" =~ .*operator.*\.yaml$ ]]; then
                log [INFO] "Waiting for operator resources..."
                sleep 10
            fi
        fi
    done
}

function configure_zero_trust_bfb_registry_endpoint() {
    [ "${DPF_DEPLOYMENT_MODE}" = "zero-trust" ] || return 0

    local namespace="${DPF_OPERATOR_NAMESPACE:-dpf-operator-system}"
    local configured_address configured_load_balancer
    configured_address=$(oc get dpfoperatorconfig -n "${namespace}" dpfoperatorconfig \
        -o jsonpath='{.spec.provisioningController.registry.address}' 2>/dev/null || true)
    configured_load_balancer=$(oc get dpfoperatorconfig -n "${namespace}" dpfoperatorconfig \
        -o jsonpath='{.spec.provisioningController.registry.loadBalancerAddress}' 2>/dev/null || true)
    if [ -n "${configured_address}" ] || [ -n "${configured_load_balancer}" ]; then
        log "INFO" "Zero Trust BFB registry endpoint is explicitly configured; leaving it unchanged"
        return 0
    fi

    local registry_host node_port registry_address patch
    resolve_zero_trust_bfb_registry_host registry_host || return 1

    if ! retry 60 5 bash -c \
        'node_port=$(oc get service bfb-registry -n "$1" -o jsonpath="{.spec.ports[?(@.nodePort)].nodePort}" 2>/dev/null || true); [[ "$node_port" =~ ^[0-9]+$ ]]' \
        _ "${namespace}"; then
        log "ERROR" "Timed out waiting for the bfb-registry NodePort"
        return 1
    fi
    node_port=$(oc get service bfb-registry -n "${namespace}" \
        -o jsonpath='{.spec.ports[?(@.nodePort)].nodePort}')
    registry_address="http://${registry_host}:${node_port}"
    patch=$(jq -nc --arg address "${registry_address}" \
        '{spec:{provisioningController:{registry:{address:$address}}}}')

    log "INFO" "Configuring Zero Trust BFB registry endpoint: ${registry_address}"
    oc patch dpfoperatorconfig -n "${namespace}" dpfoperatorconfig \
        --type=merge -p "${patch}"
}

function wait_for_dpf_provisioning_api() {
    log [INFO] "Waiting for the DPF provisioning API..."
    if [ "${DPF_DEPLOYMENT_MODE}" = "zero-trust" ]; then
        oc wait --for=condition=Established \
            crd/dpudevices.provisioning.dpu.nvidia.com \
            crd/dpunodes.provisioning.dpu.nvidia.com \
            crd/dpudiscoveries.provisioning.dpu.nvidia.com \
            --timeout=10m
    fi

    oc rollout status \
        deployment/dpf-provisioning-controller-manager \
        -n dpf-operator-system \
        --timeout=10m
    oc rollout status \
        deployment/dpuservice-controller-manager \
        -n dpf-operator-system \
        --timeout=10m
    retry 60 5 bash -c \
        'oc get endpoints dpf-provisioning-webhook-service -n dpf-operator-system -o jsonpath="{.subsets[*].addresses[*].ip}" | grep -q .'
}

function apply_zero_trust_dpu_discovery() {
    local inventory_dir="${GENERATED_DIR}/zero-trust-inventory"
    local discovery_manifest="${inventory_dir}/dpudiscovery.yaml"

    if [ ! -f "${discovery_manifest}" ]; then
        log [ERROR] "Zero Trust DPUDiscovery manifest not found: ${discovery_manifest}"
        return 1
    fi

    log [INFO] "Applying Zero Trust DPUDiscovery through Redfish/OOB"
    apply_manifest "${discovery_manifest}" true
}

function print_zero_trust_dpudevices() {
    oc get dpudevices.provisioning.dpu.nvidia.com -n dpf-operator-system \
        -o custom-columns='NAME:.metadata.name,BMC_IP:.spec.bmcIp,SERIAL:.spec.serialNumber,DPUNODE:.metadata.labels.provisioning\.dpu\.nvidia\.com/dpunode-name' || true
}

function wait_for_zero_trust_dpudevices() {
    local host bmc_ip

    while IFS= read -r host; do
        while IFS= read -r bmc_ip; do
            log [INFO] "Waiting for the DPUDevice of WORKER_${host} DPU BMC ${bmc_ip}..."
            if ! retry 60 10 --no-dump-on-failure zero_trust_dpudevice_exists "${bmc_ip}"; then
                log [ERROR] "No single DPUDevice with spec.bmcIp ${bmc_ip} appeared within 10 minutes"
                oc get dpudiscoveries.provisioning.dpu.nvidia.com -n dpf-operator-system || true
                print_zero_trust_dpudevices
                return 1
            fi
        done < <(list_zero_trust_host_dpu_bmc_ips "${host}")
    done < <(list_zero_trust_dpu_hosts)
}

# Print the BMC IPs of the DPUDevices listed by DPUNode <name>, sorted.
function zero_trust_dpunode_bmc_ips() {
    local node_name="$1"
    local devices device bmc_ip

    devices=$(oc get dpunodes.provisioning.dpu.nvidia.com "${node_name}" \
        -n dpf-operator-system \
        -o jsonpath='{range .spec.dpus[*]}{.name}{"\n"}{end}') || return 1
    while IFS= read -r device; do
        [ -n "${device}" ] || continue
        bmc_ip=$(oc get dpudevices.provisioning.dpu.nvidia.com "${device}" \
            -n dpf-operator-system \
            -o jsonpath='{.spec.bmcIp}' 2>/dev/null || true)
        echo "${bmc_ip:-missing-dpudevice-${device}}"
    done <<< "${devices}" | sort
}

function apply_zero_trust_dpunodes() {
    local inventory_dir="${GENERATED_DIR}/zero-trust-inventory"
    local host node_name existing_node bmc_ip device dpu_devices desired current manifest
    local -a new_node_manifests=()

    mkdir -p "${inventory_dir}"
    while IFS= read -r host; do
        node_name=$(zero_trust_dpu_node_name "${host}")
        desired=$(list_zero_trust_host_dpu_bmc_ips "${host}" | sort)

        existing_node=$(oc get dpunodes.provisioning.dpu.nvidia.com "${node_name}" \
            -n dpf-operator-system --ignore-not-found -o name) || return 1
        if [ -n "${existing_node}" ]; then
            current=$(zero_trust_dpunode_bmc_ips "${node_name}") || return 1
            if [ "${current}" = "${desired}" ]; then
                log [INFO] "DPUNode ${node_name} already matches WORKER_${host}_DPU_BMC_IPS"
                continue
            fi
            log [ERROR] "DPUNode ${node_name} lists DPU BMC IPs '${current//$'\n'/ }', but WORKER_${host}_DPU_BMC_IPS lists '${desired//$'\n'/ }'"
            log [ERROR] "Run 'make scale-in-zt-dpus DPU_NODE=${node_name}' first, then rerun scale-out"
            return 1
        fi

        dpu_devices=""
        while IFS= read -r bmc_ip; do
            if ! device=$(zero_trust_dpudevice_name "${bmc_ip}"); then
                log [ERROR] "No single DPUDevice found for DPU BMC ${bmc_ip}"
                print_zero_trust_dpudevices
                return 1
            fi
            dpu_devices+="    - name: ${device}"$'\n'
        done < <(list_zero_trust_host_dpu_bmc_ips "${host}")

        manifest="${inventory_dir}/${node_name}.yaml"
        update_file_multi_replace \
            "${MANIFESTS_DIR}/dpf-installation/zero-trust/dpunode.yaml" \
            "${manifest}" \
            "<DPU_NODE_NAME>" "${node_name}" \
            "<DPU_DEVICES>" "${dpu_devices%$'\n'}" || return 1
        new_node_manifests+=("${manifest}")
    done < <(list_zero_trust_dpu_hosts)

    # Publish the reboot inventory after all membership checks and before any new DPUNode can start a Job.
    apply_zero_trust_dpunode_reboot_resources || return 1
    for manifest in "${new_node_manifests[@]}"; do
        oc create -f "${manifest}" || return 1
    done
}

function warn_unlisted_zero_trust_dpudevices() {
    local host bmc_ip name
    local -A listed_bmc_ips=()

    while IFS= read -r host; do
        while IFS= read -r bmc_ip; do
            listed_bmc_ips["${bmc_ip}"]=1
        done < <(list_zero_trust_host_dpu_bmc_ips "${host}")
    done < <(list_zero_trust_dpu_hosts)

    while IFS=' ' read -r name bmc_ip; do
        [ -n "${name}" ] || continue
        if [ -z "${bmc_ip}" ] || [ -z "${listed_bmc_ips[${bmc_ip}]+x}" ]; then
            log [WARN] "DPUDevice ${name} (DPU BMC ${bmc_ip:-unknown}) is not listed in any WORKER_<N>_DPU_BMC_IPS and will not be provisioned"
        fi
    done < <(oc get dpudevices.provisioning.dpu.nvidia.com -n dpf-operator-system \
        -o jsonpath='{range .items[*]}{.metadata.name}{" "}{.spec.bmcIp}{"\n"}{end}' || true)
}

function apply_zero_trust_dpunode_reboot_resources() {
    local inventory_dir="${GENERATED_DIR}/zero-trust-inventory"
    local reboot_script_manifest="${inventory_dir}/dpunode-reboot-script.yaml"
    local ironic_image
    local host node_name dpu_bmc_ips
    local bmc_ip_variable bmc_user_variable bmc_password_variable
    local host_bmc_address_map=""
    local dpu_bmc_address_map=""
    local host_bmc_credentials=""

    if ! ironic_image=$(oc adm release info --registry-config="${OPENSHIFT_PULL_SECRET}" \
        --image-for=ironic "${OCP_RELEASE_IMAGE}") || [ -z "${ironic_image}" ]; then
        log [ERROR] "Could not resolve the ironic image from ${OCP_RELEASE_IMAGE}"
        return 1
    fi

    mkdir -p "${inventory_dir}"
    while IFS= read -r host; do
        node_name=$(zero_trust_dpu_node_name "${host}")
        dpu_bmc_ips=$(list_zero_trust_host_dpu_bmc_ips "${host}" | paste -sd, -)
        if [ -z "${dpu_bmc_ips}" ]; then
            log [ERROR] "No DPU BMC IPs configured for WORKER_${host}"
            return 1
        fi
        bmc_ip_variable="WORKER_${host}_BMC_IP"
        bmc_user_variable="WORKER_${host}_BMC_USER"
        bmc_password_variable="WORKER_${host}_BMC_PASSWORD"

        host_bmc_address_map+="    ${node_name}=${!bmc_ip_variable}"$'\n'
        dpu_bmc_address_map+="    ${node_name}=${dpu_bmc_ips}"$'\n'
        host_bmc_credentials+="  ${node_name}.username: $(printf '%s' "${!bmc_user_variable}" | base64 -w 0)"$'\n'
        host_bmc_credentials+="  ${node_name}.password: $(printf '%s' "${!bmc_password_variable}" | base64 -w 0)"$'\n'
    done < <(list_zero_trust_dpu_hosts)

    update_file_multi_replace \
        "${MANIFESTS_DIR}/dpf-installation/zero-trust/dpunode-reboot-script.yaml" \
        "${reboot_script_manifest}" \
        "<DPU_HOST_BMC_ADDRESS_MAP>" "${host_bmc_address_map%$'\n'}" \
        "<DPU_BMC_ADDRESS_MAP>" "${dpu_bmc_address_map%$'\n'}" \
        "<HOST_BMC_CREDENTIALS_SECRET>" "${host_bmc_credentials%$'\n'}" \
        "<IRONIC_IMAGE>" "${ironic_image}" || return 1
    log [INFO] "Applying the Zero Trust DPUNode IPMI reboot script"
    apply_manifest "${reboot_script_manifest}" true
}

function configure_zero_trust_dpu_inventory() {
    apply_zero_trust_dpu_discovery || return 1
    wait_for_zero_trust_dpudevices || return 1
    apply_zero_trust_dpunodes || return 1
    warn_unlisted_zero_trust_dpudevices

    log [INFO] "Zero Trust DPU inventory configuration completed"
    print_zero_trust_dpudevices
    oc get dpunodes.provisioning.dpu.nvidia.com -n dpf-operator-system
}

function scale_out_zero_trust_dpus() {
    if [ "${DPF_DEPLOYMENT_MODE}" != "zero-trust" ]; then
        log [ERROR] "DPU scale-out requires DPF_DEPLOYMENT_MODE=zero-trust"
        return 1
    fi

    get_kubeconfig
    wait_for_dpf_provisioning_api
    configure_zero_trust_dpu_inventory
}

function zero_trust_dpu_for_node_absent() {
    local node_name="$1"
    local dpu_names

    dpu_names=$(oc get dpus.provisioning.dpu.nvidia.com \
        -n dpf-operator-system \
        -o custom-columns='NAME:.metadata.name,NODE:.spec.dpuNodeName' \
        --no-headers 2>/dev/null | \
        awk -v node="${node_name}" '$2 == node {print $1}') || return 1

    [ -z "${dpu_names}" ]
}

function wait_for_zero_trust_dpu_removal() {
    local node_name="$1"

    log [INFO] "Waiting for the DPU associated with ${node_name} to be removed..."
    if retry 60 10 zero_trust_dpu_for_node_absent "${node_name}"; then
        return 0
    fi

    log [ERROR] "The DPU associated with ${node_name} was not removed within 10 minutes"
    oc get dpus.provisioning.dpu.nvidia.com -n dpf-operator-system \
        -o custom-columns='NAME:.metadata.name,NODE:.spec.dpuNodeName,PHASE:.status.phase' || true
    return 1
}

function scale_in_zero_trust_dpus() {
    local node_name="${1:-}"

    if [ "${DPF_DEPLOYMENT_MODE}" != "zero-trust" ]; then
        log [ERROR] "DPU scale-in requires DPF_DEPLOYMENT_MODE=zero-trust"
        return 1
    fi
    if [ -z "${node_name}" ]; then
        log [ERROR] "DPU scale-in requires DPU_NODE, for example: make scale-in-zt-dpus DPU_NODE=dpu-node-worker-2"
        return 1
    fi
    if [[ ! "${node_name}" =~ ^dpu-node-worker-([1-9][0-9]*)$ ]]; then
        log [ERROR] "DPU_NODE must be a DPUNode created by this automation, dpu-node-worker-<N>: ${node_name}"
        return 1
    fi
    local host="${BASH_REMATCH[1]}"

    get_kubeconfig
    wait_for_dpf_provisioning_api

    local desired current
    desired=$(list_zero_trust_host_dpu_bmc_ips "${host}" | sort)
    if oc get dpunodes.provisioning.dpu.nvidia.com "${node_name}" \
        -n dpf-operator-system &>/dev/null; then
        current=$(zero_trust_dpunode_bmc_ips "${node_name}") || return 1
        if [ -n "${desired}" ] && [ "${current}" = "${desired}" ]; then
            log [ERROR] "DPUNode ${node_name} still matches WORKER_${host}_DPU_BMC_IPS"
            log [ERROR] "Remove or change WORKER_${host}_DPU_BMC_IPS, regenerate .env, and rerun scale-in"
            return 1
        fi

        log [INFO] "Removing ${node_name} from the Zero Trust DPUDeployment selector"
        oc label dpunodes.provisioning.dpu.nvidia.com "${node_name}" \
            -n dpf-operator-system \
            feature.node.kubernetes.io/dpu-enabled-
        wait_for_zero_trust_dpu_removal "${node_name}" || return 1

        log [INFO] "Deleting DPUNode ${node_name}"
        oc delete dpunodes.provisioning.dpu.nvidia.com "${node_name}" \
            -n dpf-operator-system \
            --ignore-not-found \
            --timeout=10m
    else
        log [INFO] "DPUNode ${node_name} is already absent"
    fi

    # An attached DPUDevice keeps its DPUNode label after the DPUNode is gone.
    # Deleting it lets discovery recreate it unattached.
    log [INFO] "Deleting the DPUDevices attached to ${node_name}"
    oc delete dpudevices.provisioning.dpu.nvidia.com \
        -n dpf-operator-system \
        -l "provisioning.dpu.nvidia.com/dpunode-name=${node_name}" \
        --ignore-not-found \
        --timeout=10m

    if [ -n "${desired}" ]; then
        log [INFO] "WORKER_${host}_DPU_BMC_IPS still lists DPUs; run 'make scale-out-zt-dpus' to recreate ${node_name}"
    fi
    log [INFO] "Zero Trust ${node_name} scale-in completed"
}

function deploy_argocd() {
    log [INFO] "Deploying GitOps operator..."

    # Ensure kubeconfig is set and accessible
    get_kubeconfig

    if ! oc get subscription openshift-gitops-operator -n openshift-gitops-operator &>/dev/null; then
        log [INFO] "Installing GitOps operator..."
        mkdir -p "$GENERATED_DIR"
        process_template \
            "${MANIFESTS_DIR}/gitops-operator/subscription.yaml" \
            "$GENERATED_DIR/gitops-operator-subscription.yaml" \
            "<GITOPS_OPERATOR_CHANNEL>" "$GITOPS_OPERATOR_CHANNEL"
        apply_manifest "$GENERATED_DIR/gitops-operator-subscription.yaml"

        # Prefer CSV readiness over pod label matching for stability
        if ! retry 60 10 bash -c "oc get csv -n openshift-gitops-operator -o jsonpath='{.items[*].status.phase}' | grep -q Succeeded"; then
            log [ERROR] "Timeout: GitOps operator CSV did not reach Succeeded"
            return 1
        fi
    else
        log [INFO] "GitOps operator already exists."
    fi
    
    wait_for_pods "openshift-gitops-operator" "control-plane=gitops-operator" 60 10

    log [INFO] "Creating ArgoCD instance..."
    # Ensure target namespace exists before applying CR
    oc get ns dpf-operator-system &>/dev/null || oc create ns dpf-operator-system

    local argocd_manifest="${MANIFESTS_DIR}/gitops-operator/argocd.yaml"
    apply_manifest "${argocd_manifest}"
    wait_for_pods "dpf-operator-system" "app.kubernetes.io/name=argocd-application-controller" 60 10

    log [INFO] "GitOps operator deployment complete!"
}

function deploy_maintenance_operator() {
    log [INFO] "Deploying Maintenance Operator..."
    
    # Check if Maintenance Operator is already installed
    if check_helm_release_exists "dpf-operator-system" "maintenance-operator"; then
        log [INFO] "Skipping Maintenance Operator deployment."
        return 0
    fi
    
    # Ensure helm is installed
    ensure_helm_installed
    
    # Install Maintenance Operator
    log [INFO] "Installing Maintenance Operator chart..."
    helm upgrade --install maintenance-operator oci://ghcr.io/mellanox/maintenance-operator-chart \
        --namespace dpf-operator-system \
        --create-namespace \
        --disable-openapi-validation \
        --version ${MAINTENANCE_OPERATOR_VERSION} \
        --values "${HELM_CHARTS_DIR}/maintenance-operator-values.yaml" \
        --wait
    
    log [INFO] "Maintenance Operator deployment complete!"
}

function deploy_maintenance_operator_for_profile() {
    if [ "${DPF_DEPLOYMENT_MODE}" = "zero-trust" ]; then
        log "INFO" "Skipping Maintenance Operator deployment for Zero Trust with nodeEffect.noEffect"
        return 0
    fi

    deploy_maintenance_operator
}

function apply_dpf() {
    log "INFO" "Starting DPF deployment sequence..."
    log "INFO" "Provided kubeconfig ${KUBECONFIG}"
    
    get_kubeconfig
    
    # Verify cluster is accessible before any deployments
    log "INFO" "Verifying cluster accessibility..."
    if ! oc cluster-info &>/dev/null; then
        log "ERROR" "Cluster is not accessible. Cannot proceed with DPF deployment."
        log "ERROR" "Please ensure the cluster is running and accessible."
        log "ERROR" "For SNO: Check if cluster VMs are running with: virsh list --all"
        return 1
    fi
    log "INFO" "Cluster is accessible, proceeding with DPF deployment..."

    deploy_argocd
    deploy_maintenance_operator_for_profile

    if [ "${DPF_DEPLOYMENT_MODE}" != "zero-trust" ]; then
        log "INFO" "Enabling IP forwarding for OVN Kubernetes..."
        oc patch network.operator.openshift.io cluster --type=merge -p \
        '{"spec":{"defaultNetwork":{ "ovnKubernetesConfig":{"gatewayConfig":{"ipForwarding":"Global"}}}}}'
    fi

    deploy_nfd
    apply_namespaces
    deploy_cert_manager

    # Install/upgrade DPF Operator using helm (idempotent operation)
    log "INFO" "Installing/upgrading DPF Operator to $DPF_VERSION..."
    
    # Validate DPF_VERSION is set
    if [ -z "$DPF_VERSION" ]; then
        log "ERROR" "DPF_VERSION is not set. Please set it in env.sh or as environment variable"
        return 1
    fi
    
    # Validate required DPF_PULL_SECRET exists
    if [ ! -f "$DPF_PULL_SECRET" ]; then
        log "ERROR" "DPF_PULL_SECRET file not found: $DPF_PULL_SECRET"
        log "ERROR" "Please ensure the pull secret file exists and contains valid NGC credentials"
        return 1
    fi
    
    # Authenticate helm with NGC registry using pull secret
    NGC_USERNAME=$(jq -r '.auths."nvcr.io".username // empty' "$DPF_PULL_SECRET" 2>/dev/null)
    NGC_PASSWORD=$(jq -r '.auths."nvcr.io".password // empty' "$DPF_PULL_SECRET" 2>/dev/null)
    
    # Validate credentials were extracted (check for empty or 'null' string)
    if [ -z "$NGC_USERNAME" ] || [ -z "$NGC_PASSWORD" ] || [ "$NGC_USERNAME" = "null" ] || [ "$NGC_PASSWORD" = "null" ]; then
        log "ERROR" "Failed to extract NGC credentials from pull secret. Please check the file format."
        return 1
    fi
    log "INFO" "Authenticating helm with NGC registry..."
    # Use stdin to avoid password in process list
    echo "$NGC_PASSWORD" | helm registry login nvcr.io --username "$NGC_USERNAME" --password-stdin >/dev/null 2>&1 || {
        log "ERROR" "Failed to authenticate with NGC registry. Please check your pull secret credentials."
        return 1
    }
    
    # Determine chart URL and args based on format
    if [[ "$DPF_HELM_REPO_URL" == oci://* ]]; then
        # OCI registry format (v25.7+)
        CHART_URL="${DPF_HELM_REPO_URL}/dpf-operator"
        HELM_ARGS="--version ${DPF_VERSION}"
    elif [[ "$DPF_HELM_REPO_URL" == *"helm.ngc.nvidia.com"* ]]; then
        # NGC Helm repository format (v25.7.1+)
        log "INFO" "Adding NGC Helm repository..."
        helm repo add nvidia-doca "${DPF_HELM_REPO_URL}" --force-update >/dev/null 2>&1 || {
            log "ERROR" "Failed to add NGC Helm repository"
            return 1
        }
        helm repo update nvidia-doca >/dev/null 2>&1 || {
            log "ERROR" "Failed to update NGC Helm repository index"
            return 1
        }
        CHART_URL="nvidia-doca/dpf-operator"
        HELM_ARGS="--version ${DPF_VERSION}"
    else
        # Legacy NGC format (v25.4 and older - direct .tgz URL)
        CHART_URL="${DPF_HELM_REPO_URL}-${DPF_VERSION}.tgz"
        HELM_ARGS=""
    fi

    # Install without --wait for immediate feedback
    if helm upgrade --install dpf-operator \
        "${CHART_URL}" \
        ${HELM_ARGS} \
        --namespace dpf-operator-system \
        --create-namespace \
        --disable-openapi-validation \
        --values "${HELM_CHARTS_DIR}/dpf-operator-values.yaml"; then
        
        log "INFO" "Helm release 'dpf-operator' deployed successfully"
        log "INFO" "DPF Operator deployment initiated. Use 'oc get pods -n dpf-operator-system' to monitor progress."
    else
        log "ERROR" "Helm deployment failed"
        return 1
    fi

    log [INFO] "Waiting for the DPF Operator before applying custom resources..."
    wait_for_pods "dpf-operator-system" "dpu.nvidia.com/component=dpf-operator-controller-manager" 60 5
    
    apply_remaining
    configure_zero_trust_bfb_registry_endpoint
    deploy_hosted_cluster

    wait_for_pods "dpf-operator-system" "dpu.nvidia.com/component=dpf-operator-controller-manager" 30 5
    wait_for_dpf_provisioning_api
    if [ "${DPF_DEPLOYMENT_MODE}" = "zero-trust" ]; then
        configure_zero_trust_dpu_inventory
    fi

    log [INFO] "DPF deployment complete"
}

# =============================================================================
# Undeploy functions (reverse of deploy, for reset-to-base-cluster)
# =============================================================================

function undeploy_metallb() {
    log "INFO" "Removing MetalLB..."

    get_kubeconfig

    # Delete MetalLB CR instances
    local cr_deleted=true
    if oc get metallb -n openshift-operators metallb &>/dev/null 2>&1; then
        log "INFO" "Deleting MetalLB CR..."
        if ! oc delete metallb -n openshift-operators metallb --ignore-not-found --timeout=120s; then
            log "WARN" "MetalLB CR deletion timed out; keeping operator running so the controller can finish"
            cr_deleted=false
        fi
    else
        log "INFO" "MetalLB CR not found"
    fi

    # Remove OLM operator only if the CR is gone
    if [[ "$cr_deleted" == "true" ]]; then
        delete_olm_operator "openshift-operators" "metallb-operator"
    fi

    # Delete metallb-system namespace (created by operator, not cleaned up by CSV removal)
    if oc get namespace metallb-system &>/dev/null 2>&1; then
        log "INFO" "Deleting metallb-system namespace..."
        oc delete namespace metallb-system --ignore-not-found --timeout=180s || {
            log "WARN" "Failed to delete metallb-system namespace"
        }
    fi

    log "INFO" "MetalLB removal complete"
}

function undeploy_nfd() {
    log "INFO" "Removing NFD..."

    get_kubeconfig

    # Delete NodeFeatureDiscovery CR
    local cr_deleted=true
    if oc get nodefeaturediscovery -n openshift-nfd &>/dev/null 2>&1; then
        log "INFO" "Deleting NodeFeatureDiscovery CRs..."
        if ! oc delete nodefeaturediscovery --all -n openshift-nfd --ignore-not-found --timeout=120s; then
            log "WARN" "NFD CR deletion timed out; keeping operator running so the controller can finish"
            cr_deleted=false
        fi
    else
        log "INFO" "No NodeFeatureDiscovery CRs found"
    fi

    # Remove OLM operator only if the CR is gone
    if [[ "$cr_deleted" == "true" ]]; then
        delete_olm_operator "openshift-nfd" "nfd"
    fi

    # Delete namespace
    if oc get namespace openshift-nfd &>/dev/null 2>&1; then
        log "INFO" "Deleting openshift-nfd namespace..."
        oc delete namespace openshift-nfd --ignore-not-found --timeout=180s || {
            log "WARN" "Failed to delete openshift-nfd namespace"
        }
    fi

    log "INFO" "NFD removal complete"
}

function undeploy_argocd() {
    log "INFO" "Removing GitOps operator and ArgoCD..."

    get_kubeconfig

    # Delete ArgoCD CR from dpf-operator-system
    local cr_deleted=true
    if oc get argocd -n dpf-operator-system &>/dev/null 2>&1; then
        log "INFO" "Deleting ArgoCD CR from dpf-operator-system..."
        if ! oc delete argocd --all -n dpf-operator-system --ignore-not-found --timeout=120s; then
            log "WARN" "ArgoCD CR deletion timed out; keeping operator running so the controller can finish"
            cr_deleted=false
        fi
    else
        log "INFO" "No ArgoCD CRs found in dpf-operator-system"
    fi

    # Remove OLM operator only if the CR is gone
    if [[ "$cr_deleted" == "true" ]]; then
        delete_olm_operator "openshift-gitops-operator" "openshift-gitops-operator"
    fi

    # Delete the GitOps operator namespace
    if oc get namespace openshift-gitops-operator &>/dev/null 2>&1; then
        log "INFO" "Deleting openshift-gitops-operator namespace..."
        oc delete namespace openshift-gitops-operator --ignore-not-found --timeout=180s || {
            log "WARN" "Failed to delete openshift-gitops-operator namespace"
        }
    fi

    # Delete the openshift-gitops namespace (created by the operator for default instance)
    if oc get namespace openshift-gitops &>/dev/null 2>&1; then
        log "INFO" "Deleting openshift-gitops namespace..."
        oc delete namespace openshift-gitops --ignore-not-found --timeout=180s || {
            log "WARN" "Failed to delete openshift-gitops namespace"
        }
    fi

    log "INFO" "GitOps operator removal complete"
}

function undeploy_maintenance_operator() {
    log "INFO" "Removing Maintenance Operator..."

    get_kubeconfig
    ensure_helm_installed

    if helm list -n dpf-operator-system | grep -q "^maintenance-operator[[:space:]]"; then
        helm uninstall maintenance-operator -n dpf-operator-system --wait || {
            log "WARN" "Failed to uninstall maintenance-operator helm release"
        }
        log "INFO" "Maintenance Operator helm release uninstalled"
    else
        log "INFO" "Maintenance Operator helm release not found"
    fi

    log "INFO" "Maintenance Operator removal complete"
}

function undeploy_cert_manager() {
    log "INFO" "Removing cert-manager..."

    get_kubeconfig

    local cert_manager_file="$GENERATED_DIR/openshift-cert-manager.yaml"
    if [ -f "$cert_manager_file" ]; then
        log "INFO" "Deleting cert-manager resources from generated manifest..."
        oc delete -f "$cert_manager_file" --ignore-not-found --timeout=120s || {
            log "WARN" "Failed to delete cert-manager resources"
        }
    fi

    # Delete cert-manager namespace
    if oc get namespace cert-manager &>/dev/null 2>&1; then
        log "INFO" "Deleting cert-manager namespace..."
        oc delete namespace cert-manager --ignore-not-found --timeout=180s || {
            log "WARN" "Failed to delete cert-manager namespace"
        }
    fi

    log "INFO" "cert-manager removal complete"
}

function undeploy_hypershift() {
    log "INFO" "Removing HyperShift operator..."

    get_kubeconfig

    # Check if HostedCluster is still being deleted
    if oc get hostedcluster -n "${CLUSTERS_NAMESPACE}" &>/dev/null 2>&1; then
        log "WARN" "HostedCluster still exists; skipping HyperShift removal so the controller can finish"
        return 1
    fi

    case "${HYPERSHIFT_INSTALL_METHOD}" in
        binary)
            log "INFO" "Removing HyperShift operator (binary method)..."
            if oc get deployment -n hypershift operator &>/dev/null 2>&1; then
                if command -v hypershift &>/dev/null; then
                    hypershift install --render 2>/dev/null | oc delete -f - --ignore-not-found || {
                        log "WARN" "Failed to remove HyperShift via rendered manifests"
                    }
                else
                    log "WARN" "hypershift binary not found; deleting namespace directly"
                fi
                if oc get namespace hypershift &>/dev/null 2>&1; then
                    oc delete namespace hypershift --ignore-not-found --timeout=180s || {
                        log "WARN" "Failed to delete hypershift namespace"
                    }
                fi
            else
                log "INFO" "HyperShift operator not found"
            fi
            ;;
        mce)
            log "INFO" "Removing HyperShift via MCE..."
            local mce_name
            mce_name=$(oc get multiclusterengine -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)
            if [ -n "${mce_name}" ]; then
                oc patch multiclusterengine "${mce_name}" --type=merge \
                    -p '{"spec":{"overrides":{"components":[{"name":"hypershift","enabled":false}]}}}' || {
                    log "WARN" "Failed to disable hypershift on MCE"
                }
                log "INFO" "Deleting MultiClusterEngine ${mce_name}..."
                oc delete multiclusterengine "${mce_name}" --ignore-not-found --timeout=300s || {
                    log "WARN" "Failed to delete MultiClusterEngine CR"
                }
            fi
            delete_olm_operator "multicluster-engine" "multicluster-engine"
            if oc get namespace multicluster-engine &>/dev/null 2>&1; then
                oc delete namespace multicluster-engine --ignore-not-found --timeout=180s || {
                    log "WARN" "Failed to delete multicluster-engine namespace"
                }
            fi
            ;;
    esac

    log "INFO" "HyperShift removal complete"
}

function undeploy_hosted_cluster() {
    log "INFO" "Removing hosted cluster and DPF HCP provisioner..."

    get_kubeconfig
    ensure_helm_installed

    # Uninstall dpu-worker-config before deleting its namespace
    if helm list -n "${DPF_HCP_PROVISIONER_OPERATOR_NAMESPACE}" | grep -q "^dpu-worker-config[[:space:]]"; then
        log "INFO" "Uninstalling dpu-worker-config helm release..."
        helm uninstall dpu-worker-config -n "${DPF_HCP_PROVISIONER_OPERATOR_NAMESPACE}" --wait || {
            log "WARN" "Failed to uninstall dpu-worker-config helm release"
        }
    else
        log "INFO" "dpu-worker-config helm release not found"
    fi

    # Delete DPFHCPProvisioner CRs (cascades to HostedCluster deletion via the provisioner controller)
    if oc get dpfhcpprovisioner -n "${CLUSTERS_NAMESPACE}" &>/dev/null 2>&1; then
        log "INFO" "Deleting DPFHCPProvisioner CRs..."
        oc delete dpfhcpprovisioner --all -n "${CLUSTERS_NAMESPACE}" --ignore-not-found --timeout=600s || {
            log "WARN" "DPFHCPProvisioner CR deletion timed out"
        }
    fi

    # Wait for HostedCluster to be cleaned up by the provisioner controller
    if oc get hostedcluster -n "${CLUSTERS_NAMESPACE}" &>/dev/null 2>&1; then
        log "INFO" "Waiting for HostedCluster resources to be deleted..."
        oc wait --for=delete hostedcluster --all -n "${CLUSTERS_NAMESPACE}" --timeout=600s || {
            log "WARN" "Timeout waiting for HostedCluster deletion"
        }
    fi

    # Remove the rest of the HCP provisioner operator (secrets, helm, CRDs, namespace)
    delete_dpf_hcp_provisioner_operator

    # Clean up hosted cluster kubeconfig
    local kubeconfig_file="${HOSTED_CLUSTER_NAME}.kubeconfig"
    if [ -f "${kubeconfig_file}" ]; then
        log "INFO" "Removing hosted cluster kubeconfig file..."
        rm -f "${kubeconfig_file}"
    fi

    # Clean up clusters namespace if empty
    if oc get namespace "${CLUSTERS_NAMESPACE}" &>/dev/null 2>&1; then
        local resource_count
        resource_count=$(oc get all -n "${CLUSTERS_NAMESPACE}" --no-headers 2>/dev/null | wc -l)
        if [ "${resource_count}" -eq 0 ]; then
            log "INFO" "Deleting empty ${CLUSTERS_NAMESPACE} namespace..."
            oc delete namespace "${CLUSTERS_NAMESPACE}" --ignore-not-found --timeout=180s || {
                log "WARN" "Failed to delete ${CLUSTERS_NAMESPACE} namespace"
            }
        else
            log "INFO" "Namespace ${CLUSTERS_NAMESPACE} still has ${resource_count} resources; not deleting"
        fi
    fi

    log "INFO" "Hosted cluster removal complete"
}

function undeploy_dpf() {
    log "INFO" "Removing DPF operator..."

    get_kubeconfig
    ensure_helm_installed

    # Delete generated CRs (DPFOperatorConfig, etc.)
    log "INFO" "Deleting generated DPF manifests..."
    for file in "$GENERATED_DIR"/*.yaml; do
        if [ -f "$file" ] && \
           [[ ! "$file" =~ .*(-ns)\.yaml$ ]] && \
           [[ ! "$file" =~ .*(-crd)\.yaml$ ]] && \
           [[ "$file" != "$GENERATED_DIR/cert-manager-manifests.yaml" ]]; then
            log "INFO" "Deleting resources from $(basename "$file")..."
            oc delete -f "$file" --ignore-not-found --timeout=60s || {
                log "WARN" "Failed to delete resources from $(basename "$file")"
            }
        fi
    done

    # Uninstall DPF operator helm release
    log "INFO" "Uninstalling DPF Operator helm release..."
    if helm list -n dpf-operator-system | grep -q "^dpf-operator[[:space:]]"; then
        helm uninstall dpf-operator -n dpf-operator-system --wait || {
            log "WARN" "Failed to uninstall dpf-operator helm release"
        }
        log "INFO" "DPF Operator helm release uninstalled"
    else
        log "INFO" "dpf-operator helm release not found"
    fi

    # Undo IP forwarding patch (restore default Restricted for host-trusted mode)
    if [ "${DPF_DEPLOYMENT_MODE}" != "zero-trust" ]; then
        log "INFO" "Restoring IP forwarding to Restricted..."
        oc patch network.operator.openshift.io cluster --type=merge -p \
            '{"spec":{"defaultNetwork":{"ovnKubernetesConfig":{"gatewayConfig":{"ipForwarding":"Restricted"}}}}}' || {
            log "WARN" "Failed to restore IP forwarding setting"
        }
    fi

    # Delete dpf-operator-system namespace
    if oc get namespace dpf-operator-system &>/dev/null 2>&1; then
        log "INFO" "Deleting dpf-operator-system namespace..."
        oc delete namespace dpf-operator-system --ignore-not-found --timeout=300s || {
            log "WARN" "Failed to delete dpf-operator-system namespace"
        }
    fi

    log "INFO" "DPF operator removal complete"
}

function delete_dpf_hcp_provisioner_operator() {
    # Remove DPF HCP Provisioner Operator and all related resources
    log "INFO" "Removing DPF HCP Provisioner Operator..."

    get_kubeconfig

    # Ensure helm is installed
    ensure_helm_installed

    # Delete DPFHCPProvisioner CR instances (if any exist)
    log "INFO" "Deleting DPFHCPProvisioner custom resources..."
    if oc get dpfhcpprovisioner -n "${CLUSTERS_NAMESPACE}" &>/dev/null 2>&1; then
        if ! oc delete dpfhcpprovisioner --all -n "${CLUSTERS_NAMESPACE}" --ignore-not-found --timeout=600s; then
            log "ERROR" "Failed to delete DPFHCPProvisioner CRs. Exiting..."
            return 1
        fi
    else
        log "INFO" "No DPFHCPProvisioner CRs found in ${CLUSTERS_NAMESPACE}"
    fi

    # Delete DPFHCPProvisionerConfig CR (after provisioner CRs, before CRD)
    log "INFO" "Deleting DPFHCPProvisionerConfig CR..."
    if oc get dpfhcpprovisionerconfig default &>/dev/null 2>&1; then
        if ! oc delete dpfhcpprovisionerconfig default --ignore-not-found --timeout=60s; then
            log "ERROR" "Failed to delete DPFHCPProvisionerConfig CR. Exiting..."
            return 1
        fi
    else
        log "INFO" "No DPFHCPProvisionerConfig CR found"
    fi

    # Delete secrets created for DPFHCPProvisioner in clusters namespace
    log "INFO" "Deleting DPFHCPProvisioner secrets from ${CLUSTERS_NAMESPACE}..."
    oc delete secret -n "${CLUSTERS_NAMESPACE}" "${DPFHCPPROVISIONER_PULL_SECRET_NAME}" --ignore-not-found || {
        log "WARN" "Failed to delete secret ${DPFHCPPROVISIONER_PULL_SECRET_NAME} - it may not exist or there may be permission issues"
    }
    oc delete secret -n "${CLUSTERS_NAMESPACE}" "${DPFHCPPROVISIONER_SSH_SECRET_NAME}" --ignore-not-found || {
        log "WARN" "Failed to delete secret ${DPFHCPPROVISIONER_SSH_SECRET_NAME} - it may not exist or there may be permission issues"
    }

    # Uninstall helm release
    log "INFO" "Uninstalling DPF HCP Provisioner Operator helm release..."
    if helm list -n "${DPF_HCP_PROVISIONER_OPERATOR_NAMESPACE}" | grep -q "^dpf-hcp-provisioner-operator[[:space:]]"; then
        helm uninstall dpf-hcp-provisioner-operator -n "${DPF_HCP_PROVISIONER_OPERATOR_NAMESPACE}" --wait || {
            log "WARN" "Failed to uninstall helm release dpf-hcp-provisioner-operator"
        }
        log "INFO" "Helm release uninstalled successfully"
    else
        log "INFO" "Helm release dpf-hcp-provisioner-operator not found"
    fi

    # Delete the CRDs
    log "INFO" "Deleting DPFHCPProvisionerConfig CRD..."
    oc delete crd dpfhcpprovisionerconfigs.provisioning.dpu.hcp.io --ignore-not-found --timeout=600s || {
        log "WARN" "Failed to delete DPFHCPProvisionerConfig CRD, it may have finalizers or dependent resources"
    }
    log "INFO" "Deleting DPFHCPProvisioner CRD..."
    oc delete crd dpfhcpprovisioners.provisioning.dpu.hcp.io --ignore-not-found --timeout=600s || {
        log "WARN" "Failed to delete DPFHCPProvisioner CRD, it may have finalizers or dependent resources"
    }

    # Delete the operator namespace (helm uninstall does not delete namespaces)
    log "INFO" "Deleting DPF HCP Provisioner Operator namespace ${DPF_HCP_PROVISIONER_OPERATOR_NAMESPACE}..."
    if oc get namespace "${DPF_HCP_PROVISIONER_OPERATOR_NAMESPACE}" &>/dev/null 2>&1; then
        oc delete namespace "${DPF_HCP_PROVISIONER_OPERATOR_NAMESPACE}" --ignore-not-found --timeout=180s || {
            log "WARN" "Failed to delete namespace ${DPF_HCP_PROVISIONER_OPERATOR_NAMESPACE}, it may have finalizers or remaining resources"
        }
    else
        log "INFO" "Namespace ${DPF_HCP_PROVISIONER_OPERATOR_NAMESPACE} not found"
    fi

    log "INFO" "DPF HCP Provisioner Operator removal complete"
    log "INFO" "Note: The ${CLUSTERS_NAMESPACE} namespace was not deleted as it may contain other resources"
}

# -----------------------------------------------------------------------------
# Command dispatcher
# -----------------------------------------------------------------------------
function main() {
    local command=$1
    shift

    log [INFO] "Executing command: $command"
    case "$command" in
            deploy-nfd)
                deploy_nfd
                ;;
            deploy-metallb)
                deploy_metallb
                ;;
            deploy-argocd)
                deploy_argocd
                ;;
            deploy-maintenance-operator)
                deploy_maintenance_operator
                ;;
            apply-dpf)
                apply_dpf
                ;;
            scale-out-zero-trust-dpus)
                scale_out_zero_trust_dpus
                ;;
            scale-in-zero-trust-dpus)
                scale_in_zero_trust_dpus "$@"
                ;;
            deploy-hypershift)
                deploy_hypershift
                ;;
            deploy-dpfhcp|deploy-dpf-hcp-provisioner-operator)
                deploy_dpfhcp
                ;;
            deploy-hosted-cluster)
                create_hosted_cluster
                ;;
            delete-dpf-hcp-provisioner-operator)
                delete_dpf_hcp_provisioner_operator
                ;;
            create-dpfhcpprovisioner-secrets)
                create_dpfhcpprovisioner_secrets
                ;;
            create-dpfhcpprovisioner-cr)
                create_dpfhcpprovisioner_cr
                ;;
            undeploy-dpf)
                undeploy_dpf
                ;;
            undeploy-hosted-cluster)
                undeploy_hosted_cluster
                ;;
            undeploy-metallb)
                undeploy_metallb
                ;;
            undeploy-nfd)
                undeploy_nfd
                ;;
            undeploy-argocd)
                undeploy_argocd
                ;;
            undeploy-maintenance-operator)
                undeploy_maintenance_operator
                ;;
            undeploy-cert-manager)
                undeploy_cert_manager
                ;;
            undeploy-hypershift)
                undeploy_hypershift
                ;;
            *)
                log [INFO] "Unknown command: $command"
                log [INFO] "Available commands: deploy-nfd, deploy-metallb, deploy-argocd, deploy-maintenance-operator, apply-dpf, scale-out-zero-trust-dpus, scale-in-zero-trust-dpus, deploy-hypershift, deploy-dpfhcp, deploy-hosted-cluster, deploy-dpf-hcp-provisioner-operator, delete-dpf-hcp-provisioner-operator, create-dpfhcpprovisioner-secrets, create-dpfhcpprovisioner-cr, undeploy-dpf, undeploy-hosted-cluster, undeploy-hypershift, undeploy-metallb, undeploy-nfd, undeploy-argocd, undeploy-maintenance-operator, undeploy-cert-manager"
                exit 1
                ;;
        esac
}

# If script is executed directly (not sourced), run the main function
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
    if [ $# -lt 1 ]; then
        log [INFO] "Usage: $0 <command> [arguments...]"
        exit 1
    fi
    
    main "$@"
fi
