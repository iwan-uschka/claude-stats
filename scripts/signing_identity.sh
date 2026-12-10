#!/bin/bash
# Prints the SHA-1 hash of the code-signing certificate named by
# CLAUDE_STATS_SIGN_IDENTITY (default "Claude Stats Signing") in the login
# keychain. Exit 0 with the hash on stdout when usable, exit 1 with nothing on
# stdout when missing.
#
# `security find-identity` runs WITHOUT -v: a self-signed certificate is never
# trusted, so -v would hide it. Instead this accepts a certificate that lists
# no status or only CSSMERR_TP_NOT_TRUSTED, and rejects any other status, so an
# expired certificate (CSSMERR_TP_CERT_EXPIRED) counts as missing. The hash is
# printed instead of the name so an expired certificate of the same name left
# in the keychain cannot make `codesign --sign` ambiguous.
set -uo pipefail

IDENTITY="${CLAUDE_STATS_SIGN_IDENTITY:-Claude Stats Signing}"
KEYCHAIN="${CLAUDE_STATS_KEYCHAIN:-$HOME/Library/Keychains/login.keychain-db}"

if ! LISTING=$(security find-identity -p codesigning "$KEYCHAIN" 2>/dev/null); then
  echo "signing_identity: 'security find-identity' failed for ${KEYCHAIN}" >&2
  exit 1
fi

# e.g.  1) 0123...ABCD "Claude Stats Signing" (CSSMERR_TP_NOT_TRUSTED)
LINE_PATTERN='^[[:space:]]*[0-9]+\) ([0-9A-Fa-f]{40}) "(.*)"( \(([A-Za-z0-9_]+)\))?[[:space:]]*$'

while IFS= read -r line; do
  [[ "$line" =~ $LINE_PATTERN ]] || continue
  hash="${BASH_REMATCH[1]}"
  name="${BASH_REMATCH[2]}"
  status="${BASH_REMATCH[4]}"
  [[ "$name" == "$IDENTITY" ]] || continue
  if [[ -z "$status" || "$status" == "CSSMERR_TP_NOT_TRUSTED" ]]; then
    echo "$hash"
    exit 0
  fi
done <<< "$LISTING"

exit 1
