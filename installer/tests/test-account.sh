#!/usr/bin/env bash
# The KibaOS account: the exchange, the record, and what the engine is handed.
#
# The exchange runs against a stub of Clerk's Frontend API rather than against
# Clerk, because a test that needs an inbox and a live instance is a test that
# runs on nobody's machine. What the stub is written from is the published
# shape of the same calls the website's own JavaScript makes - the endpoint
# list, the `{response, client}` envelope, `supported_first_factors[]` carrying
# the `email_address_id` that `prepare_first_factor` takes back, and the rule
# that a request may carry `Origin` or `Authorization` but never both. The
# stub enforces the ones that fail silently in the wrong direction, so a
# change that breaks them fails here instead of in front of somebody typing
# their address into an installer.
set -Eeuo pipefail

ROOT=$(cd -- "$(dirname -- "$0")/../.." && pwd -P)
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

fail() { echo "test-account: $*" >&2; exit 1; }
check() { [[ $2 == "$3" ]] || fail "$1: expected '$3', got '$2'"; }
contains() { [[ $1 == *"$2"* ]] || fail "$3: '$2' is not in '$1'"; }

export KIBAOS_ACCOUNT_DIR="$TMP/account"
# shellcheck source=../lib/kibaos-account.sh
. "$ROOT/installer/lib/kibaos-account.sh"

# --- the rules beside the fields -------------------------------------------
kibaos_account_email_valid alex@example.com || fail 'a plain address was refused'
kibaos_account_email_valid alex+list@mail.example.co.uk || fail 'a plus and a two-part suffix were refused'
! kibaos_account_email_valid 'alex' || fail 'an address with no domain was accepted'
! kibaos_account_email_valid 'alex@example' || fail 'an address with no suffix was accepted'
! kibaos_account_email_valid 'a lex@example.com' || fail 'an address with a space was accepted'
kibaos_account_code_valid 123456 || fail 'a six-digit code was refused'
! kibaos_account_code_valid 12345 || fail 'a five-digit code was accepted'
! kibaos_account_code_valid 1234567 || fail 'a seven-digit code was accepted'
! kibaos_account_code_valid 12345a || fail 'a code with a letter was accepted'

# --- reading the service's answers -----------------------------------------
#
# The document below is the shape the API documents: a `status` inside the
# verification and a `status` on the sign-in itself, an array of supported
# first factors where only one of them is the email code, and a completed
# session on the client. Reading the wrong `status` would report a finished
# sign-in as unfinished; reading the wrong array element would ask for a code
# on an account that signs in with a password.
BODY='{"response":{"object":"sign_in_attempt","id":"si_1","status":"complete","created_session_id":"sess_1","first_factor_verification":{"status":"verified","attempts":1},"supported_first_factors":[{"strategy":"password"},{"strategy":"email_code","email_address_id":"idna_1"}],"supported_identifiers":["email_address"]},"client":{"object":"client","id":"client_abc","sessions":[{"id":"sess_1","object":"session","status":"active","user":{"id":"user_1","object":"user"}}]}}'
check 'a nested object by path' "$(kibaos_account_json response.id path "$BODY")" si_1
check 'the outer status, not the verification status' \
  "$(kibaos_account_json response.status path "$BODY")" complete
check 'a session id by path' "$(kibaos_account_json response.created_session_id path "$BODY")" sess_1
check 'the client id' "$(kibaos_account_json client.id path "$BODY")" client_abc
check 'an element of an array of objects' \
  "$(kibaos_account_json 'response.supported_first_factors.1.strategy' path "$BODY")" email_code
check 'the email address id beside it' \
  "$(kibaos_account_json 'response.supported_first_factors.1.email_address_id' path "$BODY")" idna_1
check 'the first element is element zero' \
  "$(kibaos_account_json 'response.supported_first_factors.0.strategy' path "$BODY")" password
check 'an index past the end of an array' \
  "$(kibaos_account_json 'response.supported_first_factors.9.strategy' path "$BODY")" ''
check 'a nested field through an array of objects' \
  "$(kibaos_account_json client.sessions.0.user.id path "$BODY")" user_1
check 'first match anywhere' "$(kibaos_account_json created_session_id first "$BODY")" sess_1
check 'a missing field' "$(kibaos_account_json response.nothing path "$BODY")" ''

ERR='{"errors":[{"code":"form_identifier_not_found","message":"Couldn'"'"'t find your account.","long_message":"Couldn'"'"'t find your account. Try another.","meta":{}}],"clerk_trace_id":"t"}'
check 'the first error code' "$(kibaos_account_json code first "$ERR")" form_identifier_not_found
check 'an error inside an array' "$(kibaos_account_json errors.0.message path "$ERR")" "Couldn't find your account."
check 'the long message' "$(kibaos_account_json long_message first "$ERR")" "Couldn't find your account. Try another."
check 'no path in an error body' "$(kibaos_account_json response.id path "$ERR")" ''

# The current API wraps every reply; the older one does not. Which an instance
# answers in is not knowable before it is asked, so both are read.
check 'a field in the current envelope' \
  "$(kibaos_account_field created_session_id "$BODY")" sess_1
check 'the same field without the envelope' \
  "$(kibaos_account_field created_session_id '{"id":"si_9","status":"complete","created_session_id":"sess_9"}')" \
  sess_9
check 'a field that is in neither' \
  "$(kibaos_account_field nothing '{"id":"si_9"}')" ''

# --- what the rest of the system is told -----------------------------------
#
# The address goes into AccountsService, the account provider the login screen
# and Settings already read, so nothing has to learn a second interface and the
# record stays root-only. These are the four shapes of that file an install can
# meet: none yet, one the desktop wrote, one that already names an address, and
# one belonging to another section.
check 'an entry for a machine with no account file' \
  "$(kibaos_account_accounts_service_entry alex@example.com)" \
  "$(printf '[User]\nEmail=alex@example.com')"
check 'an existing entry keeps what the desktop stored' \
  "$(kibaos_account_accounts_service_entry alex@example.com "$(printf '[User]\nSession=chromiumos-ash')")" \
  "$(printf '[User]\nSession=chromiumos-ash\nEmail=alex@example.com')"
check 'an address already there is replaced, not repeated' \
  "$(kibaos_account_accounts_service_entry alex@example.com "$(printf '[User]\nEmail=old@example.com\nRealName=Alex')")" \
  "$(printf '[User]\nEmail=alex@example.com\nRealName=Alex')"
check 'a file with only another section gains a user section' \
  "$(kibaos_account_accounts_service_entry alex@example.com "$(printf '[Other]\nX=1')")" \
  "$(printf '[Other]\nX=1\n[User]\nEmail=alex@example.com')"

# ... and that the engine actually writes it, for the user it just created.
grep -Fq 'kibaos_account_accounts_service_entry' "$ROOT/installer/bin/kibaos-install" ||
  fail 'the engine never calls the AccountsService entry writer'
grep -Fq '/var/lib/AccountsService/users/$USERNAME' "$ROOT/installer/bin/kibaos-install" ||
  fail 'the engine does not name the installed user in AccountsService'
# The file has to be readable by the login screen, which runs as its own user
# and reads it directly. 0600 would make the address the engine wrote invisible
# to the one place it exists to be seen.
grep -Fq 'write_target_file "$accounts_service_file" 0644' "$ROOT/installer/bin/kibaos-install" ||
  fail 'the AccountsService entry is written where the login screen cannot read it'

# --- a stub of the service ---------------------------------------------------
#
# It insists on the rules the real instance enforces: an origin on every
# request, no `Authorization` beside it, a client created before anything is
# done on it, and the `email_address_id` from `supported_first_factors` passed
# back to `prepare_first_factor`.
cat >"$TMP/stub.py" <<'PY'
import json
import sys
from urllib.parse import parse_qs, unquote_plus

from http.server import BaseHTTPRequestHandler, HTTPServer

PORT_FILE = sys.argv[1]
#: Set once the socket is bound, so the origin the stub accepts is the origin
#: the test can compute from the same port.
EXPECTED_ORIGIN = ''

KNOWN = {"alex@example.com": {"sign_in": "si_1", "user": "user_1", "session": "sess_1",
                              "address_id": "idna_1", "code": "123456"}}
NEW = {"new@example.com": {"sign_up": "su_1", "user": "user_2", "session": "sess_2",
                           "code": "654321"}}


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def _send(self, status, payload, cookie=None):
        body = json.dumps(payload).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        if cookie:
            self.send_header("Set-Cookie", cookie)
        self.end_headers()
        self.wfile.write(body)

    def _error(self, status, code, message, long_message=None):
        return self._send(status, {"errors": [{
            "code": code,
            "message": message,
            "long_message": long_message or message,
        }]})

    def do_POST(self):
        length = int(self.headers.get("Content-Length") or 0)
        raw = self.rfile.read(length).decode()
        form = {k: unquote_plus(v[0]) for k, v in parse_qs(raw, keep_blank_values=True).items()}
        path = self.path.split("?")[0]

        # The order the real instance refuses them in, because the point of
        # this rule is that both headers together are never valid.
        if self.headers.get("Authorization"):
            return self._error(400, "origin_authorization_mutually_exclusive",
                               "Setting both the 'Origin' and 'Authorization' headers is forbidden")
        if self.headers.get("Origin") != EXPECTED_ORIGIN:
            return self._error(400, "origin_invalid", "Origin is missing or not allowed")

        if path == "/v1/client":
            return self._send(200, {
                "sign_out_url": "https://example.test/sign-out",
                "response": {"object": "client", "id": "client_abc", "sessions": []},
            }, cookie="__client=client_abc; Path=/; HttpOnly; SameSite=Lax")

        if path == "/v1/client/sign_ins":
            identifier = form.get("identifier", "")
            if identifier in KNOWN:
                known = KNOWN[identifier]
                return self._send(200, {
                    "response": {
                        "object": "sign_in_attempt", "id": known["sign_in"],
                        "status": "needs_first_factor",
                        "supported_identifiers": ["email_address"],
                        "supported_first_factors": [
                            {"strategy": "password"},
                            {"strategy": "email_code", "email_address_id": known["address_id"]},
                        ],
                        "first_factor_verification": {"status": "unverified"},
                    },
                    "client": {"object": "client", "id": "client_abc", "sessions": []},
                })
            return self._error(422, "form_identifier_not_found",
                               "Couldn't find your account.",
                               "Couldn't find your account. Sign up instead.")

        if path == "/v1/client/sign_ins/si_1/prepare_first_factor":
            if form.get("strategy") != "email_code":
                return self._error(422, "form_param_missing", "strategy is required")
            if form.get("email_address_id") != KNOWN["alex@example.com"]["address_id"]:
                # The documented rule: pass the id from supported_first_factors
                # back unchanged. Sending the address itself does not work.
                return self._error(422, "form_param_missing",
                                   "email_address_id is required")
            return self._send(200, {"response": {"id": "si_1", "status": "needs_first_factor"},
                                    "client": {"id": "client_abc", "sessions": []}})

        if path == "/v1/client/sign_ins/si_1/attempt_first_factor":
            known = KNOWN["alex@example.com"]
            if form.get("strategy") != "email_code" or form.get("code") != known["code"]:
                return self._error(422, "form_code_incorrect",
                                   "Incorrect code.",
                                   "Incorrect code. The code has expired.")
            # No `user_id` on the sign-in: the current API does not carry one,
            # and the only place the completed sign-in names its user is the
            # session it just created.
            return self._send(200, {
                "response": {
                    "object": "sign_in_attempt", "id": "si_1", "status": "complete",
                    "created_session_id": known["session"],
                    "first_factor_verification": {"status": "verified"},
                },
                "client": {
                    "object": "client", "id": "client_abc",
                    "sessions": [{
                        "id": known["session"], "object": "session", "status": "active",
                        "user": {"id": known["user"], "object": "user"},
                    }],
                },
            })

        if path == "/v1/client/sign_ups":
            identifier = form.get("email_address", "")
            if identifier == "challenged@example.com":
                # Sign-ups may be challenged, and a challenge needs a browser.
                return self._error(422, "captcha_invalid",
                                   "CAPTCHA check failed. Please try again.")
            if identifier not in NEW:
                return self._error(422, "form_param_format_invalid", "That is not an address.")
            return self._send(200, {
                "response": {"object": "sign_up_attempt", "id": NEW[identifier]["sign_up"],
                             "status": "missing_requirements", "email_address": identifier,
                             "missing_fields": ["email_address"], "verifications": {}},
                "client": {"object": "client", "id": "client_abc", "sessions": []},
            })

        if path == "/v1/client/sign_ups/su_1/prepare_verification":
            if form.get("strategy") != "email_code":
                return self._error(422, "form_param_missing", "strategy is required")
            return self._send(200, {"response": {"id": "su_1", "status": "missing_requirements"},
                                    "client": {"id": "client_abc", "sessions": []}})

        if path == "/v1/client/sign_ups/su_1/attempt_verification":
            known = NEW["new@example.com"]
            if form.get("code") != known["code"]:
                return self._error(422, "form_code_incorrect", "Incorrect code.")
            return self._send(200, {
                "response": {"object": "sign_up_attempt", "id": "su_1", "status": "complete",
                             "created_session_id": known["session"],
                             "created_user_id": known["user"]},
                "client": {"object": "client", "id": "client_abc", "sessions": []},
            })

        return self._error(404, "not_found", "no such endpoint: " + path)


server = HTTPServer(("127.0.0.1", 0), Handler)
EXPECTED_ORIGIN = f"http://127.0.0.1:{server.server_port}"
with open(PORT_FILE, "w", encoding="utf-8") as handle:
    handle.write(str(server.server_port))
server.serve_forever()
PY

command -v python3 >/dev/null 2>&1 || {
  echo 'test-account: python3 is required for the stub service' >&2
  exit 1
}
python3 "$TMP/stub.py" "$TMP/port" &
STUB=$!
trap 'kill "$STUB" 2>/dev/null || true; rm -rf "$TMP"' EXIT
for _ in $(seq 1 100); do
  [[ -s $TMP/port ]] && break
  sleep 0.05
done
[[ -s $TMP/port ]] || fail 'the stub service did not start'
PORT=$(<"$TMP/port")

export KIBAOS_ACCOUNT_BASE="http://127.0.0.1:$PORT"
export KIBAOS_ACCOUNT_ORIGIN="http://127.0.0.1:$PORT"
export KIBAOS_ACCOUNT_TIMEOUT=10

kibaos_account_available || fail 'the account client is not available with a base set'

# --- an account that exists: sign in ---------------------------------------
kibaos_account_send_code alex@example.com || fail "sending a code failed: $KIBAOS_ACCOUNT_ERROR"
check 'state after sending' "$KIBAOS_ACCOUNT_STATE" pending
check 'the exchange for a known address' "$KIBAOS_ACCOUNT_MODE" sign-in
[[ ! -e $KIBAOS_ACCOUNT_DIR/account.json ]] || fail 'a record was written before the code was checked'

# A wrong code is refused, says so, and leaves the attempt in place so the
# right one can be typed without starting again.
if kibaos_account_verify_code 000000; then
  fail 'a wrong code was accepted'
fi
contains "$KIBAOS_ACCOUNT_ERROR" 'not right' 'a wrong code does not say what happened'
check 'state after a wrong code' "$KIBAOS_ACCOUNT_STATE" pending
[[ ! -e $KIBAOS_ACCOUNT_DIR/account.json ]] || fail 'a wrong code wrote a record'

kibaos_account_verify_code 123456 || fail "the right code was refused: $KIBAOS_ACCOUNT_ERROR"
check 'state after the code' "$KIBAOS_ACCOUNT_STATE" signed-in
check 'the address' "$KIBAOS_ACCOUNT_EMAIL" alex@example.com
RECORD=$(kibaos_account_record)
[[ -r $RECORD ]] || fail 'no record was written'
check 'the record is root-only' "$(stat -c '%a' "$RECORD")" 600
contains "$(<"$RECORD")" '"session_id":"sess_1"' 'the session id is not in the record'
contains "$(<"$RECORD")" '"user_id":"user_1"' \
  'the user of a completed sign-in was not taken from its session'
contains "$(<"$RECORD")" '"client":"client_abc"' 'the client the session belongs to is not in the record'
contains "$(<"$RECORD")" '"email":"alex@example.com"' 'the address is not in the record'
kibaos_account_signed_in || fail 'a written record does not count as signed in'

# --- and out again ----------------------------------------------------------
kibaos_account_forget
[[ ! -e $RECORD ]] || fail 'forgetting left the record behind'
kibaos_account_signed_in && fail 'forgetting left a signed-in state'
kibaos_account_status
check 'state after forgetting' "$KIBAOS_ACCOUNT_STATE" off

# --- an address with no account yet: sign up -------------------------------
kibaos_account_send_code new@example.com || fail "starting an account failed: $KIBAOS_ACCOUNT_ERROR"
check 'the exchange for an unknown address' "$KIBAOS_ACCOUNT_MODE" sign-up
check 'state after starting an account' "$KIBAOS_ACCOUNT_STATE" pending
kibaos_account_verify_code 654321 || fail "the new account's code was refused: $KIBAOS_ACCOUNT_ERROR"
check 'state after the new account' "$KIBAOS_ACCOUNT_STATE" signed-in
contains "$(<"$RECORD")" '"session_id":"sess_2"' 'the new session id is not in the record'
contains "$(<"$RECORD")" '"user_id":"user_2"' 'the new user id is not in the record'

# --- an account Clerk wants a challenge for -------------------------------
#
# The one refusal with an answer this installer cannot give, and therefore the
# one that has to name where it can be given.
if kibaos_account_send_code challenged@example.com; then
  fail 'a challenged sign-up was accepted'
fi
contains "$KIBAOS_ACCOUNT_ERROR" 'kibaos.com' 'a captcha refusal does not point at the website'
contains "$KIBAOS_ACCOUNT_ERROR" 'check' 'a captcha refusal does not say what is needed'

# --- the same exchange with the service unreachable ------------------------
#
# The one case that has to be a sentence rather than a stack trace, because it
# is the case a machine with no network is in.
KIBAOS_ACCOUNT_BASE=http://127.0.0.1:9
export KIBAOS_ACCOUNT_BASE
if kibaos_account_send_code alex@example.com; then
  fail 'an unreachable service accepted an address'
fi
contains "$KIBAOS_ACCOUNT_ERROR" 'could not be reached' 'an unreachable service says nothing useful'
KIBAOS_ACCOUNT_BASE="http://127.0.0.1:$PORT"
export KIBAOS_ACCOUNT_BASE

# --- and what the engine is handed ----------------------------------------
kibaos_account_forget
kibaos_account_send_code alex@example.com >/dev/null || fail 'could not prepare a record for the engine'
kibaos_account_verify_code 123456 >/dev/null || fail 'could not finish a record for the engine'

# `build_engine_args` is the text installer's, and the graphical installer
# reaches it through the bridge, so this one check covers both front ends.
install -d "$TMP/bundle"
export KIBAOS_INSTALLER_TUI_LIB=1
export KIBAOS_BUNDLE_DIR="$TMP/bundle"
export KIBAOS_REPO_FINGERPRINT_FILE="$TMP/no-fingerprint"
ARGS=$(
  # shellcheck source=../bin/kibaos-installer-tui
  . "$ROOT/installer/bin/kibaos-installer-tui"
  build_engine_args
  printf '%s\n' "${ENGINE_ARGS[@]}"
)
contains "$ARGS" '--account-file' 'the engine is not told about a signed-in account'
contains "$ARGS" "$(kibaos_account_record)" 'the engine is handed the wrong record path'

# Signed out, nothing is handed over: an install with no account is the
# default rather than an account with an empty address.
kibaos_account_forget
ARGS=$(
  . "$ROOT/installer/bin/kibaos-installer-tui"
  build_engine_args
  printf '%s\n' "${ENGINE_ARGS[@]}"
)
[[ $ARGS != *'--account-file'* ]] || fail 'the engine is told about an account after forgetting it'

# --- and that the engine parses the flag it is given -----------------------
grep -Eq '^[[:space:]]*(--account-file\))' "$ROOT/installer/bin/kibaos-install" ||
  fail 'kibaos-install does not parse --account-file'

# --- and that the engine refuses a record it did not write -----------------
#
# The record becomes a file with a session in it on the installed system, so
# the engine checks the shape itself rather than trusting the caller. These
# three run the way the engine always sees them: before anything is mounted,
# and before a disk is touched.
install -d "$TMP/engine"
printf '%s\n' '$6$rounds=5000$salt$hash' >"$TMP/engine/hash"
chmod 600 "$TMP/engine/hash"
engine_run() {
  KIBAOS_BUNDLE_DIR="$TMP/engine/no-bundle" \
  KIBAOS_REPO_FINGERPRINT_FILE="$TMP/engine/no-fingerprint" \
    bash "$ROOT/installer/bin/kibaos-install" \
      --target /dev/null --username alex \
      --password-hash-file "$TMP/engine/hash" "$@" 2>&1
}
printf '%s\n' 'not a record' >"$TMP/engine/bad"
chmod 600 "$TMP/engine/bad"
OUT=$(engine_run --account-file "$TMP/engine/bad") || true
contains "$OUT" 'account record' 'the engine accepted a file that is not a record'

# Two records, which is how a flat reader is talked into reading the first one
# and installing a second.
printf '%s\n%s\n' '{"service":"kibaos","email":"a@b.co"}' '{"service":"kibaos"}' >"$TMP/engine/two"
chmod 600 "$TMP/engine/two"
OUT=$(engine_run --account-file "$TMP/engine/two") || true
contains "$OUT" 'account record' 'the engine accepted two records on two lines'

printf '%s\n' '{"service":"kibaos","email":"a@b.co"}' >"$TMP/engine/loose"
chmod 644 "$TMP/engine/loose"
OUT=$(engine_run --account-file "$TMP/engine/loose") || true
contains "$OUT" 'group/world accessible' 'the engine read a record anybody could change'

# The record this library writes is one the engine takes, which is the pair
# that has to agree: a writer and a reader that disagree install nothing.
kibaos_account_send_code alex@example.com >/dev/null 2>&1 || fail 'could not prepare a record to validate'
kibaos_account_verify_code 123456 >/dev/null 2>&1 || fail 'could not finish a record to validate'
OUT=$(engine_run --account-file "$(kibaos_account_record)") || true
[[ $OUT != *'account record'* ]] || fail "the engine refused the record this library writes: $OUT"

echo 'installer account test: PASS'
