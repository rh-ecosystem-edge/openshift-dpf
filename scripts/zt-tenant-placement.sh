#!/usr/bin/env bash
# Worker allocation for tenant deployment. Uses the management kubeconfig.

tenant_worker_annotation=openshift-dpf.io/zt-tenant-workers

build_tenant_worker_plan() {
    local worker name bmc_var mac_var dpu_ips
    while IFS= read -r worker; do
        name="$(zt_tenant_worker_name "${worker}")"
        bmc_var="WORKER_${worker}_BMC_IP"
        mac_var="WORKER_${worker}_BOOT_MAC"
        dpu_ips="$(list_zero_trust_host_dpu_bmc_ips "${worker}" | sort | jq -Rn '[inputs]')" || return 1
        jq -cn --arg worker "${worker}" --arg name "${name}" \
            --arg bmc "${!bmc_var}" --arg mac "${!mac_var}" --argjson dpuIPs "${dpu_ips}" \
            '{worker: $worker, name: $name, bmc: $bmc, mac: ($mac | ascii_downcase), dpuIPs: $dpuIPs}' || return 1
    done < <(list_zt_tenant_workers)
}

check_tenant_dpu_workers() {
    local inventory host_bmcs worker node name bmc ips ip
    inventory="$(oc get dpunodes.provisioning.dpu.nvidia.com,dpudevices.provisioning.dpu.nvidia.com,dpus.provisioning.dpu.nvidia.com \
        -n dpf-operator-system -o json)" || return 1
    host_bmcs="$(oc get configmap custom-reboot-script -n dpf-operator-system \
        -o jsonpath='{.data.host-bmc-addresses}')" || return 1

    while IFS=$'\t' read -r worker name bmc ips; do
        node="$(zero_trust_dpu_node_name "${worker}")"
        if ! grep -Fxq "${node}=${bmc}" <<< "${host_bmcs}"; then
            log "ERROR" "WORKER_${worker}_BMC_IP (${bmc}) does not match the live DPF host BMC mapping for ${node}"
            return 1
        fi
        for ip in ${ips}; do
            if ! jq -e --arg node "${node}" --arg cluster "${HOSTED_CLUSTER_NAME}" --arg ip "${ip}" '
                [.items[] | select(.kind == "DPUDevice" and .spec.bmcIp == $ip)] as $devices
                | ($devices | length) == 1 and
                  any(.items[]; .kind == "DPUNode" and .metadata.name == $node and
                      .metadata.deletionTimestamp == null and any(.spec.dpus[]?; .name == $devices[0].metadata.name)) and
                  any(.items[]; .kind == "DPU" and .spec.dpuNodeName == $node and
                      .spec.dpuDeviceName == $devices[0].metadata.name and .spec.cluster.name == $cluster and
                      .metadata.deletionTimestamp == null and .status.phase == "Ready" and
                      any(.status.conditions[]?; .type == "Ready" and .status == "True") and
                      any(.status.operationalConditions[]?; .type == "OperationalReady" and .status == "True"))
            ' <<< "${inventory}" >/dev/null; then
                log "ERROR" "WORKER_${worker} (${name}) needs DPU BMC ${ip} attached to ${node} and Ready and Operational in ${HOSTED_CLUSTER_NAME}"
                log "INFO" "If ${name} is powered off, power it on through BMC ${bmc}. Wait for its DPU to be Ready and Operational, then retry."
                return 1
            fi
        done
        log "INFO" "WORKER_${worker} (${name}): DPU inventory and readiness verified in ${HOSTED_CLUSTER_NAME}"
    done < <(jq -r '.[] | [.worker, .name, .bmc, (.dpuIPs | join(" "))] | @tsv' <<< "${tenant_worker_plan}")
}

get_tenant_agents() {
    # Assisted can still be disabled on a hub that only runs the DPU HostedCluster.
    local crd
    crd="$(oc get crd agents.agent-install.openshift.io --ignore-not-found -o name)" || return 1
    if [ -n "${crd}" ]; then
        oc get agents.agent-install.openshift.io "$@" -o json
    else
        printf '%s\n' '{"items":[]}'
    fi
}

tenant_agent_inventory_filter='
    def worker_matches_agent($worker):
        .status.inventory.bmcAddress == $worker.bmc or
        any(.status.inventory.interfaces[]?; (.macAddress // "" | ascii_downcase) == $worker.mac);
    def agent_available_to_tenant($ns; $tenant):
        .metadata.namespace == $ns and .metadata.deletionTimestamp == null and
        ((.spec.clusterDeploymentName.name // "") == "" or
         (.spec.clusterDeploymentName.name == $tenant and
          (.spec.clusterDeploymentName.namespace // $ns) == $ns));
'

tenant_hostedcluster_uid() {
    local cluster="$1" agent_ns uid
    agent_ns="$(zt_tenant_agent_namespace)"
    if ! uid="$(jq -er --arg agent_ns "${agent_ns}" '
        select(.metadata.deletionTimestamp == null and .spec.platform.type == "Agent" and
            .spec.platform.agent.agentNamespace == $agent_ns and
            all(.metadata.ownerReferences[]?; .kind != "DPFHCPProvisioner"))
        | .metadata.uid | select(type == "string" and length > 0)
    ' <<< "${cluster}")"; then
        log "ERROR" "HostedCluster ${CLUSTERS_NAMESPACE}/${ZT_TENANT_CLUSTER_NAME} is not an active Agent tenant in ${agent_ns}" >&2
        return 1
    fi
    printf '%s\n' "${uid}"
}

check_tenant_cluster_and_nodepool_names() {
    local mode="$1" clusters conflict agent_ns
    agent_ns="$(zt_tenant_agent_namespace)"
    clusters="$(oc get hostedclusters.hypershift.openshift.io,nodepools.hypershift.openshift.io -A -o json)" || return 1
    conflict="$(jq -r --arg ns "${CLUSTERS_NAMESPACE}" --arg agent_ns "${agent_ns}" \
        --arg tenant "${ZT_TENANT_CLUSTER_NAME}" --arg pool "${ZT_TENANT_NODEPOOL_NAME}" --arg mode "${mode}" '
        .items[] | select(
            (.kind == "HostedCluster" and (
                ($mode == "add" and .metadata.name == $tenant) or
                (.spec.platform.agent.agentNamespace == $agent_ns and
                    (.metadata.namespace != $ns or .metadata.name != $tenant)))) or
            (.kind == "NodePool" and .metadata.namespace == $ns and (
                ($mode == "add" and (.metadata.name == $pool or .spec.clusterName == $tenant)) or
                (.metadata.name == $pool and (.spec.clusterName != $tenant or
                    .spec.platform.type != "Agent" or .metadata.deletionTimestamp != null)))))
        | "\(.kind) \(.metadata.namespace)/\(.metadata.name)"
    ' <<< "${clusters}")" || return 1
    if [ -n "${conflict}" ]; then
        log "ERROR" "Tenant ${ZT_TENANT_CLUSTER_NAME} conflicts with existing ${conflict}. Choose a free tenant name or finish cleaning up the failed deployment."
        return 1
    fi
}

check_tenant_host_placement() {
    local reusable_uid="$1" ns hosts agents conflict
    ns="$(zt_tenant_agent_namespace)"
    hosts="$(oc get baremetalhosts.metal3.io -A -o json)" || return 1
    conflict="$(jq -r --arg ns "${ns}" --arg uid "${reusable_uid}" \
        --arg infraenv "${ZT_TENANT_INFRAENV_NAME}" --argjson workers "${tenant_worker_plan}" '
        .items[] as $host | $workers[] as $worker | $host
        | ((.spec.bmc.address // "") | sub("^.*://"; "") | sub("[/:].*$"; "")) as $bmc
        | (.spec.bootMACAddress // "" | ascii_downcase) as $mac
        | select($bmc == $worker.bmc or $mac == $worker.mac or
                 (.metadata.namespace == $ns and .metadata.name == $worker.name))
        | select(($uid != "" and .metadata.namespace == $ns and .metadata.name == $worker.name and
                  $bmc == $worker.bmc and $mac == $worker.mac and .metadata.deletionTimestamp == null and
                  .metadata.labels["infraenvs.agent-install.openshift.io"] == $infraenv) | not)
        | "WORKER_\($worker.worker) conflicts with BareMetalHost \(.metadata.namespace)/\(.metadata.name)"
    ' <<< "${hosts}")" || return 1
    if [ -n "${conflict}" ]; then
        log "ERROR" "${conflict}"
        return 1
    fi

    agents="$(get_tenant_agents -A)" || return 1
    conflict="$(jq -r --arg ns "${ns}" --arg tenant "${ZT_TENANT_CLUSTER_NAME}" \
        --argjson workers "${tenant_worker_plan}" "${tenant_agent_inventory_filter}"'
        .items[] as $agent | $workers[] as $worker | $agent
        | select(worker_matches_agent($worker) and (agent_available_to_tenant($ns; $tenant) | not))
        | "WORKER_\($worker.worker) conflicts with Agent \(.metadata.namespace)/\(.metadata.name)"
    ' <<< "${agents}")" || return 1
    if [ -n "${conflict}" ]; then
        log "ERROR" "${conflict}"
        return 1
    fi
}

# Reserve the physical BMC with an atomic create before submitting any BMH.
# Kubernetes garbage-collects the reservation when its HostedCluster is deleted.
tenant_worker_reservations() {
    local action="$1" uid="$2" name bmc current error
    while IFS= read -r bmc; do
        name="zt-tenant-host-${bmc//./-}"
        if [ "${action}" = create ]; then
            error="$(jq -n --arg name "${name}" --arg ns "${CLUSTERS_NAMESPACE}" \
                --arg cluster "${ZT_TENANT_CLUSTER_NAME}" --arg uid "${uid}" '
                {apiVersion: "v1", kind: "ConfigMap", immutable: true,
                 metadata: {name: $name, namespace: $ns, ownerReferences: [
                    {apiVersion: "hypershift.openshift.io/v1beta1", kind: "HostedCluster", name: $cluster, uid: $uid}
                 ]}}
            ' | oc create -f - 2>&1)" || true
        fi
        # Keep reservations in the owner's namespace for garbage collection,
        # and check the name across the management cluster before using a host.
        current="$(oc get configmaps -A --field-selector "metadata.name=${name}" -o json)" || return 1
        if ! jq -e --arg uid "${uid}" '
            all(.items[]; .metadata.deletionTimestamp == null and
                any(.metadata.ownerReferences[]?; .kind == "HostedCluster" and .uid == $uid))
        ' <<< "${current}" >/dev/null; then
            log "ERROR" "Host BMC ${bmc} is already reserved by another tenant or its reservation is being deleted"
            return 1
        fi
        if [ "${action}" = create ] && ! jq -e '.items | length == 1' <<< "${current}" >/dev/null; then
            log "ERROR" "Could not confirm the reservation for host BMC ${bmc}: ${error}"
            return 1
        fi
    done < <(jq -r 'sort_by(.bmc)[].bmc' <<< "${tenant_worker_plan}")
}

tenant_agent_names() {
    local ns="$1" agents
    agents="$(oc get agents.agent-install.openshift.io -n "${ns}" -o json)" || return 1
    jq -r --arg ns "${ns}" --arg tenant "${ZT_TENANT_CLUSTER_NAME}" \
        --argjson workers "${tenant_worker_plan}" "${tenant_agent_inventory_filter}"'
        .items as $agents | $workers[]
        | . as $worker
        | [$agents[] | select(worker_matches_agent($worker) and agent_available_to_tenant($ns; $tenant))]
        | select(length == 1) | .[0].metadata.name
    ' <<< "${agents}" | sort -u
}
