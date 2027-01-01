#!/usr/bin/env bash
#
# scripts/test-chaincode-scripts.sh
#
# Tests helpers of the Fabric scripts that take no network to check:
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
# - install-chaincode.sh's label check (CHECK_LABEL_ONLY) and
#   installed_package_label: an external or CCaaS package that this script
#   made must name the server CC_LABEL names, or a peer installed later
#   would get another package for the same definition.
# - commit-readiness.sh: it must name the organizations that have not
#   approved, because other operators can run them.
# - create-channel.sh with ORDERERC=0, for an operator whose network has its
#   orderers elsewhere: it must not join orderers or create a channel, and
#   upgrade-pauser.sh must still wait for a peer that is behind.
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

# install-chaincode.sh's label check (CHECK_LABEL_ONLY), with a fake that
# answers queryinstalled with FAKE_INSTALLED and the installed package's
# label with FAKE_LABEL_<package hash>.
mkdir -p "$TMP/bin3"
cat >"$TMP/bin3/kubectl" <<'SH'
#!/usr/bin/env bash
case " $* " in
  *" get pods "*) echo "pod/fabric-cli0-org1-abc" ;;
  *" queryinstalled "*) [ "$FAKE_INSTALLED" != FAIL ] || exit 1; echo "$FAKE_INSTALLED" ;;
  *" exec "*)
    id="${*: -1}"; v="FAKE_LABEL_${id##*:}"; echo "${!v:-}" ;;
esac
SH
chmod +x "$TMP/bin3/kubectl"
installed() { # installed <label:hash>...: queryinstalled's JSON
  local l sep="" out='{"installed_chaincodes": ['
  for l in "$@"; do out="$out$sep{\"label\": \"${l%%:*}\", \"package_id\": \"$l\"}"; sep=", "; done
  echo "$out]}"
}
label_check() { # label_check <installed JSON>: pass or fail, for CC_LABEL substrate-orders-2-300-0
  (
    cd "$TMP"
    export PATH="$TMP/bin3:$PATH" FAKE_INSTALLED="$1" CHECK_LABEL_ONLY=true
    "$SCRIPTS/install-chaincode.sh" org1 0 cc 2.300.0 substrate-orders-2-300-0 2016-01-01T00:00:00Z False True
  ) >/dev/null 2>&1 && echo pass || echo fail
}
export FAKE_LABEL_aaa=substrate-orders-2-300-0 FAKE_LABEL_bbb=substrate-2-300-0
check "label check: nothing installed" pass "$(label_check '{}')"
check "label check: the same server name" pass "$(label_check "$(installed cc-2.300.0:aaa)")"
check "label check: another server name is refused" fail "$(label_check "$(installed cc-2.300.0:bbb)")"
check "label check: another installer's package first does not hide ours" fail \
  "$(label_check "$(installed cc_2.300.0:ccc cc-2.300.0:bbb)")"
check "label check: a peer that can't list its chaincodes fails" fail "$(label_check FAIL)"
check "label check: in-peer chaincode is not checked" pass "$(
  cd "$TMP"
  export PATH="$TMP/bin3:$PATH" FAKE_INSTALLED="$(installed cc-2.300.0:bbb)" CHECK_LABEL_ONLY=true
  "$SCRIPTS/install-chaincode.sh" org1 0 cc 2.300.0 substrate-orders-2-300-0 2016-01-01T00:00:00Z False False \
    >/dev/null 2>&1 && echo pass || echo fail)"

# A peer that answers on stdout, and a channel that the orderer does not serve.
mkdir -p "$TMP/bin4"
cat >"$TMP/bin4/kubectl" <<'SH'
#!/usr/bin/env bash
case " $* " in
  *" get pod"*) echo "fabric-cli0-org2-abc" ;;
  *checkcommitreadiness*) echo "$FAKE_APPROVALS" ;;
  *"channel fetch"*) exit 1 ;;
  *) echo "$*" >>"$FAKE_DIR/other.log" ;;
esac
SH
chmod +x "$TMP/bin4/kubectl"
readiness() {
  (export PATH="$TMP/bin4:$PATH" FAKE_APPROVALS="$1"
    "$SCRIPTS/commit-readiness.sh" org2 cc 2.300.0 "OR('Org2MSP.member')" 1 2>/dev/null) || echo "rc $?"
}
check "readiness: every organization approved" "" \
  "$(readiness '{"approvals":{"Org1MSP":true,"Org2MSP":true}}')"
check "readiness: the missing organizations are named" "Org1MSP, az-deMSP
rc 3" "$(readiness '{"approvals":{"Org1MSP":false,"Org2MSP":true,"az-deMSP":false}}')"
check "readiness: an answer that cannot be read is not a missing approval" "other" \
  "$(readiness 'not json' | sed 's/^rc 3$/missing/; s/^rc .*/other/')"

no_orderers() { # no_orderers <channel participation>
  (cd "$TMP"
    export PATH="$TMP/bin4:$PATH" ORDERERC=0 CHANNEL_ORG=org2 CHANNEL_PARTICIPATION="$1" \
      CHANNEL_FETCH_TRIES=1 CHANNEL_FETCH_WAIT=0
    "$SCRIPTS/create-channel.sh" 2>&1 | grep -v '^+' | tail -n 1)
}
: >"$TMP/other.log"
check "no orderers here: waits for the other operator's channel" \
  "orderer0.luther.systems:7050 does not serve luther" "$(no_orderers true)"
check "no orderers here: does not create a channel" \
  "orderer0.luther.systems:7050 does not serve luther. Its operator must create the channel first." \
  "$(no_orderers false)"
check "no orderers here: no osnadmin and no channel create" 0 \
  "$(grep -c -e osnadmin -e 'channel create' "$TMP/other.log" || true)"

# upgrade-pauser.sh with no orderers of its own: a peer behind the network's
# first orderer must not pass.
mkdir -p "$TMP/bin5"
cat >"$TMP/bin5/kubectl" <<'SH'
#!/usr/bin/env bash
case " $* " in
  *" get pod"*) echo "fabric-peer0-org2-abc 1/1 Running" ;;
  *"channel fetch"*"orderer0."*) echo "Received block: 9" ;;
  *getinfo*)
    n="$(cat "$FAKE_DIR/asked" 2>/dev/null || echo 0)"; n=$((n + 1)); echo "$n" >"$FAKE_DIR/asked"
    if [ "$n" = 1 ]; then echo 'Blockchain info: {"height":2}'; else echo 'Blockchain info: {"height":10}'; fi ;;
esac
SH
chmod +x "$TMP/bin5/kubectl"
rm -f "$TMP/asked"
(export PATH="$TMP/bin5:$PATH" PAUSING_AT=peer WHICH=0 CHANNEL=luther ORDERERC=0 PEER_ORG=org2 \
  FABRIC_DOMAIN=luther.systems NAMESPACE=fabric-org2
  sleep() { :; }; export -f sleep
  "$SCRIPTS/upgrade-pauser.sh" >/dev/null 2>&1) || true
check "no orderers here: a peer that is behind is waited for" 2 "$(cat "$TMP/asked")"

[ "$FAILS" = 0 ] || { echo "$FAILS failed"; exit 1; }
echo "all passed"
