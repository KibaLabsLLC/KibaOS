#!/usr/bin/env bash
# The privacy decision, its record, and the gate in front of it.
#
# The consent file is the contract between the installer and the telemetry
# module: version 1, a top-level agreed flag, the one scope it covers, and the
# moment the choice was made. Everything else in the module fails closed, so a
# record that is missing, malformed or granted without an explicit choice is
# the only real safety property here. This checks the record the screen
# produces, and that neither choice exists before the disclosure is read.
set -Eeuo pipefail

ROOT=$(cd -- "$(dirname -- "$0")/../.." && pwd -P)
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

fail() { echo "test-telemetry: $*" >&2; exit 1; }
check() { [[ $2 == "$3" ]] || fail "$1: expected '$3', got '$2'"; }

export KIBAOS_INSTALLER_TUI_LIB=1
export KIBAOS_TUI_COLUMNS=68 KIBAOS_TUI_HEIGHT=20
export KIBAOS_TUI_COLOR=none KIBAOS_TUI_FRAME=ascii
# shellcheck source=../bin/kibaos-installer-tui
. "$ROOT/installer/bin/kibaos-installer-tui"

CONSENT=$TMP/telemetry-consent.state
export KIBAOS_TELEMETRY_CONSENT_FILE=$CONSENT

# --- nothing is consented to before a choice --------------------------------
TELEMETRY_CHOICE=
[[ ! -e $CONSENT ]] || fail 'a consent record existed before anybody chose'
build_engine_args
for arg in "${ENGINE_ARGS[@]}"; do
  [[ $arg != --telemetry-consent-file ]] ||
    fail 'the engine was told about consent before a choice was made'
done

# --- sharing ----------------------------------------------------------------
telemetry_set_choice share || fail 'sharing hardware details could not be recorded'
check 'choice' "$TELEMETRY_CHOICE" share
[[ -f $CONSENT ]] || fail 'the share choice wrote no consent record'
check 'mode' "$(stat -c %a "$CONSENT")" 644
python3 - "$CONSENT" <<'PY' || fail 'the share record does not match the telemetry module schema'
import json
import re
import sys

record = json.load(open(sys.argv[1], encoding="utf-8"))
assert sorted(record) == ["agreed", "recorded_at", "scopes", "version"], record
assert record["version"] == 1, record
assert record["agreed"] is True, record
assert record["scopes"] == {"device_inventory": True}, record
assert re.fullmatch(r"\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ", record["recorded_at"]), record
PY

build_engine_args
found=0
for (( i = 0; i < ${#ENGINE_ARGS[@]}; i++ )); do
  [[ ${ENGINE_ARGS[i]} != --telemetry-consent-file ]] || {
    check 'engine consent path' "${ENGINE_ARGS[i + 1]}" "$CONSENT"
    found=1
  }
done
(( found )) || fail 'the share record was not passed to the engine'

# --- declining --------------------------------------------------------------
telemetry_set_choice decline || fail 'declining could not be recorded'
check 'choice' "$TELEMETRY_CHOICE" decline
python3 - "$CONSENT" <<'PY' || fail 'the decline record does not match the telemetry module schema'
import json
import sys

record = json.load(open(sys.argv[1], encoding="utf-8"))
assert record["version"] == 1, record
assert record["agreed"] is False, record
assert record["scopes"] == {"device_inventory": False}, record
PY

# A choice that cannot be written down is not a choice. No partial file is
# left at the failed path, the record that was already there is untouched, and
# the engine stays on the no-consent path.
before=$(cat "$CONSENT")
TELEMETRY_CHOICE=
KIBAOS_TELEMETRY_CONSENT_FILE=/nonexistent/kibaos/telemetry-consent.state
if telemetry_set_choice share; then
  fail 'a record written nowhere was reported as recorded'
fi
check 'failed write leaves no choice' "$TELEMETRY_CHOICE" ''
# The visible error belongs to the screen that tried to write, not to the
# renders below it.
TELEMETRY_ERROR=
export KIBAOS_TELEMETRY_CONSENT_FILE=$CONSENT
[[ $(cat "$CONSENT") == "$before" ]] ||
  fail 'a failed write changed the record that was already there'

# An unknown answer, which a broken renderer could send, is refused.
TELEMETRY_CHOICE=decline
telemetry_set_choice maybe && fail 'an unknown consent choice was accepted'
check 'refused choice leaves the answer' "$TELEMETRY_CHOICE" decline

# --- the gate in front of the choices ---------------------------------------
# The first screenful must not offer either answer, and the last one must.
max=$(telemetry_max_scroll)
(( max > 0 )) || fail 'the disclosure fits on one screen, so it is not gated by reading it'
screen_telemetry 0 >"$TMP/top.out"
grep -Fq 'Scroll to the end' "$TMP/top.out" ||
  fail 'the top of the disclosure does not say it has to be read to the end'
! grep -Fq "Don't send my data" "$TMP/top.out" ||
  fail 'the decline choice exists before the disclosure has been read'
! grep -Fq 'Share hardware details' "$TMP/top.out" ||
  fail 'the share choice exists before the disclosure has been read'
# The frame puts a border between lines, so a sentence can break across one.
# These are the two claims the page exists to make, and each has to be on the
# first screenful rather than below the fold.
grep -Fq 'personal data' "$TMP/top.out" ||
  fail 'the disclosure does not say that personal data is never sent'
grep -Fq 'telemetry data' "$TMP/top.out" ||
  fail 'the disclosure does not say what is sent'

screen_telemetry "$max" >"$TMP/end.out"
grep -Fq "Don't send my data" "$TMP/end.out" ||
  fail 'the decline choice is not offered at the end of the disclosure'
grep -Fq 'Share hardware details' "$TMP/end.out" ||
  fail 'the share choice is not offered at the end of the disclosure'

# Keys pressed above the last line do nothing. The record that was there stays
# there, and the screen keeps waiting.
TELEMETRY_CHOICE=decline
printf 'd\n' >"$TMP/early.keys"
exec {_TUI_KEYFD}<"$TMP/early.keys"
export _TUI_KEYFD KIBAOS_TUI_KEYS="$TMP/early.keys"
run_telemetry >/dev/null 2>&1 && fail 'a choice made before the end of the page was accepted'
check 'early key leaves the answer' "$TELEMETRY_CHOICE" decline
exec {_TUI_KEYFD}<&-
unset _TUI_KEYFD KIBAOS_TUI_KEYS

# And at the end it records the answer.
TELEMETRY_CHOICE=
rm -f "$CONSENT"
for _ in $(seq 1 80); do printf 'down\n'; done >"$TMP/end.keys"
printf 'd\n' >>"$TMP/end.keys"
exec {_TUI_KEYFD}<"$TMP/end.keys"
export _TUI_KEYFD KIBAOS_TUI_KEYS="$TMP/end.keys"
run_telemetry >/dev/null || fail 'the disclosure could not be scrolled to its end'
check 'choice after reading' "$TELEMETRY_CHOICE" decline
[[ -f $CONSENT ]] || fail 'reading to the end and choosing wrote no record'
grep -Fq '"agreed":false' "$CONSENT" || fail 'the decline choice recorded agreement'
exec {_TUI_KEYFD}<&-
unset _TUI_KEYFD KIBAOS_TUI_KEYS

# --- the engine accepts one whole decision and nothing else --------------
#
# The record is copied into the installed system, so the engine checks the
# exact shape the telemetry module parses rather than trusting the renderer.
# A valid record gets past this check and stops at the next missing argument,
# which is how the test proves the check passed without needing a disk.
ENGINE=$ROOT/installer/bin/kibaos-install
engine_run() {
  KIBAOS_JOURNAL_PATH=$TMP/journal.jsonl KIBAOS_JOURNAL_RAW=$TMP/install.log \
    "$ENGINE" --target /dev/kibaos-test-disk --username audit \
    --telemetry-consent-file "$1" --dry-run 2>&1
}

BAD=$TMP/consent-bad.state
printf '%s\n' '{"agreed":true}' >"$BAD"
chmod 0644 "$BAD"
if out=$(engine_run "$BAD"); then fail 'a malformed consent record was accepted'; fi
grep -Fq 'not a version 1 KibaOS consent record' <<<"$out" ||
  fail 'the engine refused a malformed record for the wrong reason'

MIXED=$TMP/consent-mixed.state
printf '%s\n' \
  '{"version":1,"agreed":true,"scopes":{"device_inventory":false},"recorded_at":"2026-01-01T00:00:00Z"}' \
  >"$MIXED"
chmod 0644 "$MIXED"
if out=$(engine_run "$MIXED"); then fail 'a record that agrees to nothing was accepted'; fi
grep -Fq 'declines one scope and grants another' <<<"$out" ||
  fail 'the engine accepted a contradictory consent record'

WRITABLE=$TMP/consent-writable.state
cp "$CONSENT" "$WRITABLE"
chmod 0666 "$WRITABLE"
if out=$(engine_run "$WRITABLE"); then fail 'a group/world writable consent record was accepted'; fi
grep -Fq 'must not be group/world writable' <<<"$out" ||
  fail 'the engine accepted a record any process could rewrite'

out=$(engine_run "$CONSENT") && fail 'an install with no password hash carried on'
grep -Fq 'password hash file is not readable' <<<"$out" ||
  fail 'the engine did not get past a valid consent record'
! grep -Fq 'telemetry consent record is not' <<<"$out" ||
  fail 'a valid consent record was refused'

echo 'installer telemetry test: PASS'
