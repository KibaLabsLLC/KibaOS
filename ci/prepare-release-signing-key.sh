#!/usr/bin/env bash
# Turn the release signing key secret into a file gpg can import.
#
#   ci/prepare-release-signing-key.sh RAW_KEY_FILE KEY_FILE
#
# RAW_KEY_FILE holds the secret exactly as the environment gave it. The key is
# accepted as an ASCII-armored private key or as its base64 encoding, with a
# leading blank line, CRLF line endings, surrounding quotes or escaped \n
# sequences from a JSON copy, and is written to KEY_FILE as the armored or
# binary key gpg --batch --import expects. A binary key is copied unchanged.
# Nothing is read from the command line and no key material is printed.
set -Eeuo pipefail

(( $# == 2 )) || { echo 'usage: prepare-release-signing-key.sh RAW_KEY_FILE KEY_FILE' >&2; exit 2; }
raw=$1
out=$2

umask 077

# A binary OpenPGP key carries bytes a shell variable cannot hold.
if [ "$(LC_ALL=C tr -d '\0' <"$raw" | wc -c)" != "$(wc -c <"$raw")" ]; then
  cp -- "$raw" "$out"
  chmod 600 "$out"
  exit 0
fi

text=$(<"$raw")
# A UTF-8 byte order mark some editors put before the armor.
text=${text#$'\xef\xbb\xbf'}

# Surrounding whitespace, including a blank first line from a pasted file.
text="${text#"${text%%[![:space:]]*}"}"
text="${text%"${text##*[![:space:]]}"}"

# Matching quotes around the whole value.
if (( ${#text} >= 2 )); then
  first=${text:0:1}
  last=${text: -1}
  if [[ ( $first == '"' && $last == '"' ) || ( $first == "'" && $last == "'" ) ]]; then
    text=${text:1:${#text}-2}
  fi
fi

if [[ $text == *'BEGIN PGP PRIVATE KEY BLOCK'* || $text == *'BEGIN PGP PUBLIC KEY BLOCK'* ]]; then
  # Escaped newlines from a JSON or single-line copy of the armor.
  if [[ $text == *'\n'* ]]; then
    text=${text//$'\\r\\n'/$'\n'}
    text=${text//$'\\n'/$'\n'}
  fi
  # CRLF line endings.
  text=${text//$'\r'/}
  printf '%s\n' "$text" >"$out"
else
  # Base64 of the key, with any wrapping or surrounding whitespace removed. A
  # value that is neither armor nor base64 is passed through for gpg to judge.
  if printf '%s' "$text" | tr -d '[:space:]' | base64 -d >"$out" 2>/dev/null; then
    [ -s "$out" ] || cp -- "$raw" "$out"
  else
    cp -- "$raw" "$out"
  fi
fi
chmod 600 "$out"
