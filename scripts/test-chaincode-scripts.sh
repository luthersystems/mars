#!/usr/bin/env bash
#
# scripts/test-chaincode-scripts.sh
#
# Tests two helpers of the Fabric scripts that take no network to check:
#
# - chaincode-launch-check.sh, run after each peer restarts in a Fabric
#   upgrade (k8s_fabric_peer_upgrade_chaincodes). It must wait while the peer
#   answers with its own errors (not up yet, chaincode still launching) and
#   pass only once the chaincode itself answers, or the upgrade takes the
#   next peer down while this one still can't endorse.
# - use_collections_file in channel-utils.sh
#   (k8s_fabric_chaincode_collections_file). Unset, the scripts must keep the
#   CLI pod's collections file; set, they must copy the file into the pod and
#   use the copy.
# - check_chaincode_image in channel-utils.sh, which install-chaincode.sh
#   runs for in-peer chaincode: it must fail when the peer's Docker sidecar
#   has no image for the installed package (a Fabric 2.5 build whose pull
#   failed), and pass when it does or when the peer has no sidecar.
#
# A fake kubectl answers "get pod" with one CLI pod, records "cp", and
# answers "exec" from a list of canned outputs, one per call.
# CI: the fabric3-upgrade job of .github/workflows/mars-ci.yml.

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCRIPTS="$ROOT/ansible-roles/k8s_fabric_scripts/files/scripts"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

FAILS=0
check() { # check <name> <want> <got>
  if [ "$2" = "$3" ]; then printf 'ok   %s\n' "$1"; else
    printf 'FAIL %s (got "%s", want "%s")\n' "$1" "$3" "$2"
    FAILS=$((FAILS + 1))
  fi
}

mkdir -p "$TMP/bin"
cat >"$TMP/bin/kubectl" <<'SH'
#!/usr/bin/env bash
# The fake cluster: see the header of test-chaincode-scripts.sh.
args=" $* "
case "$args" in
  *" get pod"*|*" get pods"*)
    echo "fabric-cli0-org1-abc" ;;
  *" cp "*)
    echo "$*" >>"$FAKE_DIR/cp.log" ;;
  *" exec "*)
    n="$(cat "$FAKE_DIR/calls" 2>/dev/null || echo 0)"
    n=$((n + 1)); echo "$n" >"$FAKE_DIR/calls"
    line="$(sed -n "${n}p" "$FAKE_DIR/answers")"
    [ -n "$line" ] || line="$(tail -n 1 "$FAKE_DIR/answers")"
    rc="${line%%|*}"; out="${line#*|}"
    echo "$out" >&2
    exit "$rc" ;;
esac
SH
chmod +x "$TMP/bin/kubectl"
export PATH="$TMP/bin:$PATH" FAKE_DIR="$TMP"

launch() { # launch <answers...>: run the check with these exec answers
  rm -f "$TMP/calls"
  printf '%s\n' "$@" >"$TMP/answers"
  NAMESPACE=fabric-org1 FABRIC_DOMAIN=luther.systems WHICH=0 PEER_ORG=org1 \
    CHANNEL=luther CHAINCODES="cc1" TRIES=4 WAIT_SECONDS=0 \
    "$SCRIPTS/chaincode-launch-check.sh" >/dev/null 2>&1 && echo pass || echo fail
}

check "chaincode answers at once" pass \
  "$(launch '1|Error: endorsement failure during query. response: status:500 message:"expected exactly two arguments"')"
check "query succeeds" pass "$(launch '0|{}')"
check "waits for the peer, then passes" pass \
  "$(launch '1|Error: failed to create new connection: context deadline exceeded' \
    '1|Error: endorsement failure during query. response: status:500 message:"error in simulation: failed to execute transaction: could not launch chaincode"' \
    '1|Error: endorsement failure during query. response: status:500 message:"expected exactly two arguments"')"
check "an unknown error without a chaincode answer is not a launch" fail \
  "$(launch '1|Error: something else went wrong')"
check "a channel the peer lacks is not a launch" fail \
  "$(launch "1|Error: endorsement failure during query. response: status:500 message:\"channel 'luther' not found\"")"
check "a chaincode name the channel lacks is not a launch" fail \
  "$(launch '1|Error: endorsement failure during query. response: status:500 message:"make sure the chaincode substrate_bil has been successfully defined on channel luther and try again: chaincode substrate_bil not found"')"
check "access denied is not a launch" fail \
  "$(launch '1|Error: endorsement failure during query. response: status:500 message:"access denied for [chaincode query]"')"
check "a launch that never finishes fails" fail \
  "$(launch '1|Error: endorsement failure during query. response: status:500 message:"could not launch chaincode: timeout expired"')"
check "tries each chaincode" 3 "$(
  rm -f "$TMP/calls"; echo '0|{}' >"$TMP/answers"
  NAMESPACE=fabric-org1 FABRIC_DOMAIN=luther.systems WHICH=0 PEER_ORG=org1 CHANNEL=luther \
    CHAINCODES="a b c" TRIES=2 WAIT_SECONDS=0 "$SCRIPTS/chaincode-launch-check.sh" >/dev/null 2>&1
  cat "$TMP/calls")"

collections() { # collections [file]: COLLECTIONS_PATH after use_collections_file
  (
    NAMESPACE=fabric-org1 CC_NAME=substrate_claim COLLECTIONS_FILE="${1:-}"
    # shellcheck source=/dev/null
    source "$SCRIPTS/channel-utils.sh"
    use_collections_file fabric-cli0-org1-abc
    echo "$COLLECTIONS_PATH"
  ) 2>/dev/null
}
rm -f "$TMP/cp.log"
check "no collections file keeps the CLI pod's" \
  /etc/hyperledger/fabric/collections-config/collections.json "$(collections)"
check "no collections file copies nothing" "" "$(cat "$TMP/cp.log" 2>/dev/null)"
echo '[]' >"$TMP/claim.json"
check "a collections file is used from the pod" /tmp/collections-substrate_claim.json \
  "$(collections "$TMP/claim.json")"
check "a collections file is copied into the pod" \
  "cp $TMP/claim.json fabric-org1/fabric-cli0-org1-abc:/tmp/collections-substrate_claim.json" \
  "$(cat "$TMP/cp.log")"
check "a missing collections file stops the script" "" "$(collections "$TMP/missing.json")"

# check_chaincode_image, with its own fake: "get pod" lists the peer pod's
# containers (FAKE_CONTAINERS), and "exec" lists the sidecar's images
# (FAKE_IMAGES).
mkdir -p "$TMP/bin2"
cat >"$TMP/bin2/kubectl" <<'SH'
#!/usr/bin/env bash
case " $* " in
  *" get pod "*) echo "$FAKE_CONTAINERS" ;;
  *" exec "*) printf '%s\n' $FAKE_IMAGES ;;
  *" logs "*) echo "dockercontroller build log" ;;
esac
SH
chmod +x "$TMP/bin2/kubectl"
image() { # image <containers> <images> [package id]: pass or fail
  (
    export PATH="$TMP/bin2:$PATH" FAKE_CONTAINERS="$1" FAKE_IMAGES="$2"
    NAMESPACE=fabric-org1
    # shellcheck source=/dev/null
    source "$SCRIPTS/channel-utils.sh"
    check_chaincode_image fabric-peer0-org1-abc "${3:-cc-v1:abc123}"
  ) >/dev/null 2>&1 && echo pass || echo fail
}
sidecar="fabric-peer docker-chaincodes"
check "the built image passes" pass \
  "$(image "$sidecar" "hyperledger/fabric-baseos dev-peer0.org1.luther.systems-cc-v1-abc123-ff00")"
check "an upper-case label matches Fabric's lower-cased image" pass \
  "$(image "$sidecar" "dev-peer0.org1.luther.systems-cc-v1-abc123-ff00" CC-v1:abc123)"
check "no image for the package fails" fail \
  "$(image "$sidecar" "hyperledger/fabric-baseos dev-peer0.org1.luther.systems-cc-v0-0ld000-ff00")"
check "another package's image is not this one" fail \
  "$(image "$sidecar" "dev-peer0.org1.luther.systems-cc-v1-abc1234-ff00")"
check "a peer without the Docker sidecar is skipped" pass "$(image "fabric-peer" "")"
check "quiet prints nothing" "" "$(
  export PATH="$TMP/bin2:$PATH" FAKE_CONTAINERS="$sidecar" FAKE_IMAGES="other"
  NAMESPACE=fabric-org1
  # shellcheck source=/dev/null
  source "$SCRIPTS/channel-utils.sh"
  check_chaincode_image fabric-peer0-org1-abc cc-v1:abc123 quiet 2>&1 || true)"

# installed_package_label, which install-chaincode.sh compares with the
# label it would write: the fake "exec" prints FAKE_IMAGES as the label.
label() { # label <exec output> [fail]: the label, or "error"
  (
    export PATH="$TMP/bin2:$PATH" FAKE_IMAGES="$1"
    NAMESPACE=fabric-org1
    # shellcheck source=/dev/null
    source "$SCRIPTS/channel-utils.sh"
    if [ -n "${2:-}" ]; then kubectl() { return 1; }; fi
    installed_package_label fabric-cli0-org1-abc cc-v1:abc123 || echo error
  ) 2>/dev/null
}
check "the installed package's label" substrate-orders-2-300-0 "$(label substrate-orders-2-300-0)"
check "no label file: empty" "" "$(label "")"
check "a failed read is an error" error "$(label x fail)"

[ "$FAILS" = 0 ] || { echo "$FAILS failed"; exit 1; }
echo "all passed"
