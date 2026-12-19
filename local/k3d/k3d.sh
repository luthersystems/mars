#!/usr/bin/env bash
#
# local/k3d/k3d.sh: a Fabric network on a local k3d cluster, made by the mars
# roles that make our deployed networks.
#
# k3d runs k3s, a small Kubernetes, in Docker containers. The roles then run
# here as they run on EKS, from the mars image, so a role change is tested
# locally before it reaches a cluster, and a local network is the same shape
# as a deployed one (luthersystems/mars docs/local-k3d.md).
#
# Usage: local/k3d/k3d.sh COMMAND
#   up          cluster, then crypto, then fabric
#   cluster     make the k3d cluster (kept if it exists) and its kubeconfig
#   crypto      generate the network's crypto material and channel genesis
#               block with fabric-network-builder (kept if it exists)
#   fabric      run fabric.yaml: orderers, CAs, peers, channel, chaincode
#   playbook F [ARGS]   run playbook F (a path under K3D_PROJECT) the same way,
#               for example a test of an upgrade on the network that up made.
#               ARGS are mars ansible-playbook flags (-v, --check)
#   phylum ZIP [VERSION]  install phylum ZIP and put it in service (phylum.yaml;
#               VERSION defaults to local-<time>)
#   check       check the network that up made: every peer is on the
#               channel at the orderers' height, with the chaincode committed
#   kubectl [ARGS]      kubectl against the cluster
#   down        delete the cluster and the work directory
#
# Environment:
#   K3D_CLUSTER       cluster name (default mars)
#   K3D_IMAGE         the k3s node image (default rancher/k3s:v1.35.5-k3s1)
#   K3D_CREATE_ARGS   more `k3d cluster create` arguments
#   K3D_NESTED        true: settings for a cluster inside a container
#                     (cgroup v1 host, no lowering of oom_score_adj)
#   K3D_CA_BUNDLE     a CA bundle the node trusts in place of its own, for
#                     an HTTPS proxy that re-signs registry traffic
#   K3D_WORK          work directory (default local/k3d/.work)
#   MARS_IMAGE        default luthersystems/mars:latest
#   K3D_PROJECT       the mars project the plays run in: its
#                     inventories/k3d is the inventory, and `playbook F`
#                     names a file under it (default local/k3d). An app
#                     repository sets it to run its own plays on the network
#                     (docs/local-k3d.md, "From another repository")
#   MARS_DEV_ROOT     the mars checkout whose ansible-roles and
#                     ansible-plugins the plays use (default the checkout
#                     this script is in, if it is in one; empty: the image's)
#   FNB_IMAGE         default luthersystems/fabric-network-builder:latest
# Needs: docker, k3d; kubectl for the kubectl command (check uses the k3s
# node's kubectl when the host has none).

set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
CLUSTER="${K3D_CLUSTER:-mars}"
WORK="${K3D_WORK:-$HERE/.work}"
MARS_IMAGE="${MARS_IMAGE:-luthersystems/mars:latest}"
FNB_IMAGE="${FNB_IMAGE:-luthersystems/fabric-network-builder:latest}"
PROJECT="$(cd "${K3D_PROJECT:-$HERE}" && pwd)"
# A copy of local/k3d taken from the mars image (docs/local-k3d.md) has no
# roles beside it, so it uses the image's.
if [ -d "$ROOT/ansible-roles" ]; then
    MARS_DEV_ROOT="${MARS_DEV_ROOT-$ROOT}"
else
    MARS_DEV_ROOT="${MARS_DEV_ROOT-}"
fi
ENV_FILE="$PROJECT/inventories/k3d/group_vars/all/env.yaml"
[ -f "$ENV_FILE" ] || { echo "k3d.sh: $ENV_FILE: no such file" >&2; exit 1; }
# Pinned, not k3d's default: the default depends on the k3d build (one
# built from source starts k3s 1.32), and the containerd of older k3s
# releases ignores the drop-in that K3D_NESTED mounts.
K3D_IMAGE="${K3D_IMAGE:-rancher/k3s:v1.35.5-k3s1}"
NET="k3d-$CLUSTER"

die() {
    echo "k3d.sh: $*" >&2
    exit 1
}

need() {
    command -v "$1" >/dev/null || die "$1 is not on PATH"
}

cluster_exists() {
    k3d cluster get "$CLUSTER" >/dev/null 2>&1
}

cmd_cluster() {
    need k3d
    if cluster_exists; then
        echo "cluster $CLUSTER exists; keeping it"
    else
        # No traefik: nothing here uses an ingress, and it is one image less
        # to pull. --wait: the roles' first call needs the API.
        local extra=()
        if [ "${K3D_NESTED:-false}" = true ]; then
            # kubelet 1.35 refuses a cgroup v1 host unless told not to.
            extra+=(--k3s-arg "--kubelet-arg=fail-cgroupv1=false@server:*"
                -v "$HERE/nested/restrict-oom-score-adj.toml:/var/lib/rancher/k3s/agent/etc/containerd/config-v3.toml.d/restrict-oom-score-adj.toml@server:*")
        fi
        if [ -n "${K3D_CA_BUNDLE:-}" ]; then
            extra+=(-v "$K3D_CA_BUNDLE:/etc/ssl/certs/ca-certificates.crt@server:*")
        fi
        # shellcheck disable=SC2086 # K3D_CREATE_ARGS is a list of arguments
        k3d cluster create "$CLUSTER" --wait --image "$K3D_IMAGE" \
            --k3s-arg "--disable=traefik@server:*" \
            ${extra[@]+"${extra[@]}"} ${K3D_CREATE_ARGS:-}
        mkdir -p "$WORK"
        : >"$WORK/cluster-made"
    fi
    mkdir -p "$WORK"
    # The plays run in a container on the cluster's Docker network, so
    # point the kubeconfig at the load balancer's name on that network
    # instead of the host port k3d writes. k3d puts that name in the API
    # server's certificate.
    k3d kubeconfig get "$CLUSTER" |
        sed -E "s#server: https://[^:]+:[0-9]+#server: https://k3d-$CLUSTER-serverlb:6443#" \
            >"$WORK/kubeconfig.internal"
    k3d kubeconfig get "$CLUSTER" >"$WORK/kubeconfig"
    chmod 600 "$WORK/kubeconfig" "$WORK/kubeconfig.internal"
}

# network_size: the env.yaml fields the crypto material is made from.
network_size() {
    local k
    for k in num_orgs num_peers num_orderers k8s_fabric_network_domain_root; do
        echo "$k=$(field "$ENV_FILE" "$k")"
    done
}

cmd_crypto() {
    need docker
    # New material for a running network would replace its CAs and keys,
    # and its nodes would then reject each other.
    # ($WORK/cluster-made marks a cluster that this work directory made.)
    if cluster_exists && [ ! -d "$WORK/network/crypto-config" ] && [ ! -f "$WORK/cluster-made" ]; then
        die "cluster $CLUSTER exists, but $WORK has no crypto material for it; run $0 down first"
    fi
    # The builder keeps existing material, so after a change of size or
    # domain the plays would read a network the material does not have.
    if [ -f "$WORK/network-size" ] && [ "$(network_size)" != "$(cat "$WORK/network-size")" ]; then
        die "env.yaml's size or domain changed since the crypto material was made; run $0 down first"
    fi
    mkdir -p "$WORK/network" "$WORK/vars"
    # Another project gets the local settings of mars's own inventory
    # (inventories/k3d/group_vars/all/local.yaml) with the crypto material;
    # its own group_vars files that sort after "generated" override them.
    if [ "$PROJECT" != "$HERE" ]; then
        cp "$HERE/inventories/k3d/group_vars/all/local.yaml" "$WORK/vars/mars-local.yaml"
    fi
    # The builder reads the network size and domain from the same env file
    # the plays read, so the two cannot disagree. It keeps crypto-config if
    # it exists: a second run must not change the keys of a running network.
    docker run --rm -u "$(id -u):$(id -g)" \
        -v "$WORK/network:/network" -v "$WORK/vars:/vars" \
        -v "$ENV_FILE:/env.yaml:ro" -w /network \
        "$FNB_IMAGE" ansible-vars --generate-from /env.yaml -o /vars/fabric-vars.yaml
    network_size >"$WORK/network-size"
}

# mars_run ARGS: run the mars image on the cluster's network, as the caller,
# with K3D_PROJECT as the mars project and its k3d inventory. local/k3d is
# at /mars-k3d, for the playbooks of this directory (fabric.yaml,
# phylum.yaml).
mars_run() {
    need docker
    [ -f "$WORK/kubeconfig.internal" ] || die "no kubeconfig: run $0 cluster"
    [ -f "$WORK/vars/fabric-vars.yaml" ] || die "no crypto material: run $0 crypto"
    local dev=()
    if [ -n "$MARS_DEV_ROOT" ]; then
        dev=(-v "$MARS_DEV_ROOT/ansible-roles:/opt/ansible/roles:ro"
            -v "$MARS_DEV_ROOT/ansible-plugins:/opt/ansible/plugins:ro")
    fi
    local tty=-i
    [ -t 0 ] && [ -t 1 ] && tty=-it
    docker run --rm "$tty" \
        --user "$(id -u):$(id -g)" \
        --network "$NET" \
        ${dev[@]+"${dev[@]}"} \
        -v "$PROJECT:/marsproject:ro" \
        -v "$HERE:/mars-k3d:ro" \
        -v "$WORK:/work" \
        -v "$WORK/vars:/marsproject/inventories/k3d/group_vars/all/generated:ro" \
        -w /marsproject \
        -e KUBECONFIG=/work/kubeconfig.internal \
        -e K3D_PHYLUM_VERSION \
        -e ANSIBLE_TRANSPORT=local -e ANSIBLE_PIPELINING=True \
        -e ANSIBLE_STDOUT_CALLBACK=ansible.builtin.default \
        -e ANSIBLE_CALLBACK_RESULT_FORMAT=yaml \
        "$MARS_IMAGE" k3d "$@"
}

cmd_playbook() {
    [ $# -ge 1 ] || die "usage: $0 playbook FILE [ARGS]"
    local pb="$1"
    shift
    # mars takes no -e, so the crypto material reaches the plays as a
    # group_vars file of the k3d inventory (mounted by mars_run;
    # inventories/k3d/group_vars/all/generated/README.md).
    mars_run ansible-playbook "$@" "$pb"
}

cmd_kubectl() {
    need kubectl
    KUBECONFIG="$WORK/kubeconfig" kubectl "$@"
}

# check_kubectl: kubectl for check's get and exec calls. Without one on the
# host, the k3s node's own (it has an admin kubeconfig). Only for these:
# port-forward or a local file would act inside the node, not on the host.
check_kubectl() {
    if command -v kubectl >/dev/null; then
        cmd_kubectl "$@"
    else
        docker exec -i "k3d-$CLUSTER-server-0" kubectl "$@"
    fi
}

# field FILE KEY: a top-level scalar of an Ansible vars file, as
# fabric-network-builder reads it (the first "KEY:" line).
field() {
    sed -n "s/^$2:[[:space:]]*//p" "$1" | head -n 1 | tr -d "\"'"
}

# cmd_check asks each org's CLI pods, which reach the peers by the same names
# and TLS as the roles' scripts do, so a pass shows the names resolve and
# the channel and chaincode are on every peer, not only that pods run.
cmd_check() {
    local orgs peers cc ver org i pod info height want=""
    orgs="$(field "$ENV_FILE" num_orgs)"
    peers="$(field "$ENV_FILE" num_peers)"
    ver="$(field "$ENV_FILE" substrate_chaincode_version)"
    cc=com_luthersystems_chaincode_substrate01
    for org in $(seq 1 "$orgs"); do
        for i in $(seq 0 $((peers - 1))); do
            pod="$(check_kubectl -n "fabric-org$org" get pods -o name \
                -l "app.kubernetes.io/component=bccli,fabric/organization-index=$i")"
            [ -n "$pod" ] || die "org$org: no CLI pod for peer$i"
            info="$(check_kubectl -n "fabric-org$org" exec "$pod" -c fabric-cli -- \
                peer channel getinfo -c luther 2>/dev/null)" ||
                die "peer$i.org$org is not on channel luther"
            height="$(sed -n 's/.*"height":\([0-9]*\).*/\1/p' <<<"$info")"
            [ -z "$want" ] && want="$height"
            [ "$height" = "$want" ] || die "peer$i.org$org: height $height, peer0.org1: $want"
            info="$(check_kubectl -n "fabric-org$org" exec "$pod" -c fabric-cli -- \
                peer lifecycle chaincode querycommitted -C luther -n "$cc" 2>/dev/null)" || true
            grep -q "Version: $ver," <<<"$info" ||
                die "peer$i.org$org: $cc $ver is not committed"
            echo "ok   peer$i.org$org: channel luther at height $height, $cc $ver committed"
        done
    done
}

cmd_down() {
    need k3d
    if cluster_exists; then
        k3d cluster delete "$CLUSTER"
    fi
    rm -rf "$WORK"
}

case "${1:-}" in
up)
    cmd_cluster
    cmd_crypto
    cmd_playbook /mars-k3d/fabric.yaml
    ;;
cluster) cmd_cluster ;;
crypto) cmd_crypto ;;
fabric)
    shift
    cmd_playbook /mars-k3d/fabric.yaml "$@"
    ;;
playbook)
    shift
    cmd_playbook "$@"
    ;;
phylum)
    shift
    [ $# -ge 1 ] || die "usage: $0 phylum ZIP [VERSION]"
    [ -f "$1" ] || die "$1: no such file"
    mkdir -p "$WORK/phylum"
    cp "$1" "$WORK/phylum/phylum.zip"
    K3D_PHYLUM_VERSION="${2:-local-$(date +%s)}"
    export K3D_PHYLUM_VERSION
    cmd_playbook /mars-k3d/phylum.yaml
    ;;
check) cmd_check ;;
kubectl)
    shift
    cmd_kubectl "$@"
    ;;
down) cmd_down ;;
*)
    sed -n '3,/^$/s/^# \{0,1\}//p' "$0"
    exit 2
    ;;
esac
