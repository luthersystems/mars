#!/bin/bash

set -x

ORG=$1
MSP=$2
NAMESPACE="fabric-$ORG"

source "${BASH_SOURCE%/*}/channel-utils.sh"

CHANNELBLOCK=${CHANNEL}.block
ANCHORTX=./channel-artifacts/${MSP}anchors.tx

pod="$(select_first_cli_pod "$ORG" 0)"

LOCAL_CONFIG_JSON="$(mktemp "/tmp/${CHANNELBLOCK}.json.XXXXXX")"
function cleanup {
    rm -f "$LOCAL_CONFIG_JSON"
}
trap cleanup EXIT INT QUIT TERM

"${BASH_SOURCE%/*}/get-channel-config.sh" "$ORG" "$LOCAL_CONFIG_JSON"
if [[ $? -ne 0 ]]; then
    echo "Error: Failed to get channel config" >&2
    exit 1
fi

# The MSP ID goes in as a jq argument: spliced into the filter, an MSP ID
# with a hyphen (az-deMSP) parses as a subtraction and jq fails.
if ! anchor_peers_set=$(jq -r --arg msp "$MSP" '.channel_group.groups.Application.groups[$msp].values.AnchorPeers.value.anchor_peers | length' "${LOCAL_CONFIG_JSON}"); then
    echo "Error: Failed to parse JSON using jq" >&2
    exit 1
fi

if [[ $anchor_peers_set -ne 0 ]]; then
    echo "Anchor peers have already been initialized for $MSP" >&2
    exit 0
fi

# Update the anchor peers
pod_exec "$pod" \
    peer channel update \
    -f "$ANCHORTX" \
    -o "$ORDERER" -c "$CHANNEL" \
    "${ORDERER_TLS_ARGS[@]}"

if [[ $? -ne 0 ]]; then
    echo "Unable to set anchor peers for $MSP" >&2
    exit 1
fi
