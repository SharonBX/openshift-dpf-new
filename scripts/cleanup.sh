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

relax_tenant_migrator_budget() (
    local context="$1" cluster_ns="$2" kubeconfig_secret="$3" worker="$4"
    local namespace=openshift-kube-storage-version-migrator
    local kubeconfig_file nodes budget patch
    local -a tenant_oc

    kubeconfig_file="$(mktemp)" || return 1
    trap 'rm -f -- "${kubeconfig_file}"' EXIT
    if ! oc --context="${context}" --request-timeout=15s -n "${cluster_ns}" \
        extract "secret/${kubeconfig_secret}" --keys=kubeconfig --to=- > "${kubeconfig_file}" ||
        [ ! -s "${kubeconfig_file}" ]; then
        printf 'ERROR: Could not read the kubeconfig for the tenant blocked on migrator eviction\n' >&2
        return 1
    fi
    tenant_oc=(oc --kubeconfig="${kubeconfig_file}" --request-timeout=15s)

    # A disruption budget change is only needed for the single-worker teardown case.
    nodes="$("${tenant_oc[@]}" get nodes -o json)" || return 1
    jq -e --arg worker "${worker}" '
        .items | length == 1 and .[0].metadata.name == $worker and .[0].spec.unschedulable == true
    ' <<< "${nodes}" >/dev/null || return 0
    budget="$("${tenant_oc[@]}" -n "${namespace}" get pdb migrator --ignore-not-found -o json)" || return 1
    patch="$(jq -c '
        select(.spec.maxUnavailable == 1 and .status.expectedPods == 2 and
            .status.currentHealthy == 1 and .status.disruptionsAllowed == 0) |
        [{op: "test", path: "/metadata/uid", value: .metadata.uid},
         {op: "test", path: "/spec/maxUnavailable", value: 1},
         {op: "replace", path: "/spec/maxUnavailable", value: 2}]
    ' <<< "${budget}")" || return 1
    if [ -n "${patch}" ]; then
        printf 'Allowing eviction of the tenant migrator pod so worker %s can drain\n' "${worker}"
        "${tenant_oc[@]}" -n "${namespace}" patch pdb migrator --type=json -p "${patch}" || return 1
    fi
)

delete_tenant_nodepools() {
    local context="$1" cluster_ns="$2" agent_ns="$3" kubeconfig_secret="$4"
    shift 4
    local remaining worker deadline=$((SECONDS + 1800))
    local -a hub=(oc --context="${context}" --request-timeout=15s)

    "${hub[@]}" -n "${cluster_ns}" delete nodepools.hypershift.openshift.io "$@" \
        --ignore-not-found --wait=false || return 1
    printf 'Waiting for tenant NodePools to drain and finish deleting\n'
    while :; do
        remaining="$("${hub[@]}" -n "${cluster_ns}" get nodepools.hypershift.openshift.io "$@" \
            --ignore-not-found -o name)" || return 1
        [ -n "${remaining}" ] || return 0
        if (( SECONDS >= deadline )); then
            printf 'ERROR: Timed out waiting for tenant NodePools: %s\n' "${remaining}" >&2
            return 1
        fi
        if [ -n "${kubeconfig_secret}" ]; then
            worker="$("${hub[@]}" -n "${agent_ns}" get machines.cluster.x-k8s.io -o json | jq -r '
                .items | map(select(.status.nodeRef.name != null)) |
                select(length == 1) | .[0] | select(.metadata.deletionTimestamp != null) |
                select(any((.status.conditions[]?, .status.v1beta2.conditions[]?);
                    (.reason == "Draining" or .reason == "DrainingNode") and
                    ((.message // "") | contains("Pod openshift-kube-storage-version-migrator/migrator-") and
                        contains("disruption budget migrator")))) | .status.nodeRef.name
            ')" || return 1
            if [ -n "${worker}" ]; then
                relax_tenant_migrator_budget "${context}" "${cluster_ns}" "${kubeconfig_secret}" "${worker}" || return 1
                kubeconfig_secret=""
            fi
        fi
        sleep 10
    done
}

delete_zt_tenant_cluster() {
    local tenant="${TENANT_NAME:-}" context clusters matches cluster_ns agent_ns pools hosts kubeconfig_secret
    local -a hub pool_names host_names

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

    pools="$("${hub[@]}" get nodepools.hypershift.openshift.io -n "${cluster_ns}" -o json |
        jq -r --arg tenant "${tenant}" '.items[] | select(.spec.clusterName == $tenant) | .metadata.name')" || return 1
    hosts="$("${hub[@]}" get baremetalhosts.metal3.io -n "${agent_ns}" -o json | jq -r '
        if all(.items[]; .spec.customDeploy.method == "start_assisted_install" and
              (.metadata.labels["infraenvs.agent-install.openshift.io"] // "" | length > 0)) then
            .items[].metadata.name
        else
            error("Agent namespace contains a BareMetalHost outside the tenant Assisted Installer flow")
        end
    ')" || return 1

    printf 'Deprovisioning tenant %s/%s in oc context %s\n' "${cluster_ns}" "${tenant}" "${context}"
    # Keep the control plane and InfraEnv available while CAPI and Metal3 finalize their resources.
    if [ -n "${pools}" ]; then
        mapfile -t pool_names <<< "${pools}"
        kubeconfig_secret="$(jq -r '.[0].status.kubeconfig.name // empty' <<< "${matches}")" || return 1
        delete_tenant_nodepools "${context}" "${cluster_ns}" "${agent_ns}" "${kubeconfig_secret}" "${pool_names[@]}" || return 1
    fi
    if [ -n "${hosts}" ]; then
        mapfile -t host_names <<< "${hosts}"
        "${hub[@]}" delete baremetalhosts.metal3.io -n "${agent_ns}" "${host_names[@]}" \
            --ignore-not-found --wait=true --timeout=30m || return 1
    fi
    "${hub[@]}" delete hostedcluster.hypershift.openshift.io -n "${cluster_ns}" "${tenant}" \
        --ignore-not-found --wait=true --timeout=30m || return 1
    printf 'Tenant HostedCluster %s/%s deleted\n' "${cluster_ns}" "${tenant}"
}

case "${1:-}" in
    clean-all)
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
