#!/bin/bash
#
# phylum-vote.sh SUBSTRATE_VERSION ACTION [ARG...]
#
# One organization's part in the vote on the phylum version
# (luthersystems/substrate docs/vote-portal.md), for a network whose people
# work with Ansible and not with the portal. It signs as the organization
# whose shiroclient-cli runs in NAMESPACE.
#
#   status                          what is live, and what is proposed
#   propose VERSION                 propose the package that the pod holds, or
#                                   to go back to it when it ran before
#   approve VERSION FINGERPRINT     vote for a version
#   withdraw                        take back this organization's vote, which
#                                   it must do before it can leave a version
#                                   that has enough votes
#   withdraw-proposal VERSION       withdraw this organization's proposal
#   propose-charter FILE|end        propose to start voting, to change the
#                                   charter, or to end voting
#   accept-charter ID               vote for a charter proposal
#
# Each action but status can run again: it does nothing when its work is done.
# So a playbook that failed half way, or that runs for several organizations,
# can start over.
#
# approve takes the fingerprint from the caller and never looks it up. The
# caller gets it from a build of the code that they reviewed (shiroclient vote
# fingerprint ZIP). If the script read it from the ledger, a person could
# approve code that nobody at the organization has seen.
#
# Environment: NAMESPACE, SHIRO_TX_COMMIT_TIMEOUT, SHIRO_TX_TIMEOUT, and
#   SHIRO_VOTE_FITS, SHIRO_VOTE_SOURCE, SHIRO_VOTE_EMERGENCY (propose)
#   SHIRO_VOTE_REASON (the votes and the charter proposal)

set -euo pipefail

SUBSTRATE_VERSION="$1"
ACTION="$2"
shift 2

source "${BASH_SOURCE%/*}/channel-utils.sh"
source "${BASH_SOURCE%/*}/shiroclient-utils.sh"

fail() {
    echo "$*" >&2
    exit 1
}
# The role reads this line as "nothing changed".
unchanged() {
    echo "Nothing to do: $*"
    exit 0
}

pod="$(shiroclient_pod)"
[ -n "$pod" ] || fail "no shiroclient-cli pod in $NAMESPACE"
read_vote || exit 1
[ "$VOTE_STATUS" != '{}' ] || fail "this network's substrate has no voting: upgrade it first"
q() { jq -r "$@" <<<"$VOTE_STATUS"; }
reason=(--reason "${SHIRO_VOTE_REASON:-}")

case "$ACTION" in
status)
    shiroclient vote status
    ;;
propose)
    version="$1"
    [ "$VOTE" = on ] || fail "voting is off: a deploy installs the version"
    mine="$(shiroclient vote fingerprint /phylum/phylum.zip)"
    theirs="$(q --arg v "$version" '[(.code // [])[], .live | select(.version == $v) | .fingerprint][0] // ""')"
    if [ -n "$theirs" ]; then
        [ "$mine" = "$theirs" ] || fail "$version is on the ledger with other code ($theirs, and yours has $mine)"
        unchanged "$version is proposed or live already, $mine"
    fi
    args=(--fits "${SHIRO_VOTE_FITS:-See the change note in the package.}")
    [ -z "${SHIRO_VOTE_SOURCE:-}" ] || args+=(--source "$SHIRO_VOTE_SOURCE")
    [ "${SHIRO_VOTE_EMERGENCY:-false}" != true ] || args+=(--emergency)
    package=(/phylum/phylum.zip)
    ran="$(q --arg v "$version" '[(.versions // [])[] | select(.version == $v) | .fingerprint][0] // ""')"
    if [ -n "$ran" ]; then
        # To go back is a proposal with no package: the ledger has the code.
        [ "$mine" = "$ran" ] || fail "$version ran before with other code ($ran, and yours has $mine)"
        package=()
    fi
    shiroclient vote propose "$version" ${package[@]+"${package[@]}"} "${args[@]}"
    echo "Proposed $version, $mine"
    ;;
approve)
    version="$1" fingerprint="$2"
    [ "$VOTE" = on ] || fail "voting is off"
    # A vote counts for the round and the proposal it names. An equal vote of
    # an earlier round or of a withdrawn proposal does not count, and has to
    # be cast again.
    if q --arg v "$version" --arg f "$fingerprint" '. as $s
        | [(.code // [])[] | select(.version == $v) | .tx_id] as $open
        | any((.code_ballots // [])[]; .msp == $s.you and .id == $v and .fingerprint == $f
              and .round == $s.round and (.proposal as $p | $open | index($p) != null))' | grep -qx true; then
        unchanged "$(q .you) votes for $version already"
    fi
    if [ "$(q .live.version)" = "$version" ] && [ "$(q .live.fingerprint)" = "$fingerprint" ]; then
        unchanged "$version is live already"
    fi
    shiroclient vote cast "$version" "$fingerprint" "${reason[@]}"
    ;;
withdraw)
    # A ballot of an earlier round counts for nothing, so there is nothing to
    # take back.
    if ! q '. as $s | any((.code_ballots // [])[]; .msp == $s.you and .round == $s.round)' | grep -qx true; then
        unchanged "$(q .you) has no open vote"
    fi
    shiroclient vote withdraw
    ;;
withdraw-proposal)
    if ! q --arg v "$1" 'any((.code // [])[]; .version == $v)' | grep -qx true; then
        unchanged "$1 is not proposed"
    fi
    shiroclient vote withdraw-proposal "$1"
    ;;
propose-charter)
    if [ "$1" = end ]; then
        [ "$VOTE" = on ] || unchanged "voting is off already"
        # A second proposal replaces the first, and the votes for it are lost.
        if q 'any((.charters // [])[]; .charter == null)' | grep -qx true; then
            unchanged "it is proposed already to end voting"
        fi
        shiroclient vote propose-charter end "${reason[@]}"
    else
        # The same charter again would be a change to nothing, or would
        # replace the open proposal and lose the votes for it. The ledger
        # sorts the voters and fills in what a file can leave out, so compare
        # both in that form.
        want="$(jq -c . "$1")" || fail "$1 is not JSON"
        if [ "$(q --argjson w "$want" '
            def norm: if type != "object" then . else
                .notice_hours //= 0
                | .voters |= (map(if .name == "" then del(.name) else . end) | sort_by(.msp))
                | if .forced.msp == "" then del(.forced.msp) else . end end;
            [.charter, (.charters // [])[].charter] | any(norm == ($w | norm))')" = true ]; then
            unchanged "this charter is proposed or in force already"
        fi
        # shellcheck disable=SC2016 # expanded by the shell in the pod
        kubectl -n "$NAMESPACE" exec -i "$pod" -- sh -c 'cat >/tmp/charter.json' <"$1"
        shiroclient vote propose-charter /tmp/charter.json "${reason[@]}"
    fi
    read_vote && q '(.charters // [])[] | "Proposed charter \(.id) by \(.by)"'
    ;;
accept-charter)
    # The ID is the hash of the charter. A proposal that was withdrawn and
    # made again has the same one, and a vote for the first does not count
    # for the second.
    if q --arg id "$1" '. as $s | [(.charters // [])[] | select(.id == $id) | .tx_id] as $open
        | any((.charter_ballots // [])[]; .msp == $s.you and .id == $id and .round == $s.charter_number
              and (.proposal as $p | $open | index($p) != null))' | grep -qx true; then
        unchanged "$(q .you) accepted $1 already"
    fi
    shiroclient vote cast-charter "$1" "${reason[@]}"
    ;;
*)
    fail "unknown action $ACTION"
    ;;
esac
