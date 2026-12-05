#!/usr/bin/env bash
# ci/prune-ccache-checkpoints.sh keeps the newest checkpoints and deletes the
# rest, so the checkpoints the build saves cannot push the bootstrap checkout
# out of the repository-wide cache limit. This checks what it deletes, that it
# leaves every other cache alone, and that a listing that fails deletes
# nothing.
set -euo pipefail

HELPER_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
HELPER="${HELPER_DIR}/prune-ccache-checkpoints.sh"

fail() {
  echo "prune-ccache test: $1" >&2
  exit 1
}

tmp="$(mktemp -d "${TMPDIR:-/tmp}/kibaos-prune-ccache-test.XXXXXX")"
trap 'rm -rf "$tmp"' EXIT

# A gh that answers the listing with the entries below and records every
# delete by id. The listing is what the real --jq would print: created_at,
# id and key, one per line.
mkdir -p "${tmp}/bin"
cat >"${tmp}/bin/gh" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
out=${FAKE_GH_DELETES:?}
if [[ ${2:-} == --method ]]; then
  printf '%s\n' "${@: -1}" >>"${out}"
  exit 0
fi
if [[ ${FAKE_GH_LISTING_FAIL:-0} == 1 ]]; then
  echo 'gh: HTTP 500' >&2
  exit 1
fi
printf '%s\n' \
  '2026-12-01T00:05:00Z	15	ccache-x86_64-9-1-ckpt-3' \
  '2026-12-01T00:01:00Z	11	ccache-x86_64-9-1-ckpt-1' \
  '2026-12-01T00:03:00Z	13	ccache-x86_64-9-1-ckpt-2' \
  '2026-12-01T00:00:00Z	10	chromium-bootstrap-x86_64-9-1' \
  '2026-12-01T00:04:00Z	14	ccache-x86_64-9-1' \
  '2026-11-30T23:00:00Z	8	depot-tools-x86_64-9-1'
SH
chmod +x "${tmp}/bin/gh"

run_helper() {
  local keep=$1
  : >"${tmp}/deletes"
  env PATH="${tmp}/bin:${PATH}" \
    GH_TOKEN=fake-token \
    GITHUB_REPOSITORY=kibalabsllc/kibaos \
    FAKE_GH_DELETES="${tmp}/deletes" \
    bash "${HELPER}" "${keep}"
}

# 1: keeping one deletes the two older checkpoints and nothing else
run_helper 1 >/dev/null
grep -Fxq 'repos/kibalabsllc/kibaos/actions/caches/11' "${tmp}/deletes" ||
  fail 'the oldest checkpoint was not deleted'
grep -Fxq 'repos/kibalabsllc/kibaos/actions/caches/13' "${tmp}/deletes" ||
  fail 'the middle checkpoint was not deleted'
[[ $(wc -l <"${tmp}/deletes") -eq 2 ]] ||
  fail 'the prune deleted something other than the checkpoints'
grep -Fq 'chromium-bootstrap' "${tmp}/deletes" &&
  fail 'the prune deleted the bootstrap checkout'
grep -Fq 'kibaos/actions/caches/15' "${tmp}/deletes" &&
  fail 'the prune deleted the newest checkpoint'
grep -Fq 'kibaos/actions/caches/14' "${tmp}/deletes" &&
  fail 'the prune deleted the full ccache entry'

# 2: keeping none deletes every checkpoint, and only those
run_helper 0 >/dev/null
[[ $(wc -l <"${tmp}/deletes") -eq 3 ]] ||
  fail 'keeping none did not delete all three checkpoints'

# 3: a listing that fails deletes nothing rather than guessing
: >"${tmp}/deletes"
env PATH="${tmp}/bin:${PATH}" \
  GH_TOKEN=fake-token \
  GITHUB_REPOSITORY=kibalabsllc/kibaos \
  FAKE_GH_DELETES="${tmp}/deletes" \
  FAKE_GH_LISTING_FAIL=1 \
  bash "${HELPER}" 1 >/dev/null
[[ ! -s ${tmp}/deletes ]] ||
  fail 'a failed listing still deleted an entry'

# 4: without a token it touches nothing at all
: >"${tmp}/deletes"
env -u GH_TOKEN PATH="${tmp}/bin:${PATH}" \
  GITHUB_REPOSITORY=kibalabsllc/kibaos \
  FAKE_GH_DELETES="${tmp}/deletes" \
  bash "${HELPER}" 1 >/dev/null 2>&1
[[ ! -s ${tmp}/deletes ]] ||
  fail 'the prune deleted an entry without a token'

echo 'prune-ccache test passed'
