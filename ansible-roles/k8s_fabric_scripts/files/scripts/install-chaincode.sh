#!/bin/bash

set -euxo pipefail

ORG=$1
PEER_IDX=$2
CC_NAME=$3
CC_VERSION=$4
CC_LABEL=$5
TIMESTAMP=$6
EXTERNALCC=$7
CCAAS=$8

NAMESPACE="fabric-$ORG"

source "${BASH_SOURCE%/*}/channel-utils.sh"

pod="$(select_first_cli_pod "$ORG" "$PEER_IDX")"

# check_image IDS [quiet]: for in-peer chaincode, check that the peer
# really built an image for this script's package among IDS, one per line
# (check_chaincode_image in channel-utils.sh says why). The peer is its
# Running pod, so a rerun just after a restart doesn't read the old pod.
check_image() {
	if [ "$EXTERNALCC" == "True" ] || [ "$CCAAS" == "True" ]; then
		return 0
	fi
	local peer id
	peer="$(kubectl -n "$NAMESPACE" get pods --field-selector=status.phase=Running -o name \
		-l "app.kubernetes.io/component=bcpeer,fabric/organization=${ORG},fabric/organization-index=${PEER_IDX}" |
		sed 's!^pod/!!' | head -n 1)"
	if [ -z "$peer" ]; then
		echo "No running peer pod for ${ORG} peer ${PEER_IDX}" >&2
		return 1
	fi
	# Only the package this script installs, labelled NAME-VERSION:
	# chaincodePackageID also matches NAME_VERSION, a label another
	# installer may have left, whose image is not this run's concern.
	while read -r id; do
		[[ "$id" == "${CC_NAME}-${CC_VERSION}:"* ]] || continue
		check_chaincode_image "$peer" "$id" "${2:-}" || return 1
	done <<<"$1"
}

# check_label IDS: for an external or CCaaS chaincode, refuse a package
# this script made (labelled NAME-VERSION) whose server name differs from
# CC_LABEL. The name is part of the package (the address in its
# connection.json), and a peer keeps a package it has, so a peer installed
# later would get a different package for the same definition. Packages
# with another label are another installer's and are not checked.
check_label() {
	if [ "$EXTERNALCC" != "True" ] && [ "$CCAAS" != "True" ]; then
		return 0
	fi
	local id have
	while read -r id; do
		[[ "$id" == "${CC_NAME}-${CC_VERSION}:"* ]] || continue
		if ! have="$(installed_package_label "$pod" "$id")"; then
			echo "Unable to read the installed package $id" >&2
			exit 1
		fi
		have="$(tr -d '\n' <<<"$have")"
		if [ -n "$have" ] && [ "$have" != "$CC_LABEL" ]; then
			echo "${ORG} peer ${PEER_IDX} has ${CC_NAME} ${CC_VERSION} installed with the server name ${have}, not ${CC_LABEL}. A new k8s_fabric_chaincode_service_prefix takes effect at the chaincode's next version; keep the old one for this version." >&2
			exit 1
		fi
	done <<<"$1"
}

# CHECK_LABEL_ONLY=true: only run check_label, and install nothing. The
# chaincode role runs this on every peer before it installs on any, so a
# refused name stops the play before one peer gets the other package.
if [ "${CHECK_LABEL_ONLY:-}" == "true" ]; then
	# chaincodePackageID reads a failed query as "not installed", which
	# would pass this peer unchecked: query once here, and stop on failure.
	if ! pod_exec "$pod" peer lifecycle chaincode queryinstalled -O json >/dev/null; then
		echo "Unable to list the chaincodes ${ORG} peer ${PEER_IDX} has installed" >&2
		exit 1
	fi
	if ccid="$(chaincodePackageID "$pod" "$CC_NAME" "$CC_VERSION")"; then
		check_label "$ccid"
	fi
	exit 0
fi

# Installed, with its images: nothing to do. Installed without one (a build
# that failed, see check_image): install again below. A peer that has
# restarted since the failed build builds again; one that hasn't answers
# "already successfully installed", and the check after the install says
# what to do.
if ccid="$(chaincodePackageID "$pod" "$CC_NAME" "$CC_VERSION")"; then
	check_label "$ccid"
	if check_image "$ccid" quiet; then
		echo "$ccid"
		echo "${ORG} peer ${PEER_IDX} has already installed the chaincode" >&2
		exit 0
	fi
	echo "${ORG} peer ${PEER_IDX} has the chaincode but no image for it: installing again to build it" >&2
fi

CC_TYPE="external"
if [ "$CCAAS" == "True" ]; then
	CC_TYPE="ccaas"
	cat >/tmp/connection.json <<EOF
  {
    "address": "${CC_LABEL}-peer{{.index}}:80",
    "dial_timeout": "10s",
    "tls_required": false,
    "client_auth_required": false
  }
EOF
else
	cat >/tmp/connection.json <<EOF
  {
    "dial_timeout": "10s",
    "tls_required": false,
    "client_auth_required": false
  }
EOF
fi
mkdir -p /tmp/metadata
echo $CC_LABEL >/tmp/metadata/cc_label
GZIP=-n tar -zcf /tmp/code.tar.gz -C /tmp --mtime=$TIMESTAMP connection.json metadata

cat >/tmp/metadata.json <<EOF
  {
    "path": "main",
    "type": "${CC_TYPE}",
    "label": "${CC_NAME}-${CC_VERSION}"
  }
EOF

CC_SRC_DIR=/opt/gopath/src/github.com/hyperledger/fabric/examples/chaincode/go
CC_SRC_PATH="${CC_SRC_DIR}/${CC_NAME}-${CC_VERSION}.tar.gz"

if [ "$EXTERNALCC" != "True" ] && [ "$CCAAS" != "True" ]; then
	cp $CC_SRC_PATH /tmp/chaincode.tar.gz
else
	GZIP=-n tar -zcf /tmp/chaincode.tar.gz -C /tmp --mtime=$TIMESTAMP metadata.json code.tar.gz
fi

if ! pod_copy "$pod" /tmp/chaincode.tar.gz /tmp/chaincode.tar.gz; then
	echo "Unable to copy chaincode" >&2
	exit 1
fi

out_rc=0
out="$(pod_exec "$pod" peer lifecycle chaincode install /tmp/chaincode.tar.gz 2>&1)" || out_rc=$?
echo "$out" >&2
if [ "$out_rc" != 0 ]; then
	if [[ "$out" != *"already successfully installed"* ]]; then
		echo "Unable to install chaincode" >&2
		exit 1
	fi
fi

if ! ccid="$(chaincodePackageID "$pod" "$CC_NAME" "$CC_VERSION")"; then
	echo "Unable to find chaincode on peer" >&2
	exit 1
fi
echo "$ccid"
check_image "$ccid"

echo "${ORG} peer ${PEER_IDX} has installed the chaincode" >&2
