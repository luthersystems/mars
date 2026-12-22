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

if ! package_id="$(chaincodePackageID "$pod" "$CC_NAME" "$CC_VERSION")"; then
    echo "chaincode not installed on peer" >&2
    exit 1
fi

ORDERER_TLSCA_CERT="$(pod_exec "$pod" cat "$ORDERER_CA")"

if [ -z "$ORDERER_TLSCA_CERT" ]; then
  echo "orderer tlsca cert not found" >&2
  exit 1
fi

COLLECTIONS_CONFIG="$(pod_exec "$pod" cat "$COLLECTIONS_PATH")"

if [ -z "$COLLECTIONS_CONFIG" ]; then
  echo "collections config not found" >&2
  exit 1
fi


cat << EOSCRIPT
#!/bin/bash

cat > orderer-tlsca.pem <<EOF
$ORDERER_TLSCA_CERT
EOF

cat > collections.json <<EOF
$COLLECTIONS_CONFIG
EOF

# If the orderer requires client TLS, set ORDERER_CLIENT_CERT and
# ORDERER_CLIENT_KEY to this peer's TLS cert and key before running.
CLIENT_AUTH_ARGS=()
if [ -n "\${ORDERER_CLIENT_CERT:-}" ]; then
  CLIENT_AUTH_ARGS=(--clientauth --certfile "\$ORDERER_CLIENT_CERT" --keyfile "\$ORDERER_CLIENT_KEY")
fi

peer lifecycle chaincode approveformyorg \\
  --tls --cafile orderer-tlsca.pem --orderer "$ORDERER" \\
  \${CLIENT_AUTH_ARGS[@]+"\${CLIENT_AUTH_ARGS[@]}"} \\
  --channelID "$CHANNEL" \\
  --name "$CC_NAME" --version "$CC_VERSION" \\
  --collections-config collections.json \
  --signature-policy "$ENDORSEMENT_POLICY" \\
  --sequence "$SEQ_NO" \\
  --package-id \$PACKAGE_ID
EOSCRIPT
