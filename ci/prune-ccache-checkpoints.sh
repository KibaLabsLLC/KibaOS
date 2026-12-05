#!/usr/bin/env bash
# prune-ccache-checkpoints.sh: keep the newest KEEP ccache checkpoints and
# delete the rest.
#
# The build saves its ccache every CCACHE_CHECKPOINT_MINUTES while it runs.
# Each save lands under a new key because a saved cache entry cannot be
# overwritten, and left alone those entries would fill the repository-wide
# 10 GB cache and evict the Chromium bootstrap checkout the next run starts
# from. This deletes the checkpoint entries a newer one has replaced and
# keeps exactly KEEP of them, so at most one checkpoint and the entry being
# saved exist at a time.
#
# Only keys ending in -ckpt-<n> are touched. The full entries under the
# earlier builds' keys are exactly what the restore looks back through, and
# the bootstrap and depot_tools entries are not this cache's to drop.
#
# Pruning is best effort: a listing or a delete that fails leaves entries
# behind for the cache limit to evict, and never fails the build that is
# still compiling.
#
# Usage:
#   prune-ccache-checkpoints.sh [keep]
#
# Environment:
#   GH_TOKEN      a token with actions: write, e.g. ${{ github.token }}
#   GITHUB_REPOSITORY
#                 owner/repository, as Actions sets it
set -Eeuo pipefail

keep=${1:-1}
[[ $keep =~ ^[0-9]+$ ]] || {
    printf 'ci/prune-ccache-checkpoints.sh: keep must be a count: %s\n' "$keep" >&2
    exit 2
}

warn() { printf 'ci/prune-ccache-checkpoints.sh: %s\n' "$*" >&2; }

if [[ -z ${GH_TOKEN:-} ]]; then
    warn 'no GH_TOKEN, so the ccache checkpoints are left to the cache limit'
    exit 0
fi
if [[ -z ${GITHUB_REPOSITORY:-} ]]; then
    warn 'no GITHUB_REPOSITORY, so the ccache checkpoints are left alone'
    exit 0
fi
command -v gh >/dev/null 2>&1 || {
    warn 'gh is missing, so the ccache checkpoints are left to the cache limit'
    exit 0
}

# One page is plenty: each entry is a multi-gigabyte ccache directory, and the
# repository-wide limit holds far fewer than the hundred entries a page has.
listing=$(
    gh api "repos/${GITHUB_REPOSITORY}/actions/caches?per_page=100" \
        --jq '.actions_caches[] | [.created_at, .id, .key] | @tsv' 2>/dev/null
) || {
    warn 'could not list the caches, so the ccache checkpoints are left alone'
    exit 0
}

mapfile -t entries < <(
    printf '%s\n' "$listing" |
        awk -F'\t' 'NF == 3 && $3 ~ /^ccache-x86_64-.*-ckpt-[0-9]+$/ { print }' |
        LC_ALL=C sort -r
)

count=${#entries[@]}
if (( count <= keep )); then
    printf 'ccache checkpoints: %s entries, keeping %s\n' "$count" "$keep"
    exit 0
fi

for (( i = keep; i < count; i++ )); do
    IFS=$'\t' read -r _created id key <<<"${entries[i]}"
    [[ $id =~ ^[0-9]+$ ]] || continue
    if gh api --method DELETE \
        "repos/${GITHUB_REPOSITORY}/actions/caches/${id}" >/dev/null 2>&1; then
        printf 'Deleted the ccache checkpoint %s\n' "$key"
    else
        warn "could not delete ${key}; the cache limit will evict it"
    fi
done
