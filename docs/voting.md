# Voting on the phylum version

On a network of several organizations, one organization installs each phylum
version for all of them. luthersystems/substrate can let the organizations vote
on it instead ([docs/vote-portal.md](https://github.com/luthersystems/substrate/blob/main/docs/vote-portal.md)
there has the rules, the charter and the portal). This page is about the roles:
how a network that runs today turns voting on, and what a deploy is then.

Voting is off until the organizations turn it on, and the same roles serve a
network with voting and one without. So there is one set of playbooks, and a
network changes its inventory and not its plays.

## What changes in a deploy

| | Voting off | Voting on |
| --- | --- | --- |
| First run of a deploy with a new version | Installs it, then rolls the application | Proposes it, then stops with `WAITING FOR VOTES, not an error` |
| | | The organizations vote, and the charter's wait goes by |
| Second run of the same deploy | Changes nothing | Makes it live, runs its migrations, then rolls the application |

The play stops and does not warn, because the tasks after `shiro_phylum_init`
roll the application. An application that needs the new version would fail
against the old one. The run is red in CI while the vote is open.

The charter has a wait, such as `48h`, between the approval and the moment the
version can go live. In it every organization sees what is about to happen, and
an organization that voted for it can cancel it with the action `withdraw`. A
deploy in the wait stops with the same message and the time from which it can
go on. An emergency has no wait, and needs the charter's emergency bar.

`shiro_phylum_init` never votes. A vote says that a person at the organization
read the code.

A deploy always reads the vote first. A shiroclient or a chaincode from before
voting counts as "off". When the vote cannot be read for another reason, the
deploy stops and changes nothing.

## Roles and settings

| Role | What it does |
| --- | --- |
| `shiroclient_cli` | The pod that signs for one organization. A network that votes has one for each organization, each in a namespace of its own. |
| `shiro_phylum_init` | Installs the version, or proposes it and later makes it live. |
| `shiro_phylum_vote` | One organization's part in the vote, from Ansible. |
| `shiroclient_vote_portal` | The page where one organization votes. |

Settings of `shiro_phylum_init` for a network that votes:

| Setting | Use |
| --- | --- |
| `shiro_phylum_init_migrations` | How many steps of context migrations to run after the version is live. Too few stops the play, and the next run goes on from there. It needs a shiroclient that has `vote migrate`, also with voting off. |
| `shiro_phylum_init_fits`, `_source` | Texts of the proposal: how the change fits the charter, and a link to the code. |
| `shiro_phylum_init_emergency` | Propose as an emergency: no wait, with the charter's emergency bar. |
| `shiro_phylum_init_wait_ok` | Go on while the vote is open. The play then reads `shiro_phylum_init_waiting`. |

`shiro_phylum_vote_action` is one of:

| Action | Needs | Use |
| --- | --- | --- |
| `status` | | Show what is live and what is proposed. |
| `propose` | version | Propose the package that the pod holds, or to go back to it when it ran before. |
| `approve` | version, fingerprint | Vote for the version. |
| `withdraw` | | Take this organization's vote back. In the wait this cancels a version that needs the vote. |
| `withdraw-proposal` | version | Withdraw this organization's proposal. |
| `propose-charter` | charter, or `end` | Start voting, change the charter, or end voting. |
| `accept-charter` | charter ID | Vote for the charter proposal. |
| `withdraw-charter` | | Take this organization's charter vote back. |
| `adopt-charter` | charter ID | Put an approved charter into effect after the wait. The first charter needs no such step, and neither does a network whose wait is `0h`. |

Each action but `status` can run again: it reports "ok" and not "changed" when
its work is done.

`approve` needs the fingerprint of the code that the organization reviewed, and
does not look it up in the proposal. If it did, a person could approve code
that nobody has seen. Two builds of the same source can have different
fingerprints, because a zip holds file times. So build the source, and compare:

```bash
shiroclient ... vote compare v2 my-build.zip
```

It prints the fingerprint to approve only when every file is equal.

## Several organizations

An endorsement policy that needs peers of several organizations, such as
`OutOf(2,'Org1MSP.member','Org2MSP.member','Org3MSP.member')`, makes the vote
strong: no organization can change the count alone. shiroclient then needs two
more settings, on `shiroclient_cli` and on the application's gateway:

| Role setting | Chart value | |
| --- | --- | --- |
| `shiroclient_cli_client_mode: gateway` | `sdk.clientMode` | The organization's own peer asks the other peers to endorse. The default, the Fabric SDK, asks only its own. |
| `shiroclient_cli_other_orgs` | `sdk.network.otherOrgs` | The peers of the other organizations. Without them a transaction that waits for an earlier one fails with "discovery peer is unlisted". |

Give the pod of each organization its own keys only
(`shiroclient_cli_keep_keys_only_for_org`). An operator that holds the keys of
every organization can vote for every organization, and then the vote is a
record and not a check. With a separate operator for each organization, each
one runs the vote playbook for its own, from its own repository.

## A separate operator for each organization

Each operator has its own repository, its own cluster and only its own
organization's keys. The roles need these settings:

| Setting | Use |
| --- | --- |
| `k8s_fabric_orderer_cluster_size: 0` | For an operator that runs no orderers. Its peers join the channel that the orderers' operator made, so that operator deploys first. |
| `k8s_fabric_chaincode_external_orgs` | The other operators' organizations, each with its `domain`. The commit asks a peer of each. |

The peers must reach each other, and the orderers, on port 7051 and 7050 at the
names in their certificates.

A new substrate version needs every operator. Each one runs its deploy. All but
the last stop with `WAITING FOR OTHER OPERATORS, not an error` and the names of
the organizations that have not approved. The last one commits the version.
Then the others run the same deploy again. The version before stays in use
until the commit.

The admin organization is the one whose deploy installed the first phylum
version, so on a new network let the operator that you want for it finish
first. `shiroclient vote status --json` shows it as `admin_msp`.

A phylum release does not need every operator. With a policy of two of three,
it goes on while one organization's peers are down. This needs a shiroclient
from the same release as voting, or later.

## Turn voting on for a network that runs today

The plays of a deployed network are in its infrastructure repository. In
luthersystems/sandbox-infrastructure-template, and the repositories made from
it, `docs/voting.md` has these steps with the playbooks and settings there.

1. Move the repository to a mars release that has these roles.
2. Upgrade substrate on every peer of the channel. A peer on an older release
   refuses each request while voting is on.
3. Point the application's gateway at phylum version `latest`. When a version
   goes live, the version before it stops answering. A gateway on a fixed
   version would fail every request until the next deploy.
4. Deploy as always, to see that nothing else changed.
5. Install the portal at each organization, or plan to use the playbook.
6. Propose a charter with `propose-charter`. Each organization that it names
   accepts it, and the admin organization too. The last one turns voting on.

To stop, `propose-charter` with `end`, then `accept-charter`, and after the wait
`adopt-charter`, both with the ID `end-voting`. Then a deploy installs versions
directly again.

## What to know before you start

- **The configuration is not part of the vote.** The phylum's bootstrap
  configuration is written by the deploy that makes the version live. When a
  version needs new configuration, make it live with the deploy and not with
  the button in the portal.
- **Migrations run after the version is live**, so the new code must read data
  in the old layout until they end. The vote approves the version, and its
  migrations with it. They can run as often as needed with no new vote.
- **Flows**: check that the new version covers the runs that are open
  (`shirotester flow-coverage`) before you propose it. After the vote it is
  late to find a gap: the version is refused when it goes live.
- **The application of the old version** can call the new phylum for the time
  between the two steps of a deploy. Keep each phylum version usable by the
  application before it, as an install without voting needs too.
- **A version that cannot load is found late.** The peers load it when it goes
  live, and refuse it then. The version before stays live, but the votes are
  spent. Run the phylum's tests with the substrate version of the network
  before you propose it.
- **Each package needs a `CHANGE.md`**, the note that the voters read.

## Tests

`scripts/test-phylum-vote.sh` runs both scripts against a fake cluster, and
`scripts/smoke-helm-charts.sh` checks the chart: with every setting off it
renders no part of this.
