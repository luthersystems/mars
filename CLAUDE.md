# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## Development Workflow

- Always create a feature branch and submit a PR to `main` - never push directly to `main`
- A human will review the PR before merging. Exception: Dependabot minor and patch Go module updates are approved and auto-merged by `.github/workflows/dependabot-automerge.yml` once every required check passes; GitHub Actions updates and majors still need a person
- GitHub Actions automatically build and push Docker images to DockerHub for tagged releases

## Overview

Mars is Luther Systems' infrastructure management tool - a Docker-based wrapper around Terraform, Ansible, and Packer. It provides environment-aware infrastructure operations with integrated secret management (AWS Secrets Manager, Azure KeyVault).

## Build Commands

```bash
make                    # Build the Docker image (luthersystems/mars)
make build-amd64        # Build linux/amd64 image
make build-arm64        # Build linux/arm64 image
make push               # Push to registry
make push-manifests     # Publish multi-arch Docker manifests
make clean              # Remove build artifacts
```

## AWS Credentials Setup

Before running mars, set up AWS credentials using the `aws_login` helper:

```bash
aws_admin                 # Alias for: aws_login admin (assumes admin role with MFA)
aws_jump                  # Alias for: aws_login jump (assumes jump role with MFA)
aws_login <role>          # Generic: assumes specified role with MFA, 1-hour session
```

These use `speculate` to assume IAM roles with MFA and set AWS environment variables.

## Using the Mars CLI

Mars runs inside Docker. On macOS, use `mars_macos.sh` (typically aliased as `mars`).

Before running mars commands, source the vault reference file for your environment:
```bash
source vars/test/vault-ref    # Sets AWS_SM_SECRET_ID, AWS_REGION, etc.
```

```bash
# Terraform operations (most common)
mars <env> init                           # Initialize terraform
mars <env> plan                           # Plan changes
mars <env> plan --apply                   # Plan and apply in one step
mars <env> apply                          # Apply changes
mars <env> apply --approve                # Apply without confirmation
mars <env> plan --target=<resource>       # Repeat --target for multiple resources
mars <env> apply --target=<a> --target=<b> # Repeatable for apply too
mars <env> destroy --target=<a> --target=<b> # And for destroy
mars <env> terraform output <name>        # Get terraform output
mars <env> drift-check <planfile>         # Drift report as JSON; exit 0 none, 2 actionable drift, 1 error
mars <env> plan-summary <planfile>        # Change counts and addresses of a plan, as JSON
mars <env> plan-all                       # Plan every stage of mars-stages.yaml (docs/stages.md); exit 1 if a stage fails
mars <env> plan-stage <stage>             # Plan one stage; --check-drift exits as drift-check
mars <env> apply-stage <stage>            # Apply one stage (--plan f, --check-drift gate, --outputs); exit 0 or 1

# Ansible operations
mars <env> ansible-playbook playbook.yaml
mars <env> ansible-playbook -vvvv --aws-sm-secret-id="<id>" --aws-region="<region>" playbook.yaml
mars <env> ansible-vault-encrypt --aws-sm-secret-id="<id>" --aws-region="<region>"
mars <env> ansible-vault-decrypt --aws-sm-secret-id="<id>" --aws-region="<region>"

# Development mode (mount local mars source)
MARS_DEV=true MARS_DEV_ROOT=~/path/to/mars mars <env> <command>

# Debug mode
MARS_DEBUG=true mars <env> <command>

# Interactive shell in container
MARS_SHELL=true mars <env>
```

## Architecture

### Entry Points
- `cmd/mars-entrypoint` - Container entrypoint, sets up user permissions, then calls `/opt/mars/mars`
- `cmd/mars` - Go CLI entrypoint
- `internal/terraform` - Terraform wrapper with workspace management and var file aggregation from `vars/common/` and `vars/<env>/`
- `internal/ansible` - Ansible wrapper with vault integration (Azure KeyVault, AWS Secrets Manager)
- `internal/packer`, `internal/alb` - Packer and ALB helper commands
- `cmd/vault-*` - Go helper binaries for Ansible `--vault-id` integration

### Ansible Roles (`ansible-roles/`)

**Kubernetes/Helm:**
- `helm`, `helm_charts` - Helm installation and chart deployment
- `kubectl`, `eks_cluster_init`, `eks_upgrade` - Kubernetes/EKS management
- `k8s_static_resources`, `k8s_pv_data`, `k8s_pvc` - Static manifests and storage
- `k8s_external_dns`, `k8s_coredns_config` - DNS configuration

**Hyperledger Fabric (blockchain):**
- `k8s_fabric_ca` - Certificate Authority
- `k8s_fabric_peer`, `k8s_fabric_orderer` - Peer and orderer nodes
- `k8s_fabric_channel`, `k8s_fabric_chaincode` - Channel and chaincode management
- `k8s_fabric_cli`, `k8s_fabric_scripts` - CLI tools and utilities
- `shiroclient_cli`, `shiro_phylum_init` - one organization's shiroclient CLI pod, and the phylum install. On a network with voting the same install proposes the version, stops the play while the vote is open, and makes it live on the next run
- `shiro_phylum_vote`, `shiroclient_vote_portal` - one organization's vote on the phylum version, and its voting portal (docs/voting.md; test `scripts/test-phylum-vote.sh`)
- `k8s_fabric_version_guard` - Refuses an orderer or peer run that changes the running Fabric version unless `is_fabric_upgrade` is true (mars#348; test `scripts/test-fabric-version-guard.sh`)

**Monitoring:**
- `prometheus`, `fluentbit`, `journald` - Metrics and logging

**Infrastructure:**
- `aws_lb_controller` - AWS load balancing (`alb_ingress_controller` only uninstalls the legacy v1 controller)
- `bastion_init` - Bastion host setup

### Local network (`local/k3d/`)
- `local/k3d/fabric.yaml`, `phylum.yaml`, `monitoring.yaml` - a Fabric network (and a phylum, in demo mode, and Prometheus by the `prometheus` role with `k8s_prometheus_remote_write: false` plus Grafana 12 with `grafana-dashboards/`) on a local k3d cluster, by the roles and charts a deployed network runs and no others; `local.yaml` holds every local difference as values. The image ships them at `/opt/mars/local/k3d`. luthersystems/fabric-network-builder's `k3d/k3d.sh` makes the cluster and crypto material and runs them; CI job `k3d-fabric` runs that script with this checkout (`MARS_DEV_ROOT`, pinned `FNB_REF`) (docs/local-k3d.md)

### Ansible Plugins (`ansible-plugins/`)
- `filter/dict_filters.py` - `dict_without_keys` filter
- `filter/fabric_filters.py` - `luther_fabric_org_domain` for Fabric domains
- `lookup/grafana_dashboard_dir.py` - Load Grafana dashboards from directory

### Terraform Integration
- Uses tfenv for version management (requires `.terraform-version` file)
- Variable files loaded from `vars/common/*.tfvars` and `vars/<env>/*.tfvars`
- Workspaces correspond to environments

## Version Pinning

In managed repositories:
```bash
# Pin mars version
echo v0.92.0 > .mars-version

# Pin terraform version (required)
echo 1.7.3 > .terraform-version
```

## CI/CD & Releases

- `.github/workflows/mars-ci.yml` - Builds on PRs to main, in the merge queue and on pushes to main (amd64 + arm64). Its gate job `ci-all`, "CI (all required checks)", is the required check: it passes only when every job passed, or skipped because the PR changes docs only (`*.md`, `docs/`, `.claude/`; `scripts/ci-changes.sh`, tested by `scripts/ci-changes-test.sh`). Add each new job to its `needs`
- `.github/workflows/mars-release.yml` - Triggered by git tags, builds and pushes multi-arch images to DockerHub
- After the images are pushed, a `vX.Y.Z` tag runs `scripts/deploy.sh`, which bumps `.mars-version` in luthersystems/ui-infrastructure (its `bump_mars_version.sh`, as connectorhub and substrate do). The push runs in `release-push.yml`, from main after the release completes, with a one-hour `luther-deploy` GitHub App token minted through workload federation, so no key is stored (common-infrastructure README "Federated push Apps"). That push deploys the release to platform-test. Prod shares the pin but deploys only by a manual dispatch
- Images are built with Docker buildx for both amd64 and arm64 architectures
- Releases log in to Docker Hub with OIDC (`.github/actions/configure-dockerhub`), not a stored token. The connection ID is set in that action (not a secret, no repo variable). PR CI pulls public images anonymously. The OIDC token lasts 60 minutes, so keep each Docker step under 60 minutes and log in again before a later Docker step
- To release: create a git tag (e.g., `v0.92.0`) and push it - GitHub Actions handles the rest
- `.github/workflows/mars-release-dispatch.yml` (dispatch from `main`) cuts the next minor or patch release. Its first job picks the version (`scripts/next-release-version.sh` or `version_override`); its second is the org's shared release workflow (luthersystems/.github `release-tag.yml`), which requires the `mars-ci.yml` push run on that commit to pass, writes the notes with its shared list (`notes: changes`: one line per merged PR or direct push on `main`'s first-parent history since the last tag; the script comes from luthersystems/.github `v1`), and runs only the one `gh release create --target <sha>` command with the luther-release-tag App's token (minted from KMS, no stored key). `mars-release.yml` refuses a release tag that is not on `main` (pre-release tags with a `-` are not checked). Only a plain `vX.Y.Z` tag moves `:latest`
