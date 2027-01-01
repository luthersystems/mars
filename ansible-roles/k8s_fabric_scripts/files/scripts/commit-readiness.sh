#!/bin/bash

set -euxo pipefail

ORG=$1
CC_NAME=$2
CC_VERSION=$3
ENDORSEMENT_POLICY=$4
SEQ_NO=$5

NAMESPACE="fabric-$ORG"

source "${BASH_SOURCE%/*}/channel-utils.sh"

pod="$(select_first_cli_pod "$ORG" 0)"
use_collections_file "$pod"

# check whether this org sees all orgs as approving the chaincode. Those that
# have not go to stdout, because on a network of several operators the person
# who reads the failure must know whom to ask. Status 3 means only this. Any
# other failure, such as a peer that does not answer, has another status.
approvals="$(chaincodeApprovals "$pod")"
missing="$(jq -r '.approvals | to_entries | map(select(.value | not) | .key) | join(", ")' <<<"$approvals")"
if [[ -n "$missing" ]]; then
    echo "$missing"
    echo "${ORG} does not see chaincode approval from all orgs: $missing" >&2
    exit 3
fi

echo "${ORG} sees chaincode approval from all orgs" >&2
