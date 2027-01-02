#!/bin/bash
#
# init-phylum.sh SUBSTRATE_VERSION PHYLUM_VERSION
#
# Puts a phylum version in service, on a network with or without voting
# (luthersystems/substrate docs/vote-portal.md). It is one script for both so
# that a deploy stays the same command when a network turns voting on:
#
# - no voting: install the version, as always.
# - voting: the first run proposes the version and exits with 4, which means
#   that it waits for the vote. The same run after the vote makes it live.
#
# This script never votes. A vote is the decision of a person who read the
# code (phylum-vote.sh).
#
# Environment: SHIRO_TX_COMMIT_TIMEOUT, SHIRO_TX_TIMEOUT, and optionally
#   SHIRO_MIGRATIONS     how many context migrations to run at most (0: none)
#   SHIRO_VOTE_FITS      how the change fits the charter, for the proposal
#   SHIRO_VOTE_SOURCE    where the code comes from, for the proposal
#   SHIRO_VOTE_EMERGENCY true: propose it as an emergency

set -x

SUBSTRATE_VERSION="$1"
PHYLUM_VERSION="$2"

NAMESPACE="${NAMESPACE:-shiroclient-cli}"
MIGRATIONS="${SHIRO_MIGRATIONS:-0}"

source "${BASH_SOURCE%/*}/channel-utils.sh"
source "${BASH_SOURCE%/*}/shiroclient-utils.sh"

pod="$(shiroclient_pod)"

IN_SERVICE="Phylum version is initialized and in service"
WAITING="Phylum version waits for the organizations' vote"

# migrate: run what is left of the live version's context migrations. A run
# that stopped half way leaves the version in service, so a second deploy must
# continue them and not stop at "in service". "vote migrate" works with voting
# off too. It runs them on the version that answers as latest, the newest one
# in service, so it runs only when that is this one.
migrate() {
    [ "$MIGRATIONS" -gt 0 ] || return 0
    local latest
    latest="$(jq -r '[.phyla[] | select(.status == "IN_SERVICE")] | max_by(.init_timestamp) | .phylum_id' <<<"$phyla")"
    if [ "$latest" = "$PHYLUM_VERSION" ]; then
        shiroclient vote migrate -l "$MIGRATIONS" || exit 1
    fi
}

read_vote || exit 1
if [ "$MIGRATIONS" -gt 0 ] && [ "$VOTE_COMMAND" = false ]; then
    # Say it before the install: this shiroclient could start the migrations,
    # and a second deploy could not go on with them.
    echo "shiro_phylum_init_migrations needs a shiroclient that has \"vote migrate\": upgrade it, or set it to 0" >&2
    exit 1
fi

WRITE_CONFIG=true
if [ "$VOTE" = on ]; then
    if [ "$(jq -r .live.version <<<"$VOTE_STATUS")" = "$PHYLUM_VERSION" ]; then
        # init checks that the live code is this package, and migrates.
        WRITE_CONFIG=false
    else
        proposal="$(jq -c --arg v "$PHYLUM_VERSION" '. as $s | (.code // []) | to_entries[]
            | select(.value.version == $v)
            | {fingerprint: .value.fingerprint, how: $s.verdicts[.key].how, why: $s.verdicts[.key].why}' <<<"$VOTE_STATUS")"
        if [ -n "$proposal" ]; then
            # init checks this too, but only after the configuration is
            # written: the live version would then run with the
            # configuration of code that nobody approved.
            yours="$(shiroclient vote fingerprint /phylum/phylum.zip)"
            if [ "$yours" != "$(jq -r .fingerprint <<<"$proposal")" ]; then
                echo "Phylum $PHYLUM_VERSION is proposed with other code ($yours here): give new code a new version" >&2
                exit 1
            fi
        fi
        if [ -n "$proposal" ] && [ -z "$(jq -r '.how // ""' <<<"$proposal")" ]; then
            # It waits still. Stop here, before init: votes that arrive in
            # this moment would let init make the version live without its
            # configuration.
            echo "$WAITING: $(jq -r .why <<<"$proposal")" >&2
            exit 4
        fi
        # The configuration is not part of the vote, and the live version can
        # read it. So write it only when this run makes the new version live.
        [ -n "$proposal" ] || WRITE_CONFIG=false
    fi
else
    phyla="$(shiroclient call get_phyla '{}')"
    # Check if the desired phylum is in service
    if jq -r '.phyla[] | select(.status == "IN_SERVICE") | .phylum_id' <<<"$phyla" | grep -Fx -e "$PHYLUM_VERSION"; then
        migrate
        echo "$IN_SERVICE"
        exit 0
    fi
    # Check if the desired phylum is out of service
    if jq -r '.phyla[] | select(.status != "IN_SERVICE") | .phylum_id' <<<"$phyla" | grep -Fx -e "$PHYLUM_VERSION"; then
        echo "Phylum version is not in service"
        exit 1
    fi
fi

# Load the phylum configuration file
if [ "$WRITE_CONFIG" = true ]; then
    # The pod reads the file, so that set -x does not print it here.
    # shellcheck disable=SC2016 # expanded by the shell in the pod
    pod_exec "$pod" sh -c 'exec "$@" "[\"bootstrap-cfg\", \"$(cat /phylum/config.json.b64)\"]"' sh \
        "$SHIROCLIENT" --config shiroclient.yaml --chaincode.version "$SUBSTRATE_VERSION" \
        --phylum.version latest call set_app_control_property
    if [[ $? -ne 0 ]]; then
        echo "Failed to load phylum config" >&2
        exit 1
    fi
fi

# Install the phylum, or release it through the vote
args=(init --seed-size 4096 --iterations "$MIGRATIONS")
if [ "$VOTE" = on ]; then
    # An older shiroclient does not know these flags.
    [ -z "${SHIRO_VOTE_FITS:-}" ] || args+=(--fits "$SHIRO_VOTE_FITS")
    [ -z "${SHIRO_VOTE_SOURCE:-}" ] || args+=(--source "$SHIRO_VOTE_SOURCE")
    [ "${SHIRO_VOTE_EMERGENCY:-false}" != true ] || args+=(--emergency)
fi
shiroclient "${args[@]}" "$PHYLUM_VERSION" /phylum/phylum.zip
rc=$?
case "$rc" in
0)
    # The role reads this line as "nothing changed".
    if [ "$VOTE" = on ] && [ "$WRITE_CONFIG" = false ]; then echo "$IN_SERVICE"; fi
    ;;
4)
    echo "$WAITING" >&2
    exit 4
    ;;
3)
    echo "The version is in service, but its migrations did not end: run this again" >&2
    exit 1
    ;;
*)
    echo "Failed to upgrade phylum" >&2
    exit 1
    ;;
esac
