#!/usr/bin/env bash
#
# scripts/test-chaincode-env.sh
#
# Runs the task of the k8s_fabric_chaincode role that installs the external
# chaincode's Helm release and checks the environment it gives the chaincode.
#
# k8s_fabric_chaincode_gomemlimit sets the chaincode's soft memory limit
# (GOMEMLIMIT), which makes substrate's chaincode use a cheaper GC setting
# (luthersystems/substrate#1163). Unset, the role must pass no GOMEMLIMIT
# at all. An empty value still adds a key to the pod template, and Helm
# would then restart every running chaincode the next time the role runs,
# for a setting nobody asked for. Set, the value must reach the chaincode
# as it is.
#
# A fake kubernetes.core.helm saves the values it is given, so it needs
# ansible-core and no credentials or network. The play starts at the
# install task and runs only the role's prepare_chaincode_upgrade tasks,
# with the chaincode already committed, so no Fabric script runs.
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
# its arguments to $FAKE_SAVE_DIR/<name>.json. Ansible loads the module of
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
    module.exit_json(changed=False, resources=[])


if __name__ == "__main__":
    main()
PY
}
fake_module kubernetes/core helm
fake_module kubernetes/core k8s_info
fake_module ansible/posix synchronize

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
# arguments of each helm call in $TMP/helm and the output in $TMP/out.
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
    ansible-playbook -i "$TMP/inventory.ini" "$TMP/chaincode.yml" \
    --tags prepare_chaincode_upgrade \
    --start-at-task "External chaincode is installed" \
    "${args[@]}" >"$TMP/out" 2>&1 || rc=$?
  echo "$rc"
}

# env_of <release> <key>: the value of <key> in the env the release got,
# "<absent>" when it got none, or "<no release>".
env_of() {
  python3 - "$TMP/helm/$1.json" "$2" <<'PY'
import json
import sys

try:
    with open(sys.argv[1]) as f:
        params = json.load(f)
except FileNotFoundError:
    print("<no release>")
    sys.exit()
print(params["values"]["env"].get(sys.argv[2], "<absent>"))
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

REL0=substrate-2-300-0-peer0
REL1=substrate-2-300-0-peer1
BASE_KEYS="CHAINCODE_LOG_LEVEL CHAINCODE_NAME CHAINCODE_NO_ELPS_FILTER"

check "the play runs" 0 "$(run)"
check "a release for each peer" "2" "$(find "$TMP/helm" -name '*.json' | wc -l | tr -d ' ')"
check "unset: no GOMEMLIMIT key" "<absent>" "$(env_of "$REL0" GOMEMLIMIT)"
check "unset: the env keys are the role's own" "$BASE_KEYS" "$(env_keys "$REL0")"
check "unset: the chaincode name still reaches the chaincode" \
  com_luthersystems_chaincode_substrate01 "$(env_of "$REL0" CHAINCODE_NAME)"

check "the play runs with an empty limit" 0 "$(run k8s_fabric_chaincode_gomemlimit=)"
check "empty: no GOMEMLIMIT key" "<absent>" "$(env_of "$REL0" GOMEMLIMIT)"

check "the play runs with a limit" 0 "$(run k8s_fabric_chaincode_gomemlimit=1536MiB)"
check "set: peer0 gets GOMEMLIMIT" 1536MiB "$(env_of "$REL0" GOMEMLIMIT)"
check "set: peer1 gets GOMEMLIMIT" 1536MiB "$(env_of "$REL1" GOMEMLIMIT)"
check "set: only GOMEMLIMIT is added" "$BASE_KEYS GOMEMLIMIT" "$(env_keys "$REL0")"

check "the play runs with off" 0 "$(run k8s_fabric_chaincode_gomemlimit=off)"
check "off: passed as it is" off "$(env_of "$REL0" GOMEMLIMIT)"

if [ "$FAILS" -gt 0 ]; then
  echo "--- ansible output ---"
  cat "$TMP/out"
  echo "$FAILS check(s) failed"
  exit 1
fi
echo "all checks passed"
