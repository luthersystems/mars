#!/usr/bin/env bash
#
# scripts/test-coredns-config.sh
#
# Runs the k8s_coredns_config role and checks when it rolls CoreDNS
# (k8s_coredns_config_restart). A local network starts its orderers right
# after the Corefile changes, and they dial the rewritten names, so the role
# must roll CoreDNS and wait for it there; a deployed network's CoreDNS picks
# the change up by itself, and the role must not restart its DNS. The roll is
# keyed on the Corefile's hash, so a changed rewrite rolls the pods and an
# unchanged one keeps the same template.
#
# A fake kubernetes.core.k8s saves the definitions it is given and a fake
# kubectl logs its arguments, so it needs ansible-core and no cluster.
# CI: the fabric3-upgrade job of .github/workflows/mars-ci.yml.

set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

FAILS=0
check() { # check <name> <want> <got>
  if [ "$2" = "$3" ]; then
    echo "ok   $1"
  else
    echo "FAIL $1: want [$2], got [$3]"
    FAILS=$((FAILS + 1))
  fi
}

# The k8s module: saves each definition it is given, by the kind it names,
# to $FAKE_SAVE_DIR/<kind>.json.
mkdir -p "$TMP/collections/ansible_collections/kubernetes/core/plugins/modules"
cat >"$TMP/collections/ansible_collections/kubernetes/core/plugins/modules/k8s.py" <<'PY'
#!/usr/bin/python
import json
import os

from ansible.module_utils.basic import AnsibleModule, _load_params


def main():
    spec = {k: dict(type="raw") for k in _load_params()}
    module = AnsibleModule(argument_spec=spec, supports_check_mode=True)
    p = module.params
    kind = p.get("kind") or (p.get("definition") or {}).get("kind")
    with open(os.path.join(os.environ["FAKE_SAVE_DIR"], kind + ".json"), "w") as f:
        json.dump(p, f)
    module.exit_json(changed=True)


if __name__ == "__main__":
    main()
PY

mkdir -p "$TMP/bin"
cat >"$TMP/bin/kubectl" <<'SH'
#!/bin/sh
echo "$*" >>"$FAKE_SAVE_DIR/kubectl.log"
SH
chmod +x "$TMP/bin/kubectl"

cat >"$TMP/inventory.ini" <<'INI'
[all]
localhost ansible_connection=local ansible_python_interpreter=auto_silent
INI

cat >"$TMP/play.yml" <<'YML'
- hosts: all
  gather_facts: false
  vars:
    kubectl_env: {}
  roles:
    - k8s_coredns_config
YML

# run <extra var>...: runs the play from the role's first task (skipping the
# kubectl dependency, which needs a cluster) and prints its exit code. The
# role's calls land in $TMP/save, the output in $TMP/out.
run() {
  local rc=0 args=() v
  for v in "$@"; do args+=(-e "$v"); done
  rm -rf "$TMP/save"
  mkdir -p "$TMP/save"
  PYTHONDONTWRITEBYTECODE=1 \
    PATH="$TMP/bin:$PATH" \
    ANSIBLE_ROLES_PATH="$ROOT/ansible-roles" \
    ANSIBLE_COLLECTIONS_PATH="$TMP/collections" \
    ANSIBLE_COLLECTIONS_SCAN_SYS_PATH=false \
    ANSIBLE_NOCOLOR=1 \
    ANSIBLE_LOCALHOST_WARNING=false \
    FAKE_SAVE_DIR="$TMP/save" \
    ansible-playbook -i "$TMP/inventory.ini" "$TMP/play.yml" \
    --start-at-task "Install discovery configs" \
    "${args[@]}" >"$TMP/out" 2>&1 || rc=$?
  echo "$rc"
}

# hash: the Corefile hash the role put on CoreDNS's pod template, or
# "<none>" when it did not patch the Deployment.
hash() {
  python3 - "$TMP/save/Deployment.json" <<'PY'
import json
import sys

try:
    with open(sys.argv[1]) as f:
        d = json.load(f)
except FileNotFoundError:
    print("<none>")
    sys.exit()
print(d["definition"]["spec"]["template"]["metadata"]["annotations"]["luthersystems.com/corefile-hash"])
PY
}
waited() { grep -q 'rollout status deployment/coredns' "$TMP/save/kubectl.log" 2>/dev/null && echo yes || echo no; }

check "the role runs" 0 "$(run)"
check "default: the Corefile is written" yes "$([ -f "$TMP/save/ConfigMap.json" ] && echo yes || echo no)"
check "default: CoreDNS is not restarted" "<none>" "$(hash)"
check "default: no wait" no "$(waited)"

R1='{"k8s_coredns_config_restart": true, "k8s_coredns_config_host_rewrites": [{"query": "orderer0.example.com", "target": "fabric-orderer0.fabric-orderer.svc.cluster.local"}]}'
R2='{"k8s_coredns_config_restart": true, "k8s_coredns_config_host_rewrites": [{"query": "orderer1.example.com", "target": "fabric-orderer1.fabric-orderer.svc.cluster.local"}]}'
check "the role runs with restart" 0 "$(run "$R1")"
h1="$(hash)"
check "restart: the pod template gets a hash" yes "$([ ${#h1} -eq 64 ] && echo yes || echo no)"
check "restart: the role waits for the rollout" yes "$(waited)"
check "the role runs again unchanged" 0 "$(run "$R1")"
check "unchanged: the same hash, so no new rollout" "$h1" "$(hash)"
check "the role runs with another rewrite" 0 "$(run "$R2")"
check "changed: a new hash rolls CoreDNS" yes "$([ "$(hash)" != "$h1" ] && echo yes || echo no)"

if [ "$FAILS" -gt 0 ]; then
  echo "--- ansible output ---"
  cat "$TMP/out"
  echo "$FAILS check(s) failed"
  exit 1
fi
echo "all checks passed"
