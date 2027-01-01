# Mars

Luther Systems infrastructure management tool.

# Installation

```
brew install luthersystems/repo/mars
```

## Additional requirements for ansible

If running ansible locally, you will also need ssh agent access through mars.
This is currently accomplished using the `pinata-ssh-forward` tool from
[uber-common/docker-ssh-forward](https://github.com/uber-common/docker-ssh-agent-forward).
Follow the installation instructions there to install the tool and make sure
`pinata-ssh-forward` is in your path.

In addition, make sure ssh-agent has your ssh key loaded:

```
ssh-add -l
```

If ssh-add doesn't print anything, it doesn't have you key.  Run `ssh-add`
without arguments or point it to the appropriate key file in special cases.

## A local Fabric network on k3d

A Fabric network runs on a local k3d (k3s in Docker) cluster with the same
roles and Helm charts that deploy our networks, so a role or chart can be
debugged on a laptop. The plays and their local settings are in `local/k3d`;
fabric-network-builder's `make k3d-up` makes the cluster and runs them. See
[docs/local-k3d.md](docs/local-k3d.md).

## Voting on the phylum version

The phylum roles also serve a network where the organizations vote on the
version. See [docs/voting.md](docs/voting.md).

## Terraform

`plan`, `apply` and `destroy` accept repeated `--target` flags to target multiple resources:

```bash
mars dev plan --target module.a --target module.b
mars dev apply --target module.a --target module.b --approve
mars dev destroy --target module.a --target module.b
```

If you need to run a raw terraform command using the `terraform` binary
installed in the container you may run `mars terraform`. Use the special
argument `--` before raw Terraform flags so Mars passes them through instead of
parsing them as Mars flags.

```
mars dev terraform -- providers --help
```

### Plan reports: drift-check and plan-summary

Both read a saved plan file (through `terraform show -json`) or a plan
already rendered as JSON, and print a JSON report on stdout, or write it to
`--out <file>` (its directory is made if missing). They need no workspace;
for a saved plan they first install the project's `.terraform-version`.

`mars <env> drift-check <planfile>` reports resource drift: the plan's
`resource_drift` entries whose before and after still differ once null, `[]`,
`{}`, `""`, `0` and `false` are treated as the same (provider API noise).
A drifted resource is actionable when the plan also changes the same object
(same address, not a deposed object) with an action other than no-op or read; drift in computed attributes only is reported
but not actionable. The report has `drift_detected`, `drift_count`,
`actionable`, `actionable_count`, `apply_skipped` (actionable drift and no
`--ignore-drift`) and `resources` (the drift entries, each with `action`,
its change's actions or null). A human summary goes to stderr.

| Exit | Meaning |
|---|---|
| 0 | no drift, drift that is not actionable, or any drift with `--ignore-drift` |
| 2 | actionable drift; with `--strict`, any drift |
| 1 | error: no plan file, `terraform show` failed, or not a terraform plan |

`mars <env> plan-summary <planfile>` counts the plan's changes as
terraform's "Plan:" line does (`add`, `change`, `destroy`; a replacement
counts in add and destroy), plus `replace`, `import` (`change.importing`, or
an `import` action), `forget` (a `removed` block with `destroy = false`) and
`has_changes`, and lists the addresses under `addresses.create`, `.update`,
`.delete`, `.replace`, `.import` and `.forget`. It exits
0, or 1 on an error.

```
mars dev plan --out plan.tfplan
mars dev drift-check plan.tfplan --out drift.json; rc=$?
mars dev plan-summary plan.tfplan
```

### Multi-stage plan and apply: plan-all, plan-stage, apply-stage

A project with several Terraform stages (root modules run in order) lists
them in `mars-stages.yaml` at its root; [docs/stages.md](docs/stages.md)
has the format. The commands run in the project root (`--config <file>`
names another config).

They are opt-in: nothing changes unless you call `plan-all`, `plan-stage`
or `apply-stage` with a `mars-stages.yaml`. No other command reads the file
(`drift-check` and `plan-summary` read no config either), and `init`,
`plan`, `apply`, `destroy`, `terraform` and the rest behave as before
whether or not it exists. Without a config the three stage commands fail
(exit 1) and name the file.

- `mars <env> plan-all [--stages a,b] [--continue] [--check-drift]
  [--plan-file f]` plans each stage to a saved plan (`--plan-file` names it,
  for a later `apply-stage --plan f`), writes its `terraform show -json` with the
  credentials redacted (docs/stages.md), counts its
  changes, applies a stage marked `apply_if_no_state` when its state is
  empty, and writes the summary (`plan-summary.json`) and plan alias
  (`tfplan.json`). Exit 0 when every stage planned, 1 otherwise.
- `mars <env> plan-stage <stage> [--refresh-only] [--check-drift]
  [--strict] [--ignore-drift] [--plan-file f]` plans one stage. With
  `--check-drift` it writes the drift report and exits as `drift-check`.
- `mars <env> apply-stage <stage> [--plan f] [--check-drift]
  [--ignore-drift] [--outputs] [--clean-providers]` applies a saved plan (or
  plans first), skips the apply (exit 0, `apply_skipped: true`) on
  actionable drift, and with `--outputs` writes `terraform output -json`.
  Exit 0 or 1.

### The per-project -infra repo: infra-* commands

`mars <env> infra-merge`, `infra-pull`, `infra-commit`, `infra-snapshot`,
`infra-push`, `infra-clone` and `infra-persist` keep a
sandbox-infrastructure-template project's `-infra` git repo in step with
what was deployed: the git logic the template's `shell_utils.sh` used to
hold. They are opt-in and read no mars config; see
[docs/infra-repo.md](docs/infra-repo.md) for the rules and exit codes.

### Pre-warmed provider plugin cache

The image ships pre-warmed binaries for the providers pinned by
`insideout-terraform-presets` / `sandbox-infrastructure-template` at
`/opt/tf-plugin-cache`:

- `hashicorp/aws`
- `hashicorp/google`
- `hashicorp/google-beta`

The image's `/etc/terraformrc` (selected via `TF_CLI_CONFIG_FILE`) configures a
`filesystem_mirror` for those three providers. `terraform init` **symlinks**
the per-arch provider binary out of `/opt/tf-plugin-cache` into
`<workdir>/.terraform/providers/...` rather than copying it. That keeps the
per-arch provider binaries (~200 MB) out of Argo workflow artifact tarballs of
`/marsproject` — the receiving pod runs the same mars image and resolves the
symlink against its own `/opt/tf-plugin-cache`.

**Version drift falls back to download.** If a consumer's `.terraform.lock.hcl`
pins a version of one of these providers that isn't in `/opt/tf-plugin-cache`,
terraform falls through to the `direct` installation method and downloads from
the registry — same behavior as before this image's cache existed (just
slower than the mirror path). For maximum cache hits, bump
`AWS_PROVIDER_VERSION` / `GOOGLE_PROVIDER_VERSION` in the Dockerfile in
lockstep with consumer lockfile pins, then cut a new mars tag. All other
hashicorp providers (`random`, `null`, `time`, `tls`, ...) always resolve via
direct registry download as before.

**Lockfile platform coverage.** A lockfile generated on macOS only carries
`darwin_*` h1 hashes by default and will fail to validate the Linux cache hit.
Regenerate consumer lockfiles with both Linux platforms so amd64 and arm64
mars images can use the mirror:

```
mars <env> terraform -- providers lock \
  -platform=linux_amd64 -platform=linux_arm64
```

# Setting up managed repositories

Place a .mars-version file at the root of the mars managed infrastructure
repository to pin the version of mars for the repository. For example, to set
the mars version to v0.81.1, run the following from the target repo.

```
echo v0.82.1 > $(git rev-parse --show-toplevel)/.mars-version
```

Ensure all terraform projects have a `.terraform-version` file specifying which
terraform version to use.  See [tfenv](https://github.com/kamatama41/tfenv) for
more details.

```
echo 1.7.3 > .terraform-version
```

# Building

To build the container, run:

```
make
```

Architecture-specific builds are available with:

```
make build-amd64
make build-arm64
```

Tagged releases build and push both architectures, then publish Docker
manifests with `make push-manifests`.

The Mars command dispatcher, container entrypoint, and Ansible vault-id helpers
are built from Go during the Docker build and copied into `/opt/mars/`. The
container still includes Python because Ansible and Azure CLI depend on it.

For Go CLI development with `MARS_DEV=true`, set `MARS_DEV_BINARY` to a
Linux-compatible `mars` binary if you want to override the binary in the image.
`MARS_DEV_ENTRYPOINT`, `MARS_DEV_VAULT_AWS`, and `MARS_DEV_VAULT_AZ` can
override the other Go helper binaries.
