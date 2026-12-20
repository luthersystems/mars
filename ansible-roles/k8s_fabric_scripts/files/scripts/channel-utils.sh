# The Fabric roles set FABRIC_DOMAIN from their *_domain_root var. The default
# only suits luther.systems networks and scripts that never reach the orderer.
FABRIC_DOMAIN="${FABRIC_DOMAIN:-luther.systems}"
# Set FABRIC_ORDERER_DOMAIN when the orderer org's domain differs from
# FABRIC_DOMAIN.
ORDERER_DOMAIN="${FABRIC_ORDERER_DOMAIN:-$FABRIC_DOMAIN}"

if [ -z "$NAMESPACE" ]; then
    echo "No NAMESPACE" >&2
    exit 1
fi

if [ -z "$FABRIC_DOMAIN" ]; then
    echo "No FABRIC_DOMAIN" >&2
    exit 1
fi


# CHANNEL may be overridden if it is already defined
CHANNEL="${CHANNEL:-luther}"
ORDERER="orderer0.${ORDERER_DOMAIN}:7050"
ORDERER_CA="/etc/hyperledger/fabric/orderertls/tlsca.${ORDERER_DOMAIN}-cert.pem"
COLLECTIONS_PATH=/etc/hyperledger/fabric/collections-config/collections.json
CORE_PEER_TLS_CERT_FILE="/etc/hyperledger/fabric/tls/server.crt"
CORE_PEER_TLS_KEY_FILE="/etc/hyperledger/fabric/tls/server.key"

# Set FABRIC_ORDERER_CLIENT_AUTH=true when the orderer requires client TLS
# (General.TLS.ClientAuthRequired). Orderer calls then present the peer's TLS
# cert and key.
ORDERER_CLIENT_AUTH_ARGS=()
if [[ "${FABRIC_ORDERER_CLIENT_AUTH:-false}" == "true" ]]; then
    ORDERER_CLIENT_AUTH_ARGS=(--clientauth --certfile "$CORE_PEER_TLS_CERT_FILE" --keyfile "$CORE_PEER_TLS_KEY_FILE")
fi
# The ${a[@]+...} form keeps an empty array safe under set -u on older bash.
ORDERER_TLS_ARGS=(--tls --cafile "$ORDERER_CA" ${ORDERER_CLIENT_AUTH_ARGS[@]+"${ORDERER_CLIENT_AUTH_ARGS[@]}"})

select_first_cli_pod() {
    select_cli_pods "$@" | head -n 1
}

select_cli_pods() {
    org="$1"
    index="${2-}"
    component='bccli'
    select_pods "$org" "$component" "$index"
}

select_peer_pods() {
    org="$1"
    index="${2-}"
    component='bcpeer'
    select_pods "$org" "$component" "$index"
}

select_pods() {
    org="$1"
    component="$2"
    index="${3-}"

    pod_selector="app.kubernetes.io/component=${component},fabric/organization=${org}"
    if [[ -n "$index" ]]; then
        pod_selector="${pod_selector},fabric/organization-index=${index}"
    fi
    pods="$(kubectl -n "$NAMESPACE" get pods -l "$pod_selector" -o name | sed 's!^pod/!!')"
    if [[ -z "$pods" ]]; then
        echo "No pods matching selector: $pod_selector" >&2
        exit 1
    fi
    echo "$pods"
}


pod_copy() {
    pod="$1"
    shift

    kubectl cp "$1" "$NAMESPACE"/"$pod":"$2"
}


# use_collections_file POD: when COLLECTIONS_FILE names a collections
# config on the deploy host, copy it into POD and point COLLECTIONS_PATH at
# the copy. The CLI pod mounts one collections file for the whole channel
# (k8s_fabric_cli_collections), which fits a network whose chaincodes share
# their collections. A channel whose chaincodes each have their own
# collections sets k8s_fabric_chaincode_collections_file per chaincode
# instead. Unset, nothing changes. The copy is named after the chaincode so
# that two chaincodes' runs on the same pod never read each other's file.
use_collections_file() {
    if [ -z "${COLLECTIONS_FILE:-}" ]; then
        return 0
    fi
    if [ ! -f "$COLLECTIONS_FILE" ]; then
        echo "collections file $COLLECTIONS_FILE not found" >&2
        exit 1
    fi
    local dest="/tmp/collections-${CC_NAME}.json"
    if ! pod_copy "$1" "$COLLECTIONS_FILE" "$dest"; then
        echo "Unable to copy collections file" >&2
        exit 1
    fi
    COLLECTIONS_PATH="$dest"
}


pod_fetch() {
    pod="$1"
    shift

    kubectl cp "$NAMESPACE"/"$pod":"$1" "$2"
}

pod_exec() {
    pod="$1"
    shift

    kubectl -n "$NAMESPACE" exec "$pod" -- "$@"
}

pod_container_exec() {
    pod="$1"
    container="$2"
    shift 2

    kubectl -n "$NAMESPACE" exec "$pod" -c "$container" -- "$@"
}

# installed_package_label CLI_POD PACKAGE_ID: the label an external or
# CCaaS package names its server by (metadata/cc_label in its code.tar.gz,
# which install-chaincode.sh writes), from the package the CLI pod's peer
# has installed. Empty when the package has no such file (an in-peer
# package, or one another tool made). install-chaincode.sh compares it with
# the label it would write, because the label is part of the package: a
# peer keeps a package it has, so a changed server name
# (k8s_fabric_chaincode_service_prefix) at an installed version would leave
# peers with different packages for one definition.
installed_package_label() {
    local pod="$1" ccid="$2"
    # Any failure to fetch or unpack the package is an error: only a
    # package that unpacks and has no cc_label gives an empty label.
    # shellcheck disable=SC2016 # expanded in the pod's shell
    pod_exec "$pod" sh -c 'd="$(mktemp -d)" &&
        peer lifecycle chaincode getinstalledpackage --package-id "$1" --output-directory "$d" >/dev/null &&
        cd "$d" && tar -xzf ./*.tar.gz code.tar.gz && list="$(tar -tzf code.tar.gz)" &&
        case "$list" in *metadata/cc_label*) tar -xzOf code.tar.gz metadata/cc_label ;; esac
        rc=$?; cd / && rm -rf "$d"; exit $rc' sh "$ccid"
}

# check_chaincode_image PEER_POD PACKAGE_ID [quiet]: for in-peer (Docker)
# chaincode, fail unless the peer's Docker sidecar holds the image the peer
# built for PACKAGE_ID. Why: a Fabric 2.5 peer builds the image with "pull
# the parent image" always on and ignores the build's error stream, so a
# build whose pull failed (a daemon that can't reach its registry) leaves no
# image while `peer lifecycle chaincode install` still succeeds. Nothing
# fails until the chaincode's first call, after the definition is
# committed, as "No such image". The peer also remembers the failed build
# until it restarts. A peer without the docker-chaincodes sidecar
# (chaincode as a service, external builders) builds no image: skip it.
# The docker CLI in the sidecar reaches its daemon on the default unix
# socket, which the dind image serves beside the peer's TLS port. With
# "quiet", a missing image only returns 1.
check_chaincode_image() {
    local peer="$1" ccid="$2" quiet="${3:-}" containers images name
    if ! containers="$(kubectl -n "$NAMESPACE" get pod "$peer" -o jsonpath='{.spec.containers[*].name}')"; then
        echo "Unable to read pod $peer" >&2
        return 1
    fi
    case " $containers " in
        *" docker-chaincodes "*) ;;
        *) return 0 ;;
    esac
    if ! images="$(pod_container_exec "$peer" docker-chaincodes docker images --format '{{.Repository}}')"; then
        echo "Unable to list the chaincode images of $peer" >&2
        return 1
    fi
    # Fabric names the image dev-<peer>-<label>-<hash>-<name hash>, from
    # the package ID <label>:<hash>, lower-cased.
    name="-${ccid/:/-}-"
    if grep -qiF -- "$name" <<<"$images"; then
        return 0
    fi
    if [ -n "$quiet" ]; then
        return 1
    fi
    cat >&2 <<EOF
ERROR: peer $peer reports chaincode $ccid installed, but its Docker
sidecar has no image for it, so the chaincode will fail at its first call
with "No such image". On Fabric 2.5 the usual cause is a failed pull: the
peer pulls its chaincode base image (fabric-baseos) on every build, even
when the image is loaded, and ignores the failure. Check that the sidecar
can pull it:
  kubectl -n $NAMESPACE exec $peer -c docker-chaincodes -- docker pull hyperledger/fabric-baseos:<version>
Then restart the peer (it remembers the failed build) and run the install
again: it installs the package again, and the restarted peer builds it.
The peer's last build messages:
EOF
    kubectl -n "$NAMESPACE" logs "$peer" -c fabric-peer --tail=2000 2>/dev/null |
        grep -i -e dockercontroller -e "build" | tail -n 5 >&2 || true
    return 1
}

chaincodePackageID() {
    POD=$1

    if ! pod_exec "$POD" peer lifecycle chaincode queryinstalled -O json >chaincodes.json; then
        echo "Error querying installed chaincode" >&2
        exit 1
    fi

    # check whether any chaincodes are installed
    if jq -er '. == {}' chaincodes.json >&2; then
        echo "no chaincodes installed on peer" >&2
        return 1
    fi

    # check for expected chaincode name/version, printing package_id
    query=$(cat <<EOF
.installed_chaincodes[]
  | select((.label == "${CC_NAME}_${CC_VERSION}") or (.label == "${CC_NAME}-${CC_VERSION}"))
  | .package_id
EOF
    )
    if ! jq -er "$query" chaincodes.json; then
        echo "chaincode not installed on peer" >&2
        return 1
    fi

    echo "chaincode already installed on peer" >&2
}

chaincodeApprovals() {
    POD=$1

    if ! pod_exec "$POD" peer lifecycle chaincode checkcommitreadiness \
             --channelID "$CHANNEL" \
             --name "$CC_NAME" --version "$CC_VERSION" \
             --collections-config "$COLLECTIONS_PATH" \
             --signature-policy "$ENDORSEMENT_POLICY" \
             --sequence "$SEQ_NO" \
             --output json
    then
        echo "Error querying chaincode approvals" >&2
        exit 1
    fi
}
