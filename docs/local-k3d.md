# A Fabric network on a local k3d cluster

`local/k3d` makes a Fabric network on a local Kubernetes cluster with the
roles that make our deployed networks, from the mars image, in the order
luthersystems/sandbox-infrastructure-template runs them
(`ansible/dlt-provision.yaml`). It needs Docker and
[k3d](https://k3d.io), and no AWS account.

```sh
local/k3d/k3d.sh up      # cluster, crypto material, then the network
local/k3d/k3d.sh check   # every peer on the channel, chaincode committed
local/k3d/k3d.sh down    # delete the cluster and the work directory
```

`up` takes about 5 minutes for the default network on a laptop: 3 Raft
orderers, one org with a CA and one peer, channel `luther`, and the
substrate chaincode as a service (CCaaS).

## Why

Before this, the only local network was fabric-network-builder's Docker
Compose network. It is not made by the mars roles, so a change to a role, a
chart or a Fabric script was first run on a test cluster in AWS. With k3d the
charts, the scripts and the chaincode lifecycle run on a real Kubernetes API
on a laptop or in CI, and a local network has the shape of a deployed one:
the same pods, Services, names and TLS. The `k3d-fabric` CI job runs `up`,
`check`, and `fabric` again (a second run must leave a running network
alone) on each PR.

k3d runs k3s, a small certified Kubernetes, in Docker containers. It was
picked over kind and minikube because a k3s node is one container that
starts in seconds and comes with a default storage class (local-path), and
because the cluster has its own Docker network: the mars container joins it,
so the roles reach the API server by name with no port mapping, as
`MARS_NETWORK` does for `mars_macos.sh`.

## How it differs from a deployed network

Each difference is a variable in `local/k3d/inventories/k3d`, not a change to
a role, so the roles run as they run on EKS:

| On EKS | On k3d | Where |
|---|---|---|
| EKS login, kubectl and helm installed on the bastion | `mars_local: true`; the image's kubectl and helm, `KUBECONFIG` from k3d | `group_vars/all/local.yaml` |
| Fabric scripts staged on the bastion | run from the roles (`k8s_fabric_scripts_dir`) | `local.yaml` |
| gp2 volumes that Terraform makes, bound by label | k3s's local-path class; `mars_local` drops the label selectors | `local.yaml` |
| Pods pinned to zones | one node; `mars_local` drops the zone nodeSelector | `local.yaml` |
| external-dns publishes `orderer0.<domain>` etc. in Route 53 | CoreDNS rewrites the names to the Services | `k8s_local_dns` role |
| Crypto material made by ui-core | `fabric-network-builder ansible-vars --generate-from env.yaml` | `k3d.sh crypto` |

The network's size, domain and versions are in
`inventories/k3d/group_vars/all/env.yaml`, in the keys ui-core writes for a
deployed network (`num_orgs`, `num_peers`, `num_orderers`,
`k8s_fabric_network_domain_root`, `k8s_fabric_version`, ...). The builder
reads the same file, so the crypto material matches the plays; `crypto` refuses
to run when the size or domain changed since the material was made (run
`down` first). A
network of 2 orgs with 2 peers each also passes `up` and `check`.

## A phylum

`k3d.sh phylum ZIP [VERSION]` installs a phylum and puts it in service with
`phylum.yaml`: the `shiroclient_cli` and `shiro_phylum_init` roles, as
`fabric_init.yaml` runs them on a deployed network. With no license
(`k3d_substrate_license`, the base64 license file, empty in
`local.yaml`), the shiroclient runs in substrate's demo mode, as the sandbox
compose network does without a license file: the network stops after 1,500
blocks or 7 days. The shiroclient chart has a `substrate.demoMode` value
(and `shiroclient_cli_demo_mode`) for this, off by default, so a deployed
network that lost its license fails instead of running in demo mode.

## Running your own playbook

`k3d.sh playbook FILE [FLAGS]` runs a playbook under `local/k3d` with the
same inventory, cluster and crypto material, for example a test of a role
change or an upgrade on the network that `up` made. FLAGS are mars's
`ansible-playbook` flags (`-v`, `--check`; `--tags` skips the untagged
kubectl setup the Fabric roles need, so it fails, as on a bastion); mars takes
no `-e`, so set variables in the playbook. Plays target
`tag_Component_bastion` (or `localhost`), as the deployed playbooks do.

By default the plays use this checkout's `ansible-roles` and
`ansible-plugins`, mounted over the image's, as `MARS_DEV=true` does. Set
`MARS_DEV_ROOT` to another checkout, or to an empty value to use the image's
own roles. `MARS_IMAGE` picks the image (default `luthersystems/mars:latest`).

`k3d.sh kubectl ...` runs kubectl against the cluster.

## From another repository

An app repository runs its own services on the network with
`K3D_PROJECT=<dir> k3d.sh ...`: `<dir>/inventories/k3d` is the inventory
(its `group_vars/all/env.yaml` sets the network, as here), and
`playbook F` runs `<dir>/F`. `fabric` and `phylum` still run this
directory's playbooks, mounted at `/mars-k3d`. The project gets this
inventory's `local.yaml` with the crypto material, in
`group_vars/all/generated/` (commit that directory with a README, as here);
its own `group_vars/all` files that sort after `generated` override it.

The image has a copy of this directory at `/opt/mars/local/k3d`, so a
repository takes the one of the mars release it pins:

```sh
docker run --rm --entrypoint tar luthersystems/mars:$V -C /opt/mars/local/k3d -c . | tar -x -C build/mars-k3d
```

A copy outside a mars checkout uses the image's roles. luthersystems/sandbox
(`make k3d-up`, `k3d.mk`) is the example: it adds its gateway and oracle
with the umbrella role.

## In a container

A cluster inside another container (a cloud dev box, some CI runners) may
need two more settings, which `K3D_NESTED=true` adds:

- `--kubelet-arg=fail-cgroupv1=false`: kubelet 1.35 refuses to start on a
  cgroup v1 host otherwise.
- `nested/restrict-oom-score-adj.toml`: where the container may not lower
  `oom_score_adj`, no pod starts (runc: `failed to update
  /proc/self/oom_score_adj: Permission denied`). The drop-in makes containerd
  clamp the value.

Behind an HTTPS proxy that re-signs traffic, set `K3D_CA_BUNDLE` to the
proxy's CA bundle so the node can pull images. `K3D_CREATE_ARGS` passes any
other `k3d cluster create` arguments.
