#!/usr/bin/env bash
#
# scripts/test-chaincode-env.sh
#
# Runs the tasks of the k8s_fabric_chaincode role that check
# k8s_fabric_chaincode_gomemlimit and install the external chaincode's Helm
# release, and checks the environment the release gives the chaincode, the
# names of its releases (k8s_fabric_chaincode_service_prefix), and which
# servers of older versions the role removes.
#
# The setting is the chaincode's soft memory limit (GOMEMLIMIT), which makes
# substrate's chaincode use a cheaper GC setting
# (luthersystems/substrate#1163). Unset, the role must pass no GOMEMLIMIT at
# all: an empty value still adds a key to the pod template, and Helm would
# then restart every running chaincode the next time the role runs, for a
# setting nobody asked for. Set, the value must reach the chaincode as a
# string, or Helm writes a bare byte count as 1.610612736e+09. A value Go
# cannot parse must stop the play before helm runs, since the chaincode
# would not start with it.
#
# A fake kubernetes.core.helm saves the values it is given, so it needs
# ansible-core and no credentials or network. The play starts at the check
# and runs only the role's prepare_chaincode_upgrade tasks, with the
# chaincode already committed, so no Fabric script runs.
# CI: the fabric3-upgrade job of .github/workflows/mars-ci.yml.

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ROLES="$ROOT/ansible-roles"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

FAILS=0
check() { # check <name> <want> <got>
  if [ "$2" = "$3" ]; then printf 'ok   %s\n' "$1"; else
    printf 'FAIL %s (got "%s", want "%s")\n' "$1" "$3" "$2"
    FAILS=$((FAILS + 1))
  fi
}

# fake_module <collection path> <name>: a module that accepts any argument
# and changes nothing. Called with a name argument, as helm is, it writes
# its arguments to $FAKE_SAVE_DIR/<name>.json. It returns the resources in
# the JSON file $FAKE_RESOURCES when that is set (what k8s_info finds), and
# none otherwise. Ansible loads the module of
# each task in the play, also of the tasks it skips, so each module that the
# role or its dependencies name needs one.
fake_module() {
  mkdir -p "$TMP/collections/ansible_collections/$1/plugins/modules"
  cat >"$TMP/collections/ansible_collections/$1/plugins/modules/$2.py" <<'PY'
#!/usr/bin/python
import json
import os

from ansible.module_utils.basic import AnsibleModule, _load_params


def main():
    # Accept each argument the task passes, whatever it is.
    spec = {k: dict(type="raw") for k in _load_params()}
    module = AnsibleModule(argument_spec=spec, supports_check_mode=True)
    if "name" in module.params:
        path = os.path.join(os.environ["FAKE_SAVE_DIR"], module.params["name"] + ".json")
        with open(path, "w") as f:
            json.dump(module.params, f)
    resources = []
    if os.environ.get("FAKE_RESOURCES"):
        with open(os.environ["FAKE_RESOURCES"]) as f:
            resources = json.load(f)
    module.exit_json(changed=False, resources=resources)


if __name__ == "__main__":
    main()
PY
}
fake_module kubernetes/core helm
fake_module kubernetes/core k8s_info
fake_module ansible/posix synchronize

# A fake install-chaincode.sh for the runs that start before the install:
# it prints a package ID, as the real one does.
mkdir -p "$TMP/scripts"
printf '#!/bin/sh\necho "$3-$4:abc"\n' >"$TMP/scripts/install-chaincode.sh"
chmod +x "$TMP/scripts/install-chaincode.sh"

cat >"$TMP/inventory.ini" <<'INI'
[all]
localhost ansible_connection=local ansible_python_interpreter=auto_silent
INI

cat >"$TMP/chaincode.yml" <<'YML'
- hosts: all
  gather_facts: false
  vars:
    kubectl_env: {}
    kubectl_asset_root_path: /nonexistent
    k8s_fabric_scripts_dir: "{{ lookup('env', 'FAKE_SCRIPTS') }}"
    k8s_fabric_scripts_workdir: /tmp
    k8s_fabric_chaincode_ccaas: true
    k8s_fabric_chaincode_name: com_luthersystems_chaincode_substrate01
    k8s_fabric_chaincode_version: 2.300.0
    k8s_fabric_chaincode_orgs:
      - {name: org1, msp: Org1MSP, peers: 2}
    k8s_fabric_chaincode_azs: [us-west-2a, us-west-2b]
    k8s_fabric_chaincode_ccid_override: cc:abc
    # What the role's first tasks set, which the play skips.
    cc_dash_ver: 2-300-0
    committed: true
  roles:
    - k8s_fabric_chaincode
YML

# run <extra var>...: runs the play, prints its exit code, and leaves the
# arguments of each helm call in $TMP/helm and the output in $TMP/out. An
# extra var is key=value (a string) or JSON (to pass a number).
run() {
  local rc=0 args=() v
  for v in "$@"; do args+=(-e "$v"); done
  rm -rf "$TMP/helm"
  mkdir -p "$TMP/helm"
  # PYTHONDONTWRITEBYTECODE: Ansible imports the roles' filter plugins, and
  # without it Python leaves __pycache__ directories in the checkout.
  PYTHONDONTWRITEBYTECODE=1 \
    ANSIBLE_ROLES_PATH="$ROLES" \
    ANSIBLE_COLLECTIONS_PATH="$TMP/collections" \
    ANSIBLE_COLLECTIONS_SCAN_SYS_PATH=false \
    ANSIBLE_NOCOLOR=1 \
    ANSIBLE_LOCALHOST_WARNING=false \
    FAKE_SAVE_DIR="$TMP/helm" \
    FAKE_SCRIPTS="$TMP/scripts" \
    ansible-playbook -i "$TMP/inventory.ini" "$TMP/chaincode.yml" \
    --tags "${RUN_TAGS:-prepare_chaincode_upgrade}" \
    --start-at-task "${RUN_START:-Chaincode GOMEMLIMIT is valid}" \
    "${args[@]}" >"$TMP/out" 2>&1 || rc=$?
  echo "$rc"
}

# env_of <release> <key>: the value of <key> in the env the release got, as
# JSON, so a string shows its quotes and a number shows none; "<absent>"
# when it got no such key, or "<no release>".
env_of() {
  python3 - "$TMP/helm/$1.json" "$2" <<'PY'
import json
import sys

try:
    with open(sys.argv[1]) as f:
        env = json.load(f)["values"]["env"]
except FileNotFoundError:
    print("<no release>")
    sys.exit()
print(json.dumps(env[sys.argv[2]]) if sys.argv[2] in env else "<absent>")
PY
}

# env_keys <release>: the env keys the release got, sorted, on one line.
env_keys() {
  python3 - "$TMP/helm/$1.json" <<'PY'
import json
import sys

with open(sys.argv[1]) as f:
    print(" ".join(sorted(json.load(f)["values"]["env"])))
PY
}

# releases: how many helm calls the play made.
releases() { find "$TMP/helm" -name '*.json' | wc -l | tr -d ' '; }

has() { grep -q -- "$1" "$TMP/out" && echo yes || echo no; }

REL0=substrate-2-300-0-peer0
REL1=substrate-2-300-0-peer1
BASE_KEYS="CHAINCODE_LOG_LEVEL CHAINCODE_NAME CHAINCODE_NO_ELPS_FILTER"

check "the play runs" 0 "$(run)"
check "a release for each peer" 2 "$(releases)"
check "unset: no GOMEMLIMIT key" "<absent>" "$(env_of "$REL0" GOMEMLIMIT)"
check "unset: the env keys are the role's own" "$BASE_KEYS" "$(env_keys "$REL0")"
check "unset: the chaincode name still reaches the chaincode" \
  '"com_luthersystems_chaincode_substrate01"' "$(env_of "$REL0" CHAINCODE_NAME)"

check "the play runs with an empty limit" 0 "$(run k8s_fabric_chaincode_gomemlimit=)"
check "empty: no GOMEMLIMIT key" "<absent>" "$(env_of "$REL0" GOMEMLIMIT)"

check "the play runs with a limit" 0 "$(run k8s_fabric_chaincode_gomemlimit=1536MiB)"
check "set: peer0 gets GOMEMLIMIT" '"1536MiB"' "$(env_of "$REL0" GOMEMLIMIT)"
check "set: peer1 gets GOMEMLIMIT" '"1536MiB"' "$(env_of "$REL1" GOMEMLIMIT)"
check "set: only GOMEMLIMIT is added" "$BASE_KEYS GOMEMLIMIT" "$(env_keys "$REL0")"

check "the play runs with off" 0 "$(run k8s_fabric_chaincode_gomemlimit=off)"
check "off: passed as it is" '"off"' "$(env_of "$REL0" GOMEMLIMIT)"

# A number, as YAML reads an unquoted byte count in group_vars.
check "the play runs with a number" 0 "$(run '{"k8s_fabric_chaincode_gomemlimit": 1610612736}')"
check "number: passed as a string" '"1610612736"' "$(env_of "$REL0" GOMEMLIMIT)"

# Values Go refuses, and 0, which Go takes but which likely means no limit:
# each stops the play at the check, before helm runs. Each goes in as JSON,
# so it reaches the role as it is; key=value would drop the spaces.
for bad in '"1536Mi"' '"1.5GiB"' '"1536mib"' '"Off"' '"0"' '"0MiB"' '"-1"' \
  '"1536MiB "' '"1536MiB\n"' 0 false; do
  check "refused: $bad" 2 "$(run "{\"k8s_fabric_chaincode_gomemlimit\": $bad}")"
  check "refused: $bad says what to set" yes "$(has 'Set a byte count above zero')"
  check "refused: $bad before helm" 0 "$(releases)"
done

# The servers' names. Two chaincodes at one version in one org must get a
# release each (k8s_fabric_chaincode_service_prefix says why), and the
# default must keep the names a running network already has.
check "the play runs with a prefix" 0 "$(run k8s_fabric_chaincode_service_prefix=substrate-orders)"
check "prefix: peer0's release is named by it" yes \
  "$([ -f "$TMP/helm/substrate-orders-2-300-0-peer0.json" ] && echo yes || echo no)"
check "prefix: no release under the default name" "<no release>" "$(env_of "$REL0" GOMEMLIMIT)"
check "prefix: the Service is named as the release" '"substrate-orders-2-300-0-peer1"' "$(
  python3 -c 'import json,sys; print(json.dumps(json.load(open(sys.argv[1]))["values"]["service"]["name"]))' \
    "$TMP/helm/substrate-orders-2-300-0-peer1.json"
)"

# The prefix is checked before anything is installed: a package dials the
# Service named by it, and a peer keeps a package it has at a version.
check "the play runs from the prefix check" 0 \
  "$(RUN_START="Chaincode service prefix is valid" run k8s_fabric_chaincode_service_prefix=substrate-orders)"
check "prefix check: then installs and releases" yes \
  "$([ -f "$TMP/helm/substrate-orders-2-300-0-peer1.json" ] && echo yes || echo no)"
long="substrate-$(printf 'x%.0s' $(seq 30))" # its release name, ...-2-300-0-peer1: 54 characters
for bad in Substrate substrate_orders 1substrate substrate- "$long"; do
  check "prefix refused: $bad" 2 "$(RUN_START="Chaincode service prefix is valid" run "k8s_fabric_chaincode_service_prefix=$bad")"
  check "prefix refused: $bad says why" yes "$(has 'must be lowercase')"
  check "prefix refused: $bad before helm" 0 "$(releases)"
done
check "a 53-character release name is taken" 0 \
  "$(RUN_START="Chaincode service prefix is valid" run "k8s_fabric_chaincode_service_prefix=${long%x}")"

# Removing the servers of older versions. k8s_info finds every chaincode
# Service not at this version, in every namespace; the role must remove
# only this chaincode's: those named <prefix>-<their version>-peer<N>.
svc() { # svc <name> <version>: a Service as k8s_info returns it
  printf '{"metadata": {"name": "%s", "namespace": "fabric-org1", "labels": {"app.kubernetes.io/instance": "%s", "app.kubernetes.io/version": "%s"}}}' "$1" "$1" "$2"
}
printf '[%s, %s, %s, %s]\n' \
  "$(svc substrate-2-299-0-peer0 2.299.0)" \
  "$(svc substrate-orders-2-299-0-peer0 2.299.0)" \
  "$(svc substrate-invoices-v2-299-0-peer0 v2.299.0)" \
  "$(svc substrate-orders-other-peer0 2.299.0)" >"$TMP/services.json"
removed() { find "$TMP/helm" -name '*.json' -exec basename {} .json \; | sort | tr '\n' ' ' | sed 's/ $//'; }
export FAKE_RESOURCES="$TMP/services.json"
check "the removal runs" 0 "$(RUN_TAGS=all RUN_START="Look up unused chaincodes" run)"
check "default prefix: removes only its own old server" "substrate-2-299-0-peer0" "$(removed)"
check "the removal runs with a prefix" 0 \
  "$(RUN_TAGS=all RUN_START="Look up unused chaincodes" run k8s_fabric_chaincode_service_prefix=substrate-orders)"
check "prefix: removes only that chaincode's old server" "substrate-orders-2-299-0-peer0" "$(removed)"
check "the removal runs with a v version" 0 \
  "$(RUN_TAGS=all RUN_START="Look up unused chaincodes" run k8s_fabric_chaincode_service_prefix=substrate-invoices)"
check "prefix: a v version is matched as the role names it" "substrate-invoices-v2-299-0-peer0" "$(removed)"
printf '[%s, {"metadata": {"name": "substrate-x-peer0", "namespace": "fabric-org1", "labels": {"app.kubernetes.io/instance": "substrate-x-peer0"}}}]\n' \
  "$(svc substrate-2-299-0-peer0 2.299.0)" >"$TMP/services.json"
check "a Service with no version label does not stop the removal" 0 \
  "$(RUN_TAGS=all RUN_START="Look up unused chaincodes" run)"
check "no version label: left alone" "substrate-2-299-0-peer0" "$(removed)"
check "the removal runs with in-peer chaincode" 0 \
  "$(RUN_TAGS=all RUN_START="Look up unused chaincodes" run '{"k8s_fabric_chaincode_ccaas": false}')"
check "in-peer: removes nothing" "" "$(removed)"

# Two chaincodes left on one prefix: each Service records its chaincode in
# the fabric/chaincode annotation, and the role must neither take over nor
# remove another chaincode's server. A Service from before the annotation
# is taken as this chaincode's, so existing networks still upgrade.
owned() { # owned <name> <version> <chaincode>: svc with the annotation
  printf '{"metadata": {"name": "%s", "namespace": "fabric-org1", "annotations": {"fabric/chaincode": "%s"}, "labels": {"app.kubernetes.io/instance": "%s", "app.kubernetes.io/version": "%s"}}}' "$1" "$3" "$1" "$2"
}
OWN=com_luthersystems_chaincode_substrate01
printf '[%s]\n' "$(owned substrate-2-300-0-peer0 2.300.0 com_other)" >"$TMP/services.json"
check "another chaincode's server at this version stops the run" 2 \
  "$(RUN_START="Look up this version's chaincode servers" run)"
check "another chaincode's server: says which chaincode" yes "$(has 'is the server of chaincode com_other')"
check "another chaincode's server: before helm" 0 "$(releases)"
check "another chaincode's server: a prefix of its own runs" 0 \
  "$(RUN_START="Look up this version's chaincode servers" run k8s_fabric_chaincode_service_prefix=substrate-orders)"
printf '[%s, %s]\n' "$(owned substrate-2-300-0-peer0 2.300.0 "$OWN")" \
  "$(svc substrate-2-300-0-peer1 2.300.0)" >"$TMP/services.json"
check "its own and unrecorded servers: the run goes on" 0 \
  "$(RUN_START="Look up this version's chaincode servers" run)"
check "its own and unrecorded servers: releases each peer" 2 "$(releases)"
check "the release records the chaincode" "\"$OWN\"" "$(
  python3 -c 'import json,sys; print(json.dumps(json.load(open(sys.argv[1]))["values"]["chaincodeName"]))' \
    "$TMP/helm/$REL0.json"
)"
printf '[%s, %s, %s]\n' "$(owned substrate-2-299-0-peer0 2.299.0 com_other)" \
  "$(owned substrate-2-299-0-peer1 2.299.0 "$OWN")" \
  "$(svc substrate-2-298-0-peer0 2.298.0)" >"$TMP/services.json"
check "the removal runs with recorded chaincodes" 0 \
  "$(RUN_TAGS=all RUN_START="Look up unused chaincodes" run)"
check "recorded: removes its own and unrecorded, not another's" \
  "substrate-2-298-0-peer0 substrate-2-299-0-peer1" "$(removed)"
unset FAKE_RESOURCES

if [ "$FAILS" -gt 0 ]; then
  echo "--- ansible output ---"
  cat "$TMP/out"
  echo "$FAILS check(s) failed"
  exit 1
fi
echo "all checks passed"
