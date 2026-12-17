#!/bin/bash
# cleanup.sh - Full deployment and individual tenant teardown

set -e
set -o pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Run full clean-all: delete libvirt VMs, remove Assisted Installer state and generated
# files, then power off physical workers. VM deletion failure still runs cluster cleanup,
# skips worker shutoff, and returns the VM deletion exit code. Worker shutoff failure is
# logged and does not fail the script.
clean_all() {
    local vm_status=0

    log "INFO" "Destroying libvirt VMs (worker + control-plane; release VIPs, stop BMO)..."
    "${SCRIPT_DIR}/vm.sh" delete || vm_status=$?

    log "INFO" "Deleting Assisted Installer cluster and generated files..."
    "${SCRIPT_DIR}/cluster.sh" clean-all

    if [[ "${vm_status}" -ne 0 ]]; then
        log "ERROR" "VM deletion failed; skipping physical worker shutoff"
        return "${vm_status}"
    fi

    log "INFO" "Powering off physical workers via ipmitool..."
    if ! "${SCRIPT_DIR}/worker.sh" shutoff-all-workers; then
        log "WARN" "Physical worker shutoff failed"
    fi

    log "INFO" "Full cleanup complete"
}

check_remaining_tenant_resources() {
    local context="$1" tenant="$2" agent_ns="${3:-}" agents_crd remaining
    local resources=nodepools.hypershift.openshift.io,baremetalhosts.metal3.io,configmaps
    local -a hub=(oc --context="${context}" --request-timeout=15s)

    agents_crd="$("${hub[@]}" get crd agents.agent-install.openshift.io --ignore-not-found -o name)" || return 1
    if [ -n "${agents_crd}" ]; then
        resources+=,agents.agent-install.openshift.io
    fi
    remaining="$("${hub[@]}" get "${resources}" -A -o json | jq -r --arg tenant "${tenant}" --arg ns "${agent_ns}" '
        .items[] | select(
            (.kind == "NodePool" and .spec.clusterName == $tenant) or
            (.kind == "BareMetalHost" and
             (if $ns == "" then (.metadata.namespace | endswith("-" + $tenant)) else .metadata.namespace == $ns end) and
             ((.metadata.labels["infraenvs.agent-install.openshift.io"] // "") != "")) or
            (.kind == "Agent" and
             (.spec.clusterDeploymentName.name == $tenant or
              .metadata.labels["openshift-dpf.io/zt-tenant-cluster"] == $tenant)) or
            (.kind == "ConfigMap" and (.metadata.name | startswith("zt-tenant-host-")) and
             any(.metadata.ownerReferences[]?; .kind == "HostedCluster" and .name == $tenant)))
        | "\(.kind) \(.metadata.namespace)/\(.metadata.name)"
    ')" || return 1
    if [ -n "${remaining}" ]; then
        printf 'ERROR: HostedCluster %s is absent, but tenant resources remain:\n%s\n' "${tenant}" "${remaining}" >&2
        return 1
    fi
}

delete_zt_tenant_cluster() {
    local tenant="${TENANT_NAME:-}" context clusters matches cluster_ns agent_ns pools hosts
    local cluster_uid infra_id host_count infraenvs machines machine_selector reservations
    local -a hub resource_names

    if [ "${#tenant}" -gt 63 ] || [[ ! "${tenant}" =~ ^[a-z0-9]([-a-z0-9]*[a-z0-9])?$ ]]; then
        printf '%s\n' 'ERROR: Set TENANT_NAME to the tenant HostedCluster name, for example TENANT_NAME=tenant2' >&2
        return 1
    fi
    if ! context="$(oc config current-context)" ||
       ! oc --context="${context}" get hostedcontrolplanes.hypershift.openshift.io -A -o json |
           jq -e '.items | length > 0' >/dev/null; then
        printf '%s\n' 'ERROR: Could not find any HostedControlPlanes in the current oc context. Switch to the management cluster kubeconfig and retry.' >&2
        return 1
    fi
    hub=(oc --context="${context}")

    clusters="$("${hub[@]}" get hostedclusters.hypershift.openshift.io -A -o json)" || return 1
    matches="$(jq -c --arg tenant "${tenant}" '[.items[] | select(.metadata.name == $tenant)]' <<< "${clusters}")" || return 1
    case "$(jq 'length' <<< "${matches}")" in
        0)
            check_remaining_tenant_resources "${context}" "${tenant}" || return 1
            printf 'HostedCluster %s is already absent\n' "${tenant}"
            return 0
            ;;
        1) ;;
        *)
            printf 'ERROR: More than one HostedCluster is named %s in this management cluster\n' "${tenant}" >&2
            return 1
            ;;
    esac
    cluster_ns="$(jq -er '.[0].metadata.namespace' <<< "${matches}")" || return 1
    agent_ns="${cluster_ns}-${tenant}"
    if ! jq -e --arg ns "${agent_ns}" '
        .[0] | .spec.platform.type == "Agent" and .spec.platform.agent.agentNamespace == $ns and
        all(.metadata.ownerReferences[]?; .kind != "DPFHCPProvisioner")
    ' <<< "${matches}" >/dev/null; then
        printf 'ERROR: HostedCluster %s/%s must be an Agent tenant with dedicated namespace %s. DPF provisioner-owned clusters are protected.\n' \
            "${cluster_ns}" "${tenant}" "${agent_ns}" >&2
        return 1
    fi
    if ! jq -e --arg ns "${agent_ns}" '
        [.items[] | select(.spec.platform.agent.agentNamespace == $ns)] | length == 1
    ' <<< "${clusters}" >/dev/null; then
        printf 'ERROR: Agent namespace %s is shared by multiple HostedClusters\n' "${agent_ns}" >&2
        return 1
    fi

    cluster_uid="$(jq -er '.[0].metadata.uid | select(length > 0)' <<< "${matches}")" || return 1
    infra_id="$(jq -r '.[0].spec.infraID // empty' <<< "${matches}")" || return 1
    pools="$("${hub[@]}" -n "${cluster_ns}" get nodepools.hypershift.openshift.io -o json |
        jq -r --arg tenant "${tenant}" '.items[] | select(.spec.clusterName == $tenant) | .metadata.name')" || return 1
    hosts="$("${hub[@]}" -n "${agent_ns}" get baremetalhosts.metal3.io -o json)" || return 1
    host_count="$(jq -er '.items | arrays | length' <<< "${hosts}")" || return 1
    if [ "${host_count}" -gt 0 ]; then
        infraenvs="$("${hub[@]}" -n "${agent_ns}" get infraenvs.agent-install.openshift.io \
            -l hypershift.openshift.io/zt-tenant=true -o json)" || return 1
        hosts="$(jq -r --argjson infraenvs "${infraenvs}" '
            .items[] |
            .metadata.labels["infraenvs.agent-install.openshift.io"] as $name |
            if any($infraenvs.items[]; .metadata.name == $name) then
                .metadata.name
            else
                error("BareMetalHost " + .metadata.name + " does not reference a tenant InfraEnv")
            end
        ' <<< "${hosts}")" || return 1
    else
        hosts=""
    fi

    printf 'Deprovisioning tenant %s/%s in oc context %s\n' "${cluster_ns}" "${tenant}" "${context}"
    if [ -n "${infra_id}" ]; then
        # HyperShift uses the infrastructure ID as the Cluster API cluster name.
        machine_selector="cluster.x-k8s.io/cluster-name=${infra_id}"
        machines="$("${hub[@]}" -n "${agent_ns}" get machines.cluster.x-k8s.io \
            -l "${machine_selector}" -o name)" || return 1
        if [ -n "${machines}" ]; then
            mapfile -t resource_names <<< "${machines}"
            "${hub[@]}" -n "${agent_ns}" annotate "${resource_names[@]}" \
                machine.cluster.x-k8s.io/exclude-node-draining=true --overwrite || return 1
        fi
    fi

    # Keep the control plane and InfraEnv available while CAPI and Metal3 finalize their resources.
    if [ -n "${pools}" ]; then
        mapfile -t resource_names <<< "${pools}"
        "${hub[@]}" -n "${cluster_ns}" delete nodepools.hypershift.openshift.io "${resource_names[@]}" \
            --ignore-not-found --wait=true --timeout=30m || return 1
    fi
    if [ -n "${infra_id}" ]; then
        "${hub[@]}" -n "${agent_ns}" wait --for=delete machines.cluster.x-k8s.io \
            -l "${machine_selector}" --timeout=30m || return 1
    fi
    if [ -n "${hosts}" ]; then
        mapfile -t resource_names <<< "${hosts}"
        "${hub[@]}" -n "${agent_ns}" delete baremetalhosts.metal3.io "${resource_names[@]}" \
            --ignore-not-found --wait=true --timeout=30m || return 1
    fi
    "${hub[@]}" delete hostedcluster.hypershift.openshift.io -n "${cluster_ns}" "${tenant}" \
        --ignore-not-found --wait=true --timeout=30m || return 1
    "${hub[@]}" wait --for=delete "namespace/${agent_ns}" --timeout=5m || return 1
    reservations="$("${hub[@]}" -n "${cluster_ns}" get configmaps -o json |
        jq -r --arg uid "${cluster_uid}" '
            .items[] | select(.metadata.name | startswith("zt-tenant-host-")) |
            select(any(.metadata.ownerReferences[]?; .kind == "HostedCluster" and .uid == $uid)) |
            "configmap/\(.metadata.name)"
        ')" || return 1
    if [ -n "${reservations}" ]; then
        mapfile -t resource_names <<< "${reservations}"
        "${hub[@]}" -n "${cluster_ns}" wait --for=delete "${resource_names[@]}" --timeout=5m || return 1
    fi
    check_remaining_tenant_resources "${context}" "${tenant}" "${agent_ns}" || return 1
    printf 'Tenant %s/%s deleted and host reservations cleared\n' "${cluster_ns}" "${tenant}"
}

case "${1:-}" in
    clean-all)
        # Full teardown must work with a partial or stale .env.
        # Set this before utils.sh, which sources env.sh.
        export SKIP_DEPLOYMENT_VALIDATION=true
        source "${SCRIPT_DIR}/utils.sh"
        source "${SCRIPT_DIR}/env.sh"
        clean_all
        ;;
    delete-zt-tenant-cluster)
        delete_zt_tenant_cluster
        ;;
    *)
        echo "Usage: $0 {clean-all|delete-zt-tenant-cluster}"
        exit 1
        ;;
esac
