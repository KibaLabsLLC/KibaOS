# shellcheck shell=bash
# The KibaOS account, as the installer's own client of it.
#
# KibaOS has an account of its own, the same one as kibaos.com, and until now
# the only way to make or use one was to open https://kibaos.com/account.html
# in a browser. The live image has no browser and no webview - `build-iso.sh`
# ships `cage` and GTK and nothing that renders HTML - so "show the page" is
# not a thing this installer can do. What it can do is the exchange the page
# does, one step earlier, in the same two screens the page shows: an address,
# then a code.
#
#   The address is the identity. One field, because Clerk decides from it
#   whether this is a new account or an existing one, and asking somebody to
#   tell us which they are before we have looked is asking them to know
#   something the service already knows.
#
#   The code is the proof. Six digits, mailed by Clerk, typed here. The
#   installer never sees a password for the account, and there is no password
#   to leak from a live session that is running as root.
#
# Everything here talks to Clerk's Frontend API, which is the same API the
# website's own JavaScript uses:
#
#   POST /v1/client/sign_ins                                  identify
#   POST /v1/client/sign_ins/{id}/prepare_first_factor         send the mail
#   POST /v1/client/sign_ins/{id}/attempt_first_factor         check the code
#   POST /v1/client/sign_ups                                  create the account
#   POST /v1/client/sign_ups/{id}/prepare_verification         send the mail
#   POST /v1/client/sign_ups/{id}/attempt_verification         check the code
#
# The instance is identified by the host in the publishable key and nothing
# else, which is why the key is a constant here rather than a URL: it is the
# public half of the pair the website already ships in
# https://kibaos.com/clerk-config.js, and it decodes to `clerk.kibaos.com`.
# Deriving the host from it means a key rotation is one line here, and that no
# second copy of the host can drift away from it.
#
# Requests are made the way the website makes them: an `Origin` header and the
# `__client` cookie handed back by the first call. There is deliberately no
# `Authorization` header. Clerk refuses a request carrying both - the error is
# `origin_authorization_mutually_exclusive`, "Setting both the 'Origin' and
# 'Authorization' headers is forbidden" - and the alternative to `Origin` is
# the native-application scheme, which passes the client token in
# `Authorization` together with `_is_native=true`. One or the other, never
# both, and the browser one is the one that matches the account page this
# feature is meant to be the same as.
#
# What is kept afterwards, and why it is the session.
#
# A Clerk session token is a signed JWT that lives for about a minute; storing
# one would store something that has expired before the installed system
# finishes its first boot. The durable half of a session is the client the
# session is attached to - the `__client` cookie the API hands back on the
# first call - together with the session id it created. Those two are what the
# record holds, in `/var/lib/kibaos/account.json`, mode 0600, root only. The
# installed system can mint a fresh token from them whenever it needs one, and
# revoking the session on kibaos.com ends it everywhere.
#
# Graceful degradation is the rule, not a fallback bolted on afterwards. There
# may be no network, no `curl`, no route to Clerk, or an instance configured
# for a way of signing in this does not speak. Every one of those ends in a
# sentence on the screen and an install that carries on without an account,
# because a computer that installs fine but is not signed in is a computer
# somebody can use, and an installer that stops for a service is not.
#
# One of those is worth naming here because it is designed in and not a fault:
# Clerk challenges *sign-ups* it thinks are automated with a Cloudflare
# Turnstile check, and it never challenges a sign-in. A challenge is drawn in a
# browser, which this image does not have, so a challenged sign-up cannot be
# finished from the installer however it is written. That is why the address
# comes first and the account only gets made when one does not exist: signing
# in to an account somebody already has always works, and making a new one
# works unless Clerk decides to ask - in which case the answer is the website,
# where the check can be shown.
#
# Nothing here is on the destructive path. The record is read into the engine's
# argument list like any other answer, and an absent or empty record simply
# means no `--account-file`.

#: Where somebody can make or use the same account with a browser on another
#: computer. Said on both front ends, and used as the destination when this
#: machine cannot sign in.
KIBAOS_ACCOUNT_URL=${KIBAOS_ACCOUNT_URL:-https://kibaos.com/account.html}

#: The instance's publishable key. Public by definition: the website serves it
#: to every visitor. The host is decoded from it, never written down twice.
KIBAOS_ACCOUNT_PUBLISHABLE_KEY=${KIBAOS_ACCOUNT_PUBLISHABLE_KEY:-pk_live_Y2xlcmsua2liYW9zLmNvbSQ}

#: The origin sent with every request. Clerk uses it to know which application
#: the call belongs to, and it has to be one the instance allows, so this is
#: the website's own origin: the account page this feature is meant to be the
#: same as already calls the instance from it.
KIBAOS_ACCOUNT_ORIGIN=${KIBAOS_ACCOUNT_ORIGIN:-https://kibaos.com}

#: Overrides, for tests and for an image built against a staging instance.
KIBAOS_ACCOUNT_BASE=${KIBAOS_ACCOUNT_BASE:-}
KIBAOS_ACCOUNT_DIR=${KIBAOS_ACCOUNT_DIR:-${XDG_RUNTIME_DIR:-/run}/kibaos-account}

#: Seconds a single request may take. Long enough for a slow link to Clerk,
#: short enough that a black-holed route does not hold an install screen.
KIBAOS_ACCOUNT_TIMEOUT=${KIBAOS_ACCOUNT_TIMEOUT:-20}

#: `off`, `pending` (a code has been sent) or `signed-in`. Read by the front
#: ends after calling `kibaos_account_status`.
KIBAOS_ACCOUNT_STATE=${KIBAOS_ACCOUNT_STATE:-off}

#: The address, once one has been typed. Also the one the code was sent to.
KIBAOS_ACCOUNT_EMAIL=${KIBAOS_ACCOUNT_EMAIL:-}

#: The last failure, in one plain sentence, for the screen that shows it.
KIBAOS_ACCOUNT_ERROR=

#: The HTTP status of the last request, and the last body. Both are left set
#: rather than returned, because bash returns one small integer and these are
#: a status code and a document.
KA_HTTP_STATUS=0

#: Which exchange is in flight: `sign-in` for an account that already exists,
#: `sign-up` for one being made now. Both are `pending` to the screens.
KIBAOS_ACCOUNT_MODE=${KIBAOS_ACCOUNT_MODE:-}

#: The sign-in or sign-up id the code belongs to.
KIBAOS_ACCOUNT_ATTEMPT=${KIBAOS_ACCOUNT_ATTEMPT:-}

# --------------------------------------------------------------------------
# Small pieces
# --------------------------------------------------------------------------

# One directory, mode 0700, for the cookie jar, the response body and the
# record. /run is a tmpfs and preferred; an unprivileged test or a CI runner
# cannot write there, and the user runtime dir and then a temporary directory
# are the same fallbacks the installer's other secret directories use.
kibaos_account_dir() {
  if [[ -d $KIBAOS_ACCOUNT_DIR && -w $KIBAOS_ACCOUNT_DIR ]]; then
    printf '%s' "$KIBAOS_ACCOUNT_DIR"
    return 0
  fi
  local candidate
  for candidate in "$KIBAOS_ACCOUNT_DIR" \
      "${XDG_RUNTIME_DIR:-/tmp}/kibaos-account" \
      "/tmp/kibaos-account-${EUID:-0}"; do
    if install -d -m 0700 "$candidate" 2>/dev/null; then
      KIBAOS_ACCOUNT_DIR=$candidate
      printf '%s' "$candidate"
      return 0
    fi
  done
  return 1
}

#: The record the engine is handed, and the file the installed system gets.
kibaos_account_record() {
  local dir
  dir=$(kibaos_account_dir) || return 1
  printf '%s/account.json' "$dir"
}

_kibaos_account_jar() {
  local dir
  dir=$(kibaos_account_dir) || return 1
  printf '%s/cookies' "$dir"
}

# The host Clerk is on, decoded from the publishable key.
#
# `pk_live_` and `pk_test_` are followed by base64 of the frontend API host
# with a trailing `$`. Decoding rather than hard-coding it is the whole point
# of putting the key here: there is one value to rotate and no second one to
# forget.
kibaos_account_host() {
  local encoded host
  [[ -n $KIBAOS_ACCOUNT_BASE ]] && { printf '%s' "${KIBAOS_ACCOUNT_BASE%/}"; return 0; }
  encoded=${KIBAOS_ACCOUNT_PUBLISHABLE_KEY#pk_live_}
  encoded=${encoded#pk_test_}
  host=$(printf '%s' "$encoded" | base64 -d 2>/dev/null) || return 1
  host=${host%\$}
  [[ $host =~ ^[A-Za-z0-9.-]+$ ]] || return 1
  printf 'https://%s' "$host"
}

#: Whether this image can try at all. `curl` is what the live image has; a
#: missing one is a sentence on the screen, not a crash.
kibaos_account_available() {
  command -v curl >/dev/null 2>&1 || return 1
  kibaos_account_host >/dev/null 2>&1 || return 1
  return 0
}

kibaos_account_email_valid() {
  [[ $1 =~ ^[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}$ ]]
}

# Six digits, which is what Clerk mails. Written as a rule rather than left to
# the server so a stray letter is refused beside the field it was typed in
# rather than after a round trip.
kibaos_account_code_valid() {
  [[ $1 =~ ^[0-9]{6}$ ]]
}

# One field out of a JSON document.
#
# `path` asks for `response.id` and is answered from that path only, which is
# what makes a wrong answer impossible when a document carries several `status`
# fields: the sign-in's own and the ones nested inside its verifications.
#
# Array elements are addressed by their index, as `supported_first_factors.0.strategy`,
# because the field that decides whether this account can be sent a code at all
# - `supported_first_factors[].strategy` - lives in an array of objects, and an
# `email_address_id` has to be read out of the same element. A reader that
# could not walk an array would work on every document except the one the
# installer needs.
#
# `first` asks for the first `code` anywhere, which is how an error body is
# read: those are `{"errors":[{"code":...,"message":...}]}` and the first one is
# the one worth saying.
#
# Written here rather than with `jq`, which the live image does not carry, and
# rather than with the journal's flat field reader, which cannot tell a nested
# field from a top-level one and would happily read a verification's status as
# the sign-in's.
kibaos_account_json() {
  local want=$1 mode=${2:-first} full=0
  [[ $mode != path ]] || full=1
  awk -v want="$want" -v full="$full" '
    function read_string(i,   c, esc, out) {
      out = ""; esc = 0; i++
      while (i <= N) {
        c = substr(S, i, 1)
        if (esc) { out = out (c == "n" || c == "t" ? " " : c); esc = 0; i++; continue }
        if (c == "\\") { esc = 1; i++; continue }
        if (c == "\"") { STR = out; return i + 1 }
        out = out c; i++
      }
      STR = out; return i
    }
    function skip_string(i,   c, esc) {
      esc = 0; i++
      while (i <= N) {
        c = substr(S, i, 1)
        if (esc) { esc = 0; i++; continue }
        if (c == "\\") { esc = 1; i++; continue }
        if (c == "\"") return i + 1
        i++
      }
      return i
    }
    function hit(pending,   p) {
      if (!full) return pending == want
      p = path "." pending
      sub(/^\./, "", p)
      return p == want
    }
    { S = S $0 "\n" }
    END {
      N = length(S); i = 1; depth = 0; path = ""; pending = ""; have = 0
      kind[0] = "obj"; idx[0] = 0
      while (i <= N) {
        c = substr(S, i, 1)
        if (c == " " || c == "\t" || c == "\n" || c == "\r") { i++; continue }
        if (c == "{") {
          if (have) { path = path "." pending; have = 0 }
          depth++; kind[depth] = "obj"; idx[depth] = 0
          i++; continue
        }
        if (c == "[") {
          if (have) { path = path "." pending; have = 0 }
          depth++; kind[depth] = "arr"; idx[depth] = 0
          # The first element of an array is element zero, and the comma that
          # separates it from the rest is what increments the counter.
          pending = "0"; have = 1
          i++; continue
        }
        if (c == "}" || c == "]") {
          if (depth > 0) {
            if (path != "") sub(/\.[^.]*$/, "", path)
            depth--
          }
          have = 0
          i++; continue
        }
        if (c == ",") {
          if (depth > 0 && kind[depth] == "arr") {
            idx[depth]++
            pending = idx[depth]; have = 1
          } else {
            have = 0
          }
          i++; continue
        }
        if (c == ":") { i++; continue }
        if (c == "\"") {
          i = read_string(i); key = STR
          j = i
          while (j <= N && substr(S, j, 1) ~ /^[ \t\r\n]$/) j++
          if (substr(S, j, 1) == ":") { pending = key; have = 1; i = j + 1; continue }
          if (have) {
            if (hit(pending)) { print key; exit }
            have = 0
          }
          continue
        }
        j = i
        while (j <= N && substr(S, j, 1) !~ /^[ \t\r\n,}\]]$/) j++
        val = substr(S, i, j - i)
        if (have) {
          if (hit(pending)) { print val; exit }
          have = 0
        }
        i = j
      }
    }
  ' <<<"${3-}"
}

# A field of the response object, whichever shape the instance answers in.
#
# Clerk's current Frontend API wraps every reply as `{"response": ...}`. The
# older shape is the object on its own, and which one an instance uses is not
# something this installer can know before it asks. Reading with `response.`
# first and falling back to the bare path costs one parse on the older shape
# and means the exchange does not depend on a version negotiation that is not
# documented as one.
kibaos_account_field() {
  local path=$1 body=$2 value
  value=$(kibaos_account_json "response.$path" path "$body")
  if [[ -z $value ]]; then
    value=$(kibaos_account_json "$path" path "$body")
  fi
  printf '%s' "$value"
}

# The cookie the API handed back, by name.
#
# The jar is in the format curl writes and every browser used to: one line per
# cookie, tab separated, with the name sixth and the value seventh.
_kibaos_account_cookie() {
  local jar=$1 name=$2
  [[ -r $jar ]] || return 0
  awk -F'\t' -v want="$name" '$6 == want { value = $7 } END { if (value != "") print value }' "$jar"
}

# The refusals that deserve a better sentence than the service's own.
#
# A captcha refusal is not a failure of this installer and not something the
# person in front of it did wrong: it is a check drawn in a browser, on a
# machine that has none. Saying so, and saying where the account can be made,
# is the difference between a step that looks broken and a step that has an
# answer.
_kibaos_account_says() {
  local code=$1
  case $code in
    captcha_*)
      KIBAOS_ACCOUNT_ERROR='Making a new account needs a check this installer cannot show. Create the account at kibaos.com, then sign in here.'
      return 0
      ;;
  esac
  return 1
}

# One sentence for a refusal, from the service's own words when it gave any.
_kibaos_account_failure() {
  local fallback=$1 body=$2 message
  message=$(kibaos_account_json long_message first "$body")
  [[ -n $message ]] || message=$(kibaos_account_json message first "$body")
  # A message from the service is shown, because it is more specific than
  # anything this file can say, but it is trimmed to something a screen can
  # hold and never shown with a newline in it.
  message=${message//$'\n'/ }
  if ((${#message} > 200)); then
    message=${message:0:200}
  fi
  if [[ -n $message ]]; then
    KIBAOS_ACCOUNT_ERROR=$message
  else
    KIBAOS_ACCOUNT_ERROR=$fallback
  fi
  return 1
}

# --------------------------------------------------------------------------
# Requests
# --------------------------------------------------------------------------

_kibaos_account_request() {
  local method=$1 path=$2
  shift 2
  local base jar body status=0
  KA_HTTP_STATUS=0
  KIBAOS_ACCOUNT_ERROR=

  if ! kibaos_account_available; then
    KIBAOS_ACCOUNT_ERROR='This image has no way to reach the KibaOS account service.'
    return 1
  fi
  base=$(kibaos_account_host) || {
    KIBAOS_ACCOUNT_ERROR='This installer does not know where the account service is.'
    return 1
  }
  jar=$(_kibaos_account_jar) || {
    KIBAOS_ACCOUNT_ERROR='There is nowhere on this image to keep an account.'
    return 1
  }
  body="$jar.body"
  # One jar for both steps of one attempt: the client the first response
  # creates is the client the code is checked against, so the two have to be
  # the same conversation. A new attempt starts from `kibaos_account_forget`,
  # which removes the jar rather than emptying it.

  local url="${base}${path}"

  # `Origin` and the cookie jar, and no `Authorization` header: Clerk refuses
  # a request that carries both headers (`origin_authorization_mutually_exclusive`).
  # The cookie the instance sets on `/v1/client` is what carries the client
  # through the rest of the exchange, exactly as it does in a browser.
  #
  # `--location` because the API answers a few calls with a 307 that has to be
  # followed, and `--max-redirs` so a misconfigured instance cannot loop this
  # process. `--fail` is deliberately not used: the body of a 4xx is the
  # service explaining itself, and it is worth more than the status code.
  status=$(curl --silent --show-error --location --max-redirs 3 \
      --max-time "$KIBAOS_ACCOUNT_TIMEOUT" \
      --request "$method" \
      --user-agent 'kibaos-installer' \
      --header "Origin: $KIBAOS_ACCOUNT_ORIGIN" \
      --header 'Accept: application/json' \
      --cookie "$jar" --cookie-jar "$jar" \
      --output "$body" --write-out '%{http_code}' \
      "$@" "$url" 2>"$jar.err") || status=000
  KA_HTTP_STATUS=$status
  KA_BODY=
  [[ -r $body ]] && KA_BODY=$(<"$body")

  if [[ $status == 000 ]]; then
    KIBAOS_ACCOUNT_ERROR='The account service could not be reached. Check the network, or sign in at kibaos.com after installation.'
    return 1
  fi
  return 0
}

# --------------------------------------------------------------------------
# The two steps
# --------------------------------------------------------------------------

# Ask for a code. One field, and the service decides whether the account
# already exists: a sign-in first, and a sign-up when Clerk says there is
# nobody at that address yet.
kibaos_account_send_code() {
  local email=$1 sign_in status code attempt address_id i strategy
  KIBAOS_ACCOUNT_ERROR=
  if ! kibaos_account_available; then
    KIBAOS_ACCOUNT_ERROR='This image has no way to reach the KibaOS account service.'
    return 1
  fi
  if ! kibaos_account_email_valid "$email"; then
    KIBAOS_ACCOUNT_ERROR='That does not look like an email address.'
    return 1
  fi

  kibaos_account_forget >/dev/null 2>&1 || true

  # First a client, because everything after this is on it: the sign-in is
  # attached to a client, and the endpoints that need one are the ones that
  # send and check the code. `POST /v1/client` creates it and sets it in the
  # response cookies, which the jar then carries. A browser does this the
  # moment the page loads; this does it the moment somebody types an address.
  if ! _kibaos_account_request POST /v1/client; then
    return 1
  fi
  if [[ $KA_HTTP_STATUS != 2* ]]; then
    _kibaos_account_failure 'The account service refused to start a session. Sign in at kibaos.com after installation.' "$KA_BODY"
    return 1
  fi

  if ! _kibaos_account_request POST /v1/client/sign_ins \
      --data-urlencode "identifier=$email"; then
    return 1
  fi
  status=$KA_HTTP_STATUS

  if [[ $status == 2* ]]; then
    sign_in=$(kibaos_account_field id "$KA_BODY")
    if [[ -z $sign_in ]]; then
      KIBAOS_ACCOUNT_ERROR='The account service answered without an attempt to check. Try again, or sign in at kibaos.com after installation.'
      return 1
    fi
    # Which email address the code is for, taken from the sign-in itself.
    # `prepare_first_factor` takes `email_address_id` for the email strategies
    # and the documented way to get it is to pass back the value from this
    # sign-in's `supported_first_factors` unchanged. It is only meaningful on
    # the element whose strategy is `email_code`, because the same array also
    # lists the password and passkey a person might use instead.
    address_id=
    for i in 0 1 2 3 4 5 6 7 8 9;
    do
      strategy=$(kibaos_account_field "supported_first_factors.$i.strategy" "$KA_BODY")
      [[ -n $strategy ]] || break
      if [[ $strategy == email_code ]]; then
        address_id=$(kibaos_account_field "supported_first_factors.$i.email_address_id" "$KA_BODY")
        break
      fi
    done
    if [[ -z $address_id ]]; then
      # The account exists and this instance does not offer it a code: a
      # password, a passkey or a provider. Said plainly, because the person
      # reading it can go and sign in the way their account actually works.
      KIBAOS_ACCOUNT_ERROR='This account does not sign in with a code. Use the password or passkey it already has at kibaos.com, or sign in there after installation.'
      return 1
    fi
    # The call that actually sends the mail.
    if ! _kibaos_account_request POST \
        "/v1/client/sign_ins/$sign_in/prepare_first_factor" \
        --data-urlencode 'strategy=email_code' \
        --data-urlencode "email_address_id=$address_id"; then
      return 1
    fi
    if [[ $KA_HTTP_STATUS != 2* ]]; then
      _kibaos_account_failure 'This account cannot sign in with a code here. Sign in at kibaos.com after installation.' "$KA_BODY"
      return 1
    fi
    KIBAOS_ACCOUNT_MODE=sign-in
    KIBAOS_ACCOUNT_ATTEMPT=$sign_in
    KIBAOS_ACCOUNT_EMAIL=$email
    KIBAOS_ACCOUNT_STATE=pending
    return 0
  fi

  # Nobody at that address yet. Clerk says so with a code rather than with a
  # status, and that code is the only thing that distinguishes "make this
  # account" from "the password is wrong" - so it is matched exactly and
  # anything else is shown as the failure it is.
  code=$(kibaos_account_json code first "$KA_BODY")
  if [[ $status != 422 || $code != form_identifier_not_found ]]; then
    _kibaos_account_failure 'That address could not be checked. Try again, or sign in at kibaos.com after installation.' "$KA_BODY"
    return 1
  fi

  if ! _kibaos_account_request POST /v1/client/sign_ups \
      --data-urlencode "email_address=$email"; then
    return 1
  fi
  if [[ $KA_HTTP_STATUS != 2* ]]; then
    code=$(kibaos_account_json code first "$KA_BODY")
    _kibaos_account_says "$code" ||
      _kibaos_account_failure 'A new account could not be started for that address. Make one at kibaos.com after installation.' "$KA_BODY"
    return 1
  fi
  attempt=$(kibaos_account_field id "$KA_BODY")
  if [[ -z $attempt ]]; then
    KIBAOS_ACCOUNT_ERROR='A new account could not be started for that address. Make one at kibaos.com after installation.'
    return 1
  fi
  if ! _kibaos_account_request POST \
      "/v1/client/sign_ups/$attempt/prepare_verification" \
      --data-urlencode 'strategy=email_code'; then
    return 1
  fi
  if [[ $KA_HTTP_STATUS != 2* ]]; then
    code=$(kibaos_account_json code first "$KA_BODY")
    _kibaos_account_says "$code" ||
      _kibaos_account_failure 'The code could not be sent. Make the account at kibaos.com after installation.' "$KA_BODY"
    return 1
  fi
  KIBAOS_ACCOUNT_MODE=sign-up
  KIBAOS_ACCOUNT_ATTEMPT=$attempt
  KIBAOS_ACCOUNT_EMAIL=$email
  KIBAOS_ACCOUNT_STATE=pending
  return 0
}

# Check the code, and keep what the session is made of.
kibaos_account_verify_code() {
  local code=$1 path attempt session user jar client
  KIBAOS_ACCOUNT_ERROR=
  kibaos_account_status
  if [[ $KIBAOS_ACCOUNT_STATE == signed-in ]]; then
    return 0
  fi
  if [[ $KIBAOS_ACCOUNT_STATE != pending || -z $KIBAOS_ACCOUNT_ATTEMPT ]]; then
    KIBAOS_ACCOUNT_ERROR='No code has been sent yet. Type an address first.'
    return 1
  fi
  if ! kibaos_account_code_valid "$code"; then
    KIBAOS_ACCOUNT_ERROR='The code is six digits.'
    return 1
  fi

  attempt=$KIBAOS_ACCOUNT_ATTEMPT
  if [[ $KIBAOS_ACCOUNT_MODE == sign-up ]]; then
    path="/v1/client/sign_ups/$attempt/attempt_verification"
  else
    path="/v1/client/sign_ins/$attempt/attempt_first_factor"
  fi
  if ! _kibaos_account_request POST "$path" \
      --data-urlencode 'strategy=email_code' \
      --data-urlencode "code=$code"; then
    return 1
  fi
  if [[ $KA_HTTP_STATUS != 2* ]]; then
    local failure
    failure=$(kibaos_account_json code first "$KA_BODY")
    case $failure in
      form_code_incorrect|verification_failed|form_param_format_invalid)
        KIBAOS_ACCOUNT_ERROR='That code is not right, or it has expired. Type it again, or go back and ask for a new one.' ;;
      *)
        _kibaos_account_failure 'That code was not accepted. Type it again, or go back and ask for a new one.' "$KA_BODY" ;;
    esac
    return 1
  fi

  # The session is created with the verification, and its id is on the object
  # that was just verified.
  #
  # The user id is not on that object in the current API: a sign-up carries
  # `created_user_id` and a sign-in carries nothing, because the only place a
  # completed sign-in names its user is the session it just created - which is
  # in the `client` half of the reply. Both are tried, and the record is still
  # written when neither is there, because the session id and the client are
  # what a session is and a name for the user is a convenience on top.
  session=$(kibaos_account_field created_session_id "$KA_BODY")
  if [[ -z $session ]]; then
    KIBAOS_ACCOUNT_ERROR='The code was accepted but no session came back. Sign in at kibaos.com after installation.'
    return 1
  fi
  user=$(kibaos_account_field user_id "$KA_BODY")
  [[ -n $user ]] || user=$(kibaos_account_field created_user_id "$KA_BODY")
  [[ -n $user ]] || user=$(kibaos_account_json client.sessions.0.user.id path "$KA_BODY")

  jar=$(_kibaos_account_jar) || {
    KIBAOS_ACCOUNT_ERROR='There is nowhere on this image to keep the session.'
    return 1
  }
  client=$(_kibaos_account_cookie "$jar" __client)

  kibaos_account_record_write "$KIBAOS_ACCOUNT_EMAIL" "$user" "$session" "$client" || {
    KIBAOS_ACCOUNT_ERROR='The session could not be written down. Sign in at kibaos.com after installation.'
    return 1
  }
  KIBAOS_ACCOUNT_STATE=signed-in
  KIBAOS_ACCOUNT_MODE=
  KIBAOS_ACCOUNT_ATTEMPT=
  return 0
}

# The record.
#
# Written whole, with `umask 077` before the redirection rather than a chmod
# afterwards, so there is no moment when the file exists and is readable by
# anything else. Owner root, in a directory that is already 0700.
#
# The engine validates this same shape again before copying it into the
# installed system, so a record this function did not write is refused there
# rather than installed.
kibaos_account_record_write() {
  local email=$1 user=$2 session=$3 client=$4 file
  file=$(kibaos_account_record) || return 1
  kibaos_account_email_valid "$email" || return 1
  # Anything that is not a plain identifier is dropped rather than escaped.
  # A session this installer cannot name is not a session it can keep.
  [[ $user =~ ^[A-Za-z0-9._-]*$ ]] || user=
  [[ $session =~ ^[A-Za-z0-9._-]*$ ]] || session=
  [[ $client =~ ^[A-Za-z0-9._~+/=-]*$ ]] || client=
  (
    umask 077
    printf '{"service":"kibaos","email":"%s","user_id":"%s","session_id":"%s","client":"%s","issued_at":"%s"}\n' \
      "$email" "$user" "$session" "$client" "$(date -u +%Y-%m-%dT%H:%M:%SZ)" >"$file"
    chmod 0600 "$file"
  ) || return 1
  return 0
}

# Where things stand, from the record rather than from memory, so a screen
# redrawn after a restart of either front end says the same thing.
kibaos_account_status() {
  local file email
  KIBAOS_ACCOUNT_ERROR=
  file=$(kibaos_account_record) || file=
  if [[ -n $file && -r $file ]]; then
    email=$(kibaos_account_json email first "$(<"$file")")
    if kibaos_account_email_valid "$email"; then
      KIBAOS_ACCOUNT_EMAIL=$email
      KIBAOS_ACCOUNT_STATE=signed-in
      return 0
    fi
  fi
  if [[ $KIBAOS_ACCOUNT_STATE == pending ]]; then
    return 0
  fi
  KIBAOS_ACCOUNT_STATE=off
  return 0
}

kibaos_account_signed_in() {
  kibaos_account_status
  [[ $KIBAOS_ACCOUNT_STATE == signed-in ]]
}

# The AccountsService entry for the installed user, with the account's address
# in it.
#
# AccountsService is the account provider the system already has: the login
# screen reads these files for a person's real name and picture, Settings reads
# the same accounts over D-Bus, and anything else that shows "who is this" asks
# it rather than learning a new interface. Putting the KibaOS address in the
# `Email` property therefore makes the account visible everywhere an account is
# shown, with no second interface to learn and no reader of the record - which
# stays root-only and unreadable, because it is the credential and this is not.
#
# What it says is the address, and only the address: AccountsService has one
# such field, so "signed in" is "this property is set" and the user id and the
# date the session was recorded stay in the record.
#
# The format is the one AccountsService writes, an INI file with a `[User]`
# section, and an existing file is edited rather than replaced so a real name or
# an avatar path the desktop has stored survives the install.
kibaos_account_accounts_service_entry() {
  local email=$1 existing=${2-}
  printf '%s' "$existing" | awk -v email="$email" '
    BEGIN { in_user = 0; written = 0; seen_user = 0 }
    /^\[/ {
      # Leaving the section: make sure it carries the line before it ends.
      if (in_user && !written) { print "Email=" email; written = 1 }
      in_user = ($0 == "[User]")
      if (in_user) seen_user = 1
      print
      next
    }
    in_user && /^Email=/ { print "Email=" email; written = 1; next }
    { print }
    END {
      if (in_user && !written) { print "Email=" email; written = 1 }
      if (!seen_user) { print "[User]"; print "Email=" email }
    }
  '
}

# Undo, and mean it: the record goes, the jar goes, and nothing is left for the
# engine to copy.
kibaos_account_forget() {
  local file
  file=$(kibaos_account_record) || file=
  [[ -z $file ]] || rm -f -- "$file"
  local jar
  jar=$(_kibaos_account_jar) || jar=
  [[ -z $jar ]] || rm -f -- "$jar" "$jar.body" "$jar.err"
  KIBAOS_ACCOUNT_STATE=off
  KIBAOS_ACCOUNT_MODE=
  KIBAOS_ACCOUNT_ATTEMPT=
  KIBAOS_ACCOUNT_EMAIL=
  KIBAOS_ACCOUNT_ERROR=
  return 0
}
