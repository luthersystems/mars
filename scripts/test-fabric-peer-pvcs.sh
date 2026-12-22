#!/usr/bin/env bash
#
# scripts/test-fabric-peer-pvcs.sh
#
# Runs the volume claim tasks of k8s_fabric_peer and checks which claims they
# make, and in which storage class. ansible-core 2.19 and later fail a task
# whose `when` ends in a string, and the Docker storage claim's condition did,
# so v0.153.0 to v0.155.0 could not deploy a peer that runs its chaincode in
# Docker. The local k3d network runs chaincode as a service, which skips that
# condition, so nothing in CI saw it.
#
# The tasks come from the role itself, and a stub k8s_pvc role records each
# claim, so it needs ansible-core and no cluster. PYTHON names a Python with
# PyYAML, which Ansible's own has.
# CI: the fabric3-upgrade job of .github/workflows/mars-ci.yml.

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

mkdir -p "$TMP/roles/k8s_pvc/tasks" "$TMP/roles/k8s_pvc/defaults"
echo 'k8s_pvc_storage_class: "gp2-encrypted"' >"$TMP/roles/k8s_pvc/defaults/main.yml"
cat >"$TMP/roles/k8s_pvc/tasks/main.yml" <<'YML'
- name: Record the claim
  ansible.builtin.lineinfile:
    path: "{{ claims_file }}"
    line: "{{ k8s_pvc_name }} {{ k8s_pvc_storage_class }}"
    create: true
    mode: "0600"
YML

# Every task that includes k8s_pvc, as the role has it.
"${PYTHON:-python3}" - "$ROOT/ansible-roles/k8s_fabric_peer/tasks/inner.yml" >"$TMP/pvcs.yml" <<'PY'
import sys

import yaml

tasks = yaml.safe_load(open(sys.argv[1]))
tasks = [t for t in tasks if t.get("include_role", {}).get("name") == "k8s_pvc"]
assert len(tasks) >= 4, "expected the storage, archive and Docker storage claims"
print(yaml.safe_dump(tasks, sort_keys=False))
PY

cat >"$TMP/play.yml" <<YML
- hosts: localhost
  connection: local
  gather_facts: false
  vars_files: ["$ROOT/ansible-roles/k8s_fabric_peer/defaults/main.yml"]
  tasks:
    - include_tasks: pvcs.yml
      vars: {item: 0}
YML

FAILS=0
# check NAME WANT [ANSIBLE_ARG...]: WANT is "<claim> <class>;..." in order.
check() {
  local name="$1" want="$2" got
  shift 2
  rm -f "$TMP/claims"
  if ! ANSIBLE_ROLES_PATH="$TMP/roles" ansible-playbook -i localhost, "$TMP/play.yml" \
    -e "claims_file=$TMP/claims" \
    -e '{"k8s_fabric_peer_org": "org1", "k8s_fabric_peer_namespace": "fabric-org1", "k8s_fabric_peer_separate_pvc": true, "k8s_fabric_peer_storage_class": "gp3"}' \
    "$@" >"$TMP/log" 2>&1; then
    tail -20 "$TMP/log"
    got="the play failed"
  else
    got="$(paste -sd ';' "$TMP/claims")"
  fi
  if [ "$got" = "$want" ]; then printf 'ok   %s\n' "$name"; else
    printf 'FAIL %s (got "%s", want "%s")\n' "$name" "$got" "$want"
    FAILS=$((FAILS + 1))
  fi
}

data="storage-fabric-peer0-org1 gp3"
docker="dockerstorage-fabric-peer0-org1"
check "chaincode as a service: no Docker storage" "$data" \
  -e '{"k8s_fabric_peer_chaincode_docker": false}'
check "chaincode in Docker, no class set: the k8s_pvc default" "$data;$docker gp2-encrypted" \
  -e '{"k8s_fabric_peer_chaincode_docker": true}'
check "chaincode in Docker, a blank class: the k8s_pvc default" "$data;$docker gp2-encrypted" \
  -e '{"k8s_fabric_peer_chaincode_docker": true, "k8s_fabric_peer_dockerstorage_class": null}'
check "chaincode in Docker, its own class" "$data;$docker local-path" \
  -e '{"k8s_fabric_peer_chaincode_docker": true, "k8s_fabric_peer_dockerstorage_class": "local-path"}'

[ "$FAILS" -eq 0 ] || { echo "$FAILS failed"; exit 1; }
