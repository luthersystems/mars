# A Fabric network on a local k3d cluster

`local/k3d` deploys a Fabric network on a local Kubernetes cluster with the
roles and Helm charts that deploy our networks on EKS, so a role, chart or
Fabric script can be run and debugged on a laptop before it reaches a
cluster. luthersystems/fabric-network-builder makes the cluster and runs
these plays:

```sh
# in a fabric-network-builder checkout
make k3d-up                            # with the mars image's roles and plays
MARS_DEV_ROOT=~/src/mars make k3d-up   # with this checkout's
make k3d-check
make k3d-down
```

That repository's `k3d/README.md` covers the cluster, the crypto material,
the commands and running in a container.

## Why the plays live here

mars is the source of truth for how a network is deployed. The plays here
call only the roles a deployed network runs (`k8s_fabric_orderer`,
`k8s_fabric_ca`, `k8s_fabric_peer`, `k8s_fabric_cli`, `k8s_fabric_channel`,
`k8s_fabric_chaincode`, `shiroclient_cli`, `shiro_phylum_init`), in the order
and with the arguments luthersystems/sandbox-infrastructure-template passes
them (`ansible/dlt-provision.yaml`). Keeping them next to the roles means a
mars release carries roles and plays that match, and the image ships both
(`/opt/mars/local/k3d`).

- `fabric.yaml`: CoreDNS names, orderers, each org's CA, peers and CLIs, the
  channel, and the substrate chaincode as a service (CCaaS).
- `phylum.yaml`: a phylum installed and put in service.
- `monitoring.yaml`: Prometheus from the `prometheus` role, and Grafana 12
  (the upstream chart) with the dashboards in `grafana-dashboards/`.
- `local.yaml`: every difference from EKS, as values. No role branches on
  k3d; the roles' existing `mars_local` switch covers what is not a value.

| On EKS | On k3d | Value |
|---|---|---|
| EKS login, kubectl and helm installed on the bastion | the image's kubectl and helm, `KUBECONFIG` from k3d | `mars_local: true` |
| Fabric scripts staged on the bastion | run from the roles | `k8s_fabric_scripts_dir` |
| gp2 volumes that Terraform makes, bound by label | k3s's local-path class, no label selectors | `k8s_fabric_*_storage_class`, `mars_local` |
| Pods pinned to zones | one node, no zone nodeSelector | `k8s_fabric_network_azs`, `mars_local` |
| external-dns publishes `orderer0.<domain>` etc. | `k8s_coredns_config` rewrites the names to the Services, keeps k3s's node hosts file, and rolls CoreDNS so the orderers that start next can resolve them | `k8s_coredns_config_host_rewrites`, `k8s_coredns_config_node_hosts`, `k8s_coredns_config_restart` |
| A substrate license | substrate's demo mode | `k3d_substrate_license: ""` |

k3s writes its own CoreDNS Corefile back when the server starts, which would
drop the rewrites after a `k3d cluster stop` and `start` or a Docker restart.
fabric-network-builder's `k3d.sh cluster` writes
`/var/lib/rancher/k3s/server/manifests/coredns.yaml.skip` on the server node,
which tells k3s to leave CoreDNS alone, so the Corefile this role wrote stays.

The network's size, domain and versions come from the inventory
fabric-network-builder runs the plays with (its
`k3d/inventories/k3d/group_vars/all/env.yaml`, or an app repository's), in the
keys ui-core writes for a deployed network.

## Monitoring

`monitoring.yaml` runs the `prometheus` role a deployed cluster runs, with
`k8s_prometheus_remote_write: false`: no Amazon Managed Prometheus
workspace, so Grafana queries this Prometheus directly. The peer, orderer,
CA, chaincode, shiroclient and oracle Services carry `prometheus.io/scrape`,
so the chart's own jobs scrape them, as on EKS, with cAdvisor for each pod's
CPU and memory. `k8s_prometheus_extra_values` sets a 7-day retention on a
small volume.

Grafana stands in for Amazon Managed Grafana, which mars has no role for. It
is Grafana 12 or later because gcx, Grafana's CLI for agents, needs it. Its
default data source is Prometheus, which is what the dashboards query, and
they load from `grafana-dashboards/` (`/opt/grafana-dashboards` in the image,
or the checkout with `MARS_DEV_ROOT`), so a dashboard change can be checked
locally before it ships.

`chaincode.json` is the dashboard for the chaincode itself: the time and
calls of each phylum route, endorsement time, peers that fall behind, and
CPU and memory by component. The route timer has one name in substrate 2.162
and another in current releases, and the dashboard reads both, so it can stay
open through a substrate upgrade. When peers run the chaincode in their own
Docker, only pushprox can carry that timer to Prometheus: set
`k8s_prometheus_pushproxy: true`.

## Demo mode

With no license, `phylum.yaml` runs the shiroclient in substrate's demo mode,
as the sandbox compose network does without a license file: the network
stops after 1,500 blocks or 7 days. The shiroclient chart has a
`substrate.demoMode` value (and `shiroclient_cli_demo_mode`) for this, off by
default, so a deployed network that lost its license fails instead of running
in demo mode.

## CI

The `k3d-fabric` job checks out fabric-network-builder at `FNB_REF` and runs
its `k3d/k3d.sh` with `MARS_DEV_ROOT` set to this checkout, so each PR runs
its roles and plays on a k3d cluster: `up`, `check`, then `fabric` again (a
second run must leave a running network alone).
