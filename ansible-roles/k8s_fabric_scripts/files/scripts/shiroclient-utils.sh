# shellcheck shell=bash
# Helpers for the scripts that run the shiroclient CLI in its pod
# (init-phylum.sh and phylum-vote.sh). Both must read the vote the same way:
# an install that took "the vote cannot be read" for "there is no vote" would
# change the phylum's configuration and then fail.
#
# The caller sets NAMESPACE and SUBSTRATE_VERSION, and sources
# channel-utils.sh first.

SHIROCLIENT=/opt/app

# One shiroclient-cli release per organization, each in its own namespace, and
# one pod in it. The select_*_pods helpers match Fabric labels, which these
# pods do not carry.
shiroclient_pod() {
    kubectl -n "$NAMESPACE" get pod -o name | head -n 1 | sed 's!^pod/!!'
}

# shiroclient ARG...: run the CLI in $pod. Each argument arrives as it is: no
# shell in the pod reads it, so a version or a reason cannot run a command.
shiroclient() {
    pod_exec "$pod" "$SHIROCLIENT" --config shiroclient.yaml \
        --client.tx-commit-timeout "$SHIRO_TX_COMMIT_TIMEOUT" \
        --client.tx-timeout "$SHIRO_TX_TIMEOUT" \
        --chaincode.version "$SUBSTRATE_VERSION" --phylum.version latest "$@"
}

# read_vote: set VOTE to on or off, and VOTE_STATUS to the status JSON.
# A shiroclient or a chaincode from before voting means off. Any other
# failure, such as a peer that does not answer, returns 1. VOTE_COMMAND is
# false when the shiroclient is the older one.
read_vote() {
    local err
    err="$(mktemp)"
    VOTE_COMMAND=true
    # $VOTE_STATUS is for the caller.
    if VOTE_STATUS="$(shiroclient vote status --json 2>"$err")"; then
        if [ "$(jq -r .on <<<"$VOTE_STATUS")" = true ]; then VOTE=on; else VOTE=off; fi
    elif grep -qF -e 'unknown command "vote"' -e 'has no voting' "$err"; then
        VOTE=off
        VOTE_STATUS='{}'
        # For the caller.
        if grep -qF 'unknown command "vote"' "$err"; then VOTE_COMMAND=false; fi
    else
        cat "$err" >&2
        rm -f "$err"
        echo "Failed to read the vote" >&2
        return 1
    fi
    rm -f "$err"
}
