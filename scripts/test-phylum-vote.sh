#!/usr/bin/env bash
#
# scripts/test-phylum-vote.sh
#
# Tests init-phylum.sh and phylum-vote.sh, which put a phylum version in
# service on a network with or without voting (docs/voting.md). One script
# serves both networks, so what must not break is:
#
# - a network without voting, or with a shiroclient from before it, gets the
#   install it always had;
# - a vote that cannot be read stops the deploy and changes nothing;
# - a deploy never votes, and says "waits" (exit 4) and not "failed" while
#   the vote is open;
# - the configuration is written only when this run makes the version live:
#   it is not part of the vote, and the live version reads it;
# - phylum-vote.sh can run again, and approves only the fingerprint it is
#   given.
#
# A fake kubectl answers for the pod and records what the scripts ran in it.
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
    cat "$TMP/out"
    FAILS=$((FAILS + 1))
  fi
}

mkdir -p "$TMP/bin"
cat >"$TMP/bin/kubectl" <<'SH'
#!/usr/bin/env bash
args=" $* "
case "$args" in
  *" get pod"*) echo pod/shiroclient-cli-abc ;;
  *" vote status --json "*)
    [ ! -s "$FAKE_DIR/status.err" ] || { cat "$FAKE_DIR/status.err" >&2; exit 1; }
    cat "$FAKE_DIR/status.json" ;;
  *" vote fingerprint "*) echo mine ;;
  *" get_phyla "*) cat "$FAKE_DIR/phyla.json" ;;
  *set_app_control_property*) echo config >>"$FAKE_DIR/ran" ;;
  *" init "*) echo "init ${args##* init }" >>"$FAKE_DIR/ran"; exit "$(cat "$FAKE_DIR/init.rc")" ;;
  *" vote "*) echo "${args##* latest }" >>"$FAKE_DIR/ran" ;;
  *) cat >/dev/null ;;
esac
SH
chmod +x "$TMP/bin/kubectl"
export PATH="$TMP/bin:$PATH" FAKE_DIR="$TMP"
export NAMESPACE=shiroclient-cli SHIRO_TX_COMMIT_TIMEOUT=5s SHIRO_TX_TIMEOUT=5s

# reset [STATUS_JSON]: a new fake network. No status: no voting in the
# shiroclient.
reset() {
  : >"$TMP/ran"
  : >"$TMP/status.err"
  echo 0 >"$TMP/init.rc"
  echo '{"phyla":[{"phylum_id":"v1","status":"IN_SERVICE","init_timestamp":"2026-02-01"},{"phylum_id":"v0b","status":"IN_SERVICE","init_timestamp":"2026-01-01"},{"phylum_id":"v0","status":"DISABLED","init_timestamp":"2026-03-01"}]}' >"$TMP/phyla.json"
  if [ $# -gt 0 ]; then echo "$1" >"$TMP/status.json"; else
    echo 'Error: unknown command "vote" for "shiroclient"' >"$TMP/status.err"
  fi
}
# init / vote: run the script; print its exit status and what it ran.
run() {
  local rc=0
  "$@" >"$TMP/out" 2>&1 || rc=$?
  echo "$rc: $(sed 's/  */ /g; s/ $//' "$TMP/ran" | paste -sd '|' -)"
}
init() { run bash "$SCRIPTS/init-phylum.sh" v3.0.0 "$1"; }
vote() { run bash "$SCRIPTS/phylum-vote.sh" v3.0.0 "$@"; }

INSTALL="config|init --seed-size 4096 --iterations 0 v2 /phylum/phylum.zip"

reset
check "old shiroclient: install as always" "0: $INSTALL" "$(init v2)"
reset
echo 'Error: this chaincode has no voting' >"$TMP/status.err"
check "old chaincode: install as always" "0: $INSTALL" "$(init v2)"
reset '{"on":false}'
check "voting off: install as always" "0: $INSTALL" "$(init v2)"
reset '{"on":false}'
check "voting off: the version in service is left alone" "0: " "$(init v1)"
reset '{"on":false}'
check "voting off: a disabled version stops" "1: " "$(init v0)"
reset
echo 'Error: connection refused' >"$TMP/status.err"
check "a vote that cannot be read stops and changes nothing" "1: " "$(init v2)"

# A deploy that stopped half way in the migrations must go on with them, and
# not report "in service" on data that is half migrated.
MIGRATE="vote migrate -l 5"
for s in '{"on":false}' ''; do
  reset "${s:-x}"
  [ -n "$s" ] || echo 'Error: this chaincode has no voting' >"$TMP/status.err"
  check "voting off: a second run goes on with the migrations (${s:-old chaincode})" "0: $MIGRATE" \
    "$(SHIRO_MIGRATIONS=5 init v1)"
  reset "${s:-x}"
  [ -n "$s" ] || echo 'Error: this chaincode has no voting' >"$TMP/status.err"
  check "voting off: but not for a version that is not the latest (${s:-old chaincode})" "0: " \
    "$(SHIRO_MIGRATIONS=5 init v0b)"
done
reset
check "old shiroclient: migrations are refused before the install" "1: " "$(SHIRO_MIGRATIONS=5 init v2)"

live='"on":true,"you":"Org1MSP","round":3,"live":{"version":"v1","fingerprint":"old"}'
proposed() { # proposed <how> [fingerprint]
  echo "{$live,\"code\":[{\"version\":\"v2\",\"fingerprint\":\"${2:-mine}\",\"tx_id\":\"t1\"}],\"verdicts\":[{\"how\":\"$1\",\"why\":\"v2 has 1 of the 2 votes it needs\"}]}"
}

reset "{$live,\"code\":[]}"
echo 4 >"$TMP/init.rc"
check "voting on: the first run proposes, writes no configuration and waits" \
  "4: init --seed-size 4096 --iterations 0 --fits ok v2 /phylum/phylum.zip" "$(SHIRO_VOTE_FITS=ok init v2)"
reset "$(proposed "")"
check "voting on: a run while the vote is open only waits" "4: " "$(init v2)"
check "voting on: it says what is missing" 1 "$(grep -c 'waits for the organizations. vote: v2 has 1 of the 2' "$TMP/out")"
reset "$(proposed "" other)"
check "voting on: the same version with other code is an error" "1: " "$(init v2)"
reset "$(proposed regular)"
check "voting on: after the vote the run makes it live, with its configuration" "0: $INSTALL" "$(init v2)"
reset "$(proposed regular other)"
check "voting on: other code than approved is refused before its configuration is written" "1: " "$(init v2)"
reset "{$live,\"code\":[]}"
check "voting on: the live version is left alone" \
  "0: init --seed-size 4096 --iterations 0 v1 /phylum/phylum.zip" "$(init v1)"
check "voting on: and the role reads that as unchanged" 1 \
  "$(grep -cx 'Phylum version is initialized and in service' "$TMP/out")"

reset
check "vote: a network from before voting is an error" "1: " "$(vote propose v2)"
reset "{$live,\"code\":[]}"
check "vote: propose sends the package" \
  "0: vote propose v2 /phylum/phylum.zip --fits See the change note in the package." "$(vote propose v2)"
reset "$(proposed "")"
check "vote: propose again does nothing" "0: " "$(vote propose v2)"
reset "{$live,\"code\":[],\"versions\":[{\"version\":\"v2\",\"fingerprint\":\"mine\"}]}"
check "vote: propose to go back sends no package" \
  "0: vote propose v2 --fits See the change note in the package." "$(vote propose v2)"
reset "$(proposed "")"
check "vote: approve votes for the given fingerprint" "0: vote cast v2 given --reason read" \
  "$(SHIRO_VOTE_REASON=read vote approve v2 given)"
ballot() { # ballot <round> <proposal>
  proposed "" | sed "s/^{/{\"code_ballots\":[{\"msp\":\"Org1MSP\",\"id\":\"v2\",\"fingerprint\":\"mine\",\"round\":$1,\"proposal\":\"$2\"}],/"
}
reset "$(ballot 3 t1)"
check "vote: approve again does nothing" "0: " "$(vote approve v2 mine)"
reset "$(ballot 2 t1)"
check "vote: an equal vote of an earlier round is cast again" "0: vote cast v2 mine --reason" "$(vote approve v2 mine)"
reset "$(ballot 3 t0)"
check "vote: an equal vote for a withdrawn proposal is cast again" "0: vote cast v2 mine --reason" \
  "$(vote approve v2 mine)"
reset "$(proposed "")"
check "vote: withdraw with no vote does nothing" "0: " "$(vote withdraw)"
reset "$(ballot 3 t1)"
check "vote: withdraw takes the vote back" "0: vote withdraw" "$(vote withdraw)"

echo '{"code":"majority"}' >"$TMP/charter.json"
reset '{"on":false,"you":"Org1MSP"}'
check "vote: propose-charter starts a vote on voting" "0: vote propose-charter /tmp/charter.json --reason" \
  "$(vote propose-charter "$TMP/charter.json")"
reset '{"on":false,"you":"Org1MSP","charters":[{"id":"c1","charter":{"code":"majority","forced":{"may":"off"},"voters":[{"msp":"Org1MSP","votes":1},{"msp":"Org2MSP","votes":1}],"wait":"2h"}}]}'
# The ledger sorts the voters and writes the wait in its short form.
echo '{"voters":[{"msp":"Org2MSP","name":"","votes":1},{"msp":"Org1MSP","votes":1}],"forced":{"may":"off"},"code":"majority","wait":"120m"}' \
  >"$TMP/charter.json"
check "vote: the same charter again does nothing" "0: " "$(vote propose-charter "$TMP/charter.json")"
sed -i 's/120m/121m/' "$TMP/charter.json"
check "vote: a charter with another wait is a new proposal" "0: vote propose-charter /tmp/charter.json --reason" \
  "$(vote propose-charter "$TMP/charter.json")"
adopted='{"on":true,"you":"Org1MSP","charter_number":1,"charter_hash":"c0","charter_ballots":[{"msp":"Org1MSP","id":"c1","round":1,"proposal":"t1"}]}'
reset "$adopted"
check "vote: adopt-charter puts it into effect" "0: vote adopt-charter c1" "$(vote adopt-charter c1)"
reset "$adopted"
check "vote: adopt-charter again does nothing" "0: " "$(vote adopt-charter c0)"
reset "$adopted"
check "vote: withdraw-charter takes the charter vote back" "0: vote withdraw --charter" "$(vote withdraw-charter)"
reset '{"on":true,"you":"Org1MSP","charter_number":2,"charter_ballots":[{"msp":"Org1MSP","id":"c1","round":1,"proposal":"t1"}]}'
check "vote: withdraw-charter with no open vote does nothing" "0: " "$(vote withdraw-charter)"
reset '{"on":true,"you":"Org1MSP","charters":[{"id":"end-voting","charter":null}]}'
check "vote: to end voting again does nothing" "0: " "$(vote propose-charter end)"
reset '{"on":false,"you":"Org1MSP"}'
check "vote: to end voting that is off does nothing" "0: " "$(vote propose-charter end)"
reset '{"on":false,"you":"Org1MSP","charter_number":0,"charters":[{"id":"c1","tx_id":"t1"}],"charter_ballots":[{"msp":"Org1MSP","id":"c1","round":0,"proposal":"t1"}]}'
check "vote: accept-charter again does nothing" "0: " "$(vote accept-charter c1)"
reset '{"on":false,"you":"Org1MSP","charter_number":0,"charters":[{"id":"c1","tx_id":"t2"}],"charter_ballots":[{"msp":"Org1MSP","id":"c1","round":0,"proposal":"t1"}]}'
check "vote: a charter that was proposed again is accepted again" "0: vote cast-charter c1 --reason" "$(vote accept-charter c1)"

if [ "$FAILS" -gt 0 ]; then
  echo "$FAILS failed"
  exit 1
fi
