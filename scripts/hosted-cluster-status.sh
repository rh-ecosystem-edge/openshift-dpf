#!/usr/bin/env bash
set -euo pipefail

# Report through the active management context and bound each API request.
oc_status() {
    oc --request-timeout=8s "$@"
}

hosts="$(oc_status get hostedclusters.hypershift.openshift.io -A -o json)" || {
    echo "Could not list HostedClusters. Check that oc uses the management cluster context." >&2
    exit 1
}
hosts="$(jq -c --arg name "${TENANT_NAME:-}" '
    [.items[] | select($name == "" or .metadata.name == $name)] | sort_by(.metadata.namespace, .metadata.name)
' <<< "${hosts}")"
if [ "$(jq length <<< "${hosts}")" = 0 ]; then
    if [ -n "${TENANT_NAME:-}" ]; then
        printf 'No HostedCluster named %s found in the management context.\n' "${TENANT_NAME}" >&2
        exit 1
    fi
    echo "No HostedClusters found."
    exit 0
fi

pools="$(oc_status get nodepools.hypershift.openshift.io -A -o json)" || exit 1
scratch="$(mktemp -d)"
trap 'rm -rf -- "${scratch}"' EXIT

load_worker_dpu_inventory() {
    local api
    if ! oc_status -n dpf-operator-system get dpunodes.provisioning.dpu.nvidia.com,dpus.provisioning.dpu.nvidia.com \
        -o json > "${scratch}/dpus.json" 2>/dev/null; then
        rm -f -- "${scratch}/dpus.json"
        if api="$(oc_status get crd dpunodes.provisioning.dpu.nvidia.com --ignore-not-found -o name 2>/dev/null)" &&
           [ -z "${api}" ]; then
            printf '%s\n' '{"items":[]}' > "${scratch}/dpus.json"
        fi
        return 0
    fi

    oc_status -n dpf-operator-system get configmap custom-reboot-script --ignore-not-found \
        -o jsonpath='{.data.host-bmc-addresses}' > "${scratch}/host-bmcs" 2>/dev/null || : > "${scratch}/host-bmcs"
}

report_worker_dpus() {
    local agent_ns="$1" workers="$2"
    if [ ! -s "${scratch}/dpus.json" ]; then
        echo "  Worker DPUs      DPF inventory unavailable"
        return 0
    fi
    if ! oc_status -n "${agent_ns}" get agents.agent-install.openshift.io \
        -o json > "${scratch}/agents.json" 2>/dev/null; then
        printf '%s\n' '{"items":[]}' > "${scratch}/agents.json"
    fi

    # The Agent provider ID identifies the physical host. Match its BMC to the
    # DPUNode-to-host mapping that Zero Trust uses for physical host reboots.
    jq -r --slurpfile inventory "${scratch}/dpus.json" --slurpfile agents "${scratch}/agents.json" \
        --rawfile mapping "${scratch}/host-bmcs" '
        ($inventory[0].items | map(select(.kind == "DPUNode"))) as $dpu_nodes
        | ($mapping | split("\n") | map(split("=") | select(length == 2 and .[0] != "" and .[1] != ""))) as $host_bmcs
        | "  Worker DPUs      (DPF inventory)",
          (.[] | . as $worker
           | (.spec.providerID // "" | if startswith("agent://") then ltrimstr("agent://") else "" end) as $agent_id
           | (first($agents[0].items[] | select(.metadata.name == $agent_id) | .status.inventory.bmcAddress) // "") as $bmc
           | ($host_bmcs | map(select(.[1] == $bmc) | .[0])) as $parents
           | [$dpu_nodes[] | select(.metadata.name as $name | $parents | index($name)) | . as $node
              | .spec.dpus[]? | .name as $device
              | (first($inventory[0].items[] | select(.kind == "DPU" and
                    .spec.dpuNodeName == $node.metadata.name and .spec.dpuDeviceName == $device)) // null) as $dpu
              | if $dpu then "\($dpu.metadata.name) (\($dpu.status.phase // "Unknown"), mode=\($dpu.status.deploymentMode // "unknown"))"
                else "\($device) (unprovisioned)" end] as $cards
           | "    \($worker.metadata.name) -> \(
                if ($dpu_nodes | length) == 0 then "none"
                elif $bmc == "" or ($host_bmcs | length) == 0 then "host mapping unavailable"
                elif ($cards | length) == 0 then "none"
                else $cards | unique | join(", ") end)")
    ' <<< "${workers}"
}

report_live_workers() {
    local ns="$1" secret="$2" agent_ns="$3"
    local kube="${scratch}/admin.kubeconfig" nodes console
    if [ -z "${secret}" ] ||
       ! (umask 077; oc_status -n "${ns}" get secret "${secret}" -o jsonpath='{.data.kubeconfig}' |
           base64 --decode > "${kube}") || [ ! -s "${kube}" ]; then
        echo "  Live workers     unavailable (admin kubeconfig could not be read)"
        return 0
    fi
    if ! nodes="$(oc_status --kubeconfig="${kube}" get nodes -o json)"; then
        echo "  Live workers     unavailable (hosted API could not list Nodes)"
        return 0
    fi
    console="$(oc_status --kubeconfig="${kube}" -n openshift-console get route console \
        --ignore-not-found -o jsonpath='{.spec.host}' 2>/dev/null)" || console=""
    if [ -n "${console}" ]; then console="https://${console}"; fi
    printf '  Console          %s\n' "${console:-unavailable}"
    nodes="$(jq -c '[.items[] | select(.metadata.labels | has("node-role.kubernetes.io/worker"))] | sort_by(.metadata.name)' <<< "${nodes}")"
    jq -r '
        def ready: any(.status.conditions[]?; .type == "Ready" and .status == "True");
        (map(select(ready)) | length) as $ready
        | "  Live workers     \($ready)/\(length) Ready",
          (if length > 0 then "    NAME  STATUS  INTERNAL IP  ARCH  KUBELET  OS IMAGE" else empty end),
          (.[] | "    \(.metadata.name)  \(if ready then "Ready" else "NotReady" end)  \([.status.addresses[]? | select(.type == "InternalIP") | .address] | join(","))  \(.status.nodeInfo.architecture // "-")  \(.status.nodeInfo.kubeletVersion // "-")  \(.status.nodeInfo.osImage // "-")")
    ' <<< "${nodes}"
    if [ -n "${agent_ns}" ] && [ "${nodes}" != "[]" ]; then
        report_worker_dpus "${agent_ns}" "${nodes}"
    fi
}

report_konnectivity() {
    local hcp_ns="$1" strategy="$2" address="$3" endpoint="" port
    case "${strategy}" in
        NodePort)
            port="$(oc_status -n "${hcp_ns}" get service konnectivity-server \
                --ignore-not-found -o jsonpath='{.spec.ports[0].nodePort}' 2>/dev/null)" || port=""
            if [ -n "${address}" ] && [ -n "${port}" ]; then
                if [[ "${address}" = *:* && "${address}" != \[*\] ]]; then
                    address="[${address}]"
                fi
                endpoint="${address}:${port}"
            fi
            ;;
        Route)
            endpoint="$(oc_status -n "${hcp_ns}" get route konnectivity-server \
                --ignore-not-found -o jsonpath='{.status.ingress[0].host}' 2>/dev/null)" || endpoint=""
            ;;
    esac
    printf '  Konnectivity     %s\n' "${endpoint:-unavailable}"
}

report_management() {
    local api dpf_mode mce assisted_ns routes assisted_config provisioning ironic
    api="$(oc_status whoami --show-server 2>/dev/null)" || api=""
    dpf_mode="$(oc_status -n dpf-operator-system get dpfoperatorconfigs.operator.dpu.nvidia.com dpfoperatorconfig \
        --ignore-not-found -o jsonpath='{.spec.deploymentMode}' 2>/dev/null)" || dpf_mode=""
    printf '=== Management cluster ===\n'
    printf '  Management API   %s\n' "${api:-unavailable}"
    echo "  HyperShift APIs  HostedCluster, HostedControlPlane, NodePool (hypershift.openshift.io)"
    printf '  DPF mode         %s\n' "${dpf_mode:-unavailable}"

    if ! jq -e 'any(.[]; .spec.platform.type == "Agent")' <<< "${hosts}" >/dev/null; then
        return
    fi

    printf '\n  Shared Agent provisioning (discovery and install)\n'
    echo "    Assisted APIs      AgentServiceConfig, InfraEnv, Agent (agent-install.openshift.io)"
    echo "    Metal3 APIs        Provisioning, BareMetalHost, PreprovisioningImage (metal3.io)"
    mce="$(oc_status get multiclusterengines.multicluster.openshift.io -o json 2>/dev/null)" || mce='{"items":[]}'
    assisted_ns="$(jq -r '.items[0].spec.targetNamespace // "multicluster-engine"' <<< "${mce}")"
    jq -r '
        .items[] | "    MCE                \(.metadata.name) \(.status.currentVersion // "-") \(.status.phase // "Unknown")"
    ' <<< "${mce}"

    routes="$(oc_status -n "${assisted_ns}" get routes.route.openshift.io -o json 2>/dev/null)" || routes='{"items":[]}'
    jq -r '
        def route($name):
            [ .items[] | select(.metadata.name == $name) |
              .spec as $spec |
              .status.ingress[]? | select(any(.conditions[]?; .type == "Admitted" and .status == "True")) |
              ((if $spec.tls then "https://" else "http://" end) + (.host // $spec.host)) ][0]
            // "unavailable";
        "    Assisted Service   \(route("assisted-service"))",
        "    Discovery image    \(route("assisted-image-service"))"
    ' <<< "${routes}"

    assisted_config="$(oc_status get agentserviceconfigs.agent-install.openshift.io -o json 2>/dev/null)" || assisted_config='{"items":[]}'
    jq -r '
        .items[] | "    Assisted config    \(.metadata.name) DeploymentsHealthy=\(first(.status.conditions[]? | select(.type == "DeploymentsHealthy") | .status) // "Unknown")"
    ' <<< "${assisted_config}"
    provisioning="$(oc_status get provisionings.metal3.io provisioning-configuration -o json 2>/dev/null)" || provisioning='{}'
    jq -r '
        "    Metal3             network=\(.spec.provisioningNetwork // "-"), watchAllNamespaces=\(.spec.watchAllNamespaces | if . == null then "unknown" else tostring end)"
    ' <<< "${provisioning}"
    ironic="$(oc_status -n openshift-machine-api get service ironic-proxy -o jsonpath='{.spec.ports[0].port}' 2>/dev/null)" || ironic=""
    if [ -n "${ironic}" ]; then
        printf '    Ironic API         ironic-proxy.openshift-machine-api.svc:%s (internal Service)\n' "${ironic}"
    fi
}

report_agent_inventory() {
    local ns="$1" resources
    printf '  Agent namespace  %s\n' "${ns}"
    if ! resources="$(oc_status -n "${ns}" get infraenvs.agent-install.openshift.io,agents.agent-install.openshift.io,baremetalhosts.metal3.io,preprovisioningimages.metal3.io -o json 2>/dev/null)"; then
        echo "  Provisioning     inventory unavailable"
        return
    fi
    jq -r '
        def condition($type): first(.status.conditions[]? | select(.type == $type) | .status) // "Unknown";
        if (.items | length) == 0 then "  Provisioning     no inventory found"
        else .items | sort_by(.kind, .metadata.name)[] |
          if .kind == "InfraEnv" then
              "    InfraEnv             \(.metadata.name) ImageCreated=\(condition("ImageCreated"))"
          elif .kind == "Agent" then
              "    Agent                \(.metadata.name) approved=\(.spec.approved | tostring) state=\(.status.debugInfo.state // "-") stage=\(.status.progress.currentStage // "-")"
          elif .kind == "BareMetalHost" then
              "    BareMetalHost        \(.metadata.name) state=\(.status.provisioning.state // "-")"
          elif .kind == "PreprovisioningImage" then
              "    PreprovisioningImage \(.metadata.name) Ready=\(condition("Ready"))"
          else empty end
        end
    ' <<< "${resources}"
}

report_cluster() {
    local hosted="$1" ns name secret secret_ref strategy address agent_ns
    ns="$(jq -r '.metadata.namespace' <<< "${hosted}")"
    name="$(jq -r '.metadata.name' <<< "${hosted}")"
    secret="$(jq -r '.status.kubeconfig.name // empty' <<< "${hosted}")"
    printf '\n=== hostedcluster: %s ===\n' "${name}"
    jq -r '
        def state($type): first(.status.conditions[]? | select(.type == $type) | .status) // "Unknown";
        def iphost: if contains(":") and (startswith("[") | not) then "[\(.)]" else . end;
        def url: if . == null or . == "" then "unavailable" elif contains("://") then . else "https://\(.)" end;
        def cidrs: map(.cidr) | join(", ") | if length == 0 then "-" else . end;
        def current: first(.status.controlPlaneVersion.history[]? | select(.state == "Completed") | .version) // "-";
        def role:
            if any(.metadata.ownerReferences[]?; .kind == "DPFHCPProvisioner") then "DPU"
            elif .spec.platform.type == "Agent" then "Tenant"
            else "Hosted" end;
        "  Platform         \(role) (\(.spec.platform.type // "-"))",
        "  Control plane    \(.metadata.namespace)-\(.metadata.name)",
        "  Kube API         \(.status.controlPlaneEndpoint | if .host and .port then "https://\(.host | iphost):\(.port)" else "unavailable" end)",
        "  OAuth            \((.status.oauthCallbackURLTemplate // "") | sub("/oauth2callback/.*$"; "") | url)",
        "  Ignition         \(.status.ignitionEndpoint | url)",
        "  Publishing       \([.spec.services[]? | "\(.service)=\(.servicePublishingStrategy.type)"] | join(", "))",
        "  HostedCluster health  Available=\(state("Available")), Progressing=\(state("Progressing")), Degraded=\(state("Degraded"))",
        "  Connections      ControlPlaneConnectionAvailable=\(state("ControlPlaneConnectionAvailable")), DataPlaneConnectionAvailable=\(state("DataPlaneConnectionAvailable"))",
        "  Release          Control plane \(current), rollout \(.status.version.history[0].state // "-")",
        "  Requested image  \(.spec.release.image // "-")",
        "  Resolved payload \(.status.version.desired.image // "-")",
        "  Networking       \(.spec.networking.networkType // "-"), pod CIDRs \(.spec.networking.clusterNetwork // [] | cidrs), service CIDRs \(.spec.networking.serviceNetwork // [] | cidrs)"
    ' <<< "${hosted}"
    strategy="$(jq -r '.spec.services[]? | select(.service == "Konnectivity") | .servicePublishingStrategy.type // empty' <<< "${hosted}")"
    address="$(jq -r '.spec.services[]? | select(.service == "Konnectivity") | .servicePublishingStrategy.nodePort.address // empty' <<< "${hosted}")"
    report_konnectivity "${ns}-${name}" "${strategy}" "${address}"
    if [ -n "${secret}" ]; then secret_ref="${ns}/${secret}"; fi
    printf '  Admin Secret     %s\n' "${secret_ref:-unavailable}"
    jq -r --arg ns "${ns}" --arg name "${name}" '
        [.items[] | select(.metadata.namespace == $ns and .spec.clusterName == $name)] | sort_by(.metadata.name)
        | if length == 0 then "  NodePools        none"
          else .[] |
            "  NodePool         \(.metadata.name)  observed=\(.status.replicas // 0)  desired=\(if .spec.autoScaling then "\(.spec.autoScaling.min)..\(.spec.autoScaling.max)" else .spec.replicas // "-" end)  arch=\(.spec.arch // "-")  version=\(.status.version // "-")"
          end
    ' <<< "${pools}"
    agent_ns="$(jq -r '.spec.platform.agent.agentNamespace // empty' <<< "${hosted}")"
    report_live_workers "${ns}" "${secret}" "${agent_ns}"
    if [ -n "${agent_ns}" ]; then
        report_agent_inventory "${agent_ns}"
    fi
}

report_management
if jq -e 'any(.[]; (.spec.platform.agent.agentNamespace // "") != "")' <<< "${hosts}" >/dev/null; then
    touch "${scratch}/host-bmcs"
    load_worker_dpu_inventory
fi
while IFS= read -r hosted; do
    report_cluster "${hosted}"
done < <(jq -c '.[]' <<< "${hosts}")
