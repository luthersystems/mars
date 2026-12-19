#!/usr/bin/env bash
#
# chaincode-launch-check.sh: after a peer restarts in a Fabric upgrade, start
# each named chaincode on that peer and wait until it answers.
#
# Why: the upgrade pauser waits for the peer to catch up on blocks, but an
# in-peer chaincode starts only on the first call the peer endorses. If that
# first call comes after the next peer of the org is already down, the org
# has no peer that can endorse until the launch finishes, and a launch that
# must build the chaincode image can run for minutes. A launch that runs past
# the peer's chaincode startup timeout also holds the peer's ledger commit
# lock while it waits, so the peer stops committing blocks too. Calling each
# chaincode here, one peer at a time, moves that wait to where the upgrade
# can afford it. (Found on a 16-peer network with three chaincodes:
# luthersystems/ics-substrate-bench, upgrade/network/README.md.)
#
# A chaincode counts as started only when the query got an answer: exit 0,
# or an error response ("response: status:") that is not one of the peer's
# own refusals listed in started(). Any other output, such as a connection
# error with no response, means it has not started. The query itself is a
# method no chaincode has; what the chaincode answers does not matter.
#
# Env: WHICH (peer index), PEER_ORG, CHANNEL, CHAINCODES (space separated),
# NAMESPACE and FABRIC_DOMAIN (channel-utils.sh), TRIES (default 60) and
# WAIT_SECONDS between tries (default 10).

set -o errexit
set -o nounset
set -o pipefail

source "${BASH_SOURCE%/*}/channel-utils.sh"

TRIES="${TRIES:-60}"
WAIT_SECONDS="${WAIT_SECONDS:-10}"
pod="$(select_first_cli_pod "$PEER_ORG" "$WHICH")"
if [ -z "$pod" ]; then
  echo "no CLI pod for peer $WHICH of $PEER_ORG" >&2
  exit 1
fi

# The peer wraps its own refusals in the same "response: status:500"
# envelope as the chaincode's answer, so each peer-side refusal is listed:
# not started yet (launch, connection, timeout), and not runnable at all
# (no such channel or chaincode definition, not installed, access denied).
# A name typed wrong in k8s_fabric_peer_upgrade_chaincodes fails here
# instead of passing.
started() { # started OUTPUT RC: did the query reach the chaincode?
  if grep -qiE "could not launch|timeout|deadline exceeded|unavailable|container exited|connection refused|not installed|could not find chaincode|successfully defined|not found|access denied|failed to create new connection|error in simulation" <<<"$1"; then
    return 1
  fi
  [ "$2" = 0 ] || grep -q "response: status:" <<<"$1"
}

for cc in $CHAINCODES; do
  for try in $(seq "$TRIES"); do
    rc=0
    out="$(pod_exec "$pod" peer chaincode query -C "$CHANNEL" -n "$cc" -c '{"Args":["launch-check"]}' 2>&1)" || rc=$?
    if started "$out" "$rc"; then
      echo "$cc answers on peer $WHICH of $PEER_ORG" >&2
      continue 2
    fi
    echo "$cc on peer $WHICH of $PEER_ORG (try $try): $(tail -n 1 <<<"$out")" >&2
    sleep "$WAIT_SECONDS"
  done
  echo "$cc did not start on peer $WHICH of $PEER_ORG" >&2
  exit 1
done
