#!/bin/bash

set -euxo pipefail

ORG=$1
MSP=$2
CC_NAME=$3
CC_VERSION=$4
ENDORSEMENT_POLICY=$5
SEQ_NO=$6
NAMESPACE="fabric-$ORG"

source "${BASH_SOURCE%/*}/channel-utils.sh"

pod="$(select_first_cli_pod "$ORG" 0)"
use_collections_file "$pod"

approvedByOrg() {
    POD=$1

    # check whether this org has approved the chaincode. The MSP ID goes in
    # as a jq argument, not spliced into the filter: .approvals.az-deMSP
    # parses as a subtraction, so an MSP ID with a hyphen made jq fail and
    # the org look as if it had not approved.
    chaincodeApprovals "$POD" |
        jq -er --arg msp "$MSP" '.approvals[$msp] == true'
}

if ! package_id="$(chaincodePackageID "$pod" "$CC_NAME" "$CC_VERSION")"; then
    echo "chaincode not installed on peer" >&2
    exit 1
fi

changed=0
if ! approvedByOrg "$pod"; then
    if ! pod_exec "$pod" peer lifecycle chaincode approveformyorg \
             --channelID "$CHANNEL" "${ORDERER_TLS_ARGS[@]}" \
             --orderer "$ORDERER" \
             --name "$CC_NAME" --version "$CC_VERSION" \
             --collections-config "$COLLECTIONS_PATH" \
             --signature-policy "$ENDORSEMENT_POLICY" \
             --sequence "$SEQ_NO" \
             --package-id "$package_id"
    then
        echo "Failed to approve chaincode" >&2
        exit 1
    fi
    changed=1
fi

if [[ "$changed" -eq 0 ]]; then
    echo "${ORG} has already approved the chaincode" >&2
else
    echo "${ORG} has approved the chaincode" >&2
fi
