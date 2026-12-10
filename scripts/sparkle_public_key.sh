#!/bin/bash
# Reads the Sparkle EdDSA public key from the file given as $1 (one line of
# base64). Shared by make_app.sh and, later, the release script.
#
#   exit 0  the key is valid, printed on stdout
#   exit 2  the file is missing or holds only whitespace; nothing on stdout
#   exit 1  the file holds something that is not a key, cannot be read, or
#           the path exists but is not a regular file (a directory, say);
#           error on stderr. A missing argument also fails, with usage on
#           stderr.
#
# A valid key is 44 characters: 43 of base64 and one "=" of padding, the
# encoding of a 32-byte Ed25519 public key.
set -uo pipefail

FILE="${1:?usage: sparkle_public_key.sh <key-file>}"

if [ ! -e "$FILE" ]; then
  exit 2
fi
# A directory or other non-file at the path is a misconfiguration, not "no key".
if [ ! -f "$FILE" ]; then
  echo "error: ${FILE} is not a regular file" >&2
  exit 1
fi
# An unreadable file would read as empty below and pass for "no key".
if [ ! -r "$FILE" ]; then
  echo "error: ${FILE} is not readable" >&2
  exit 1
fi

# Drop all whitespace around the content, then insist on a single line.
CONTENT=$(tr -d '\r' < "$FILE" | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' | grep -v '^$' || true)
if [ -z "$CONTENT" ]; then
  exit 2
fi
if [ "$(printf '%s\n' "$CONTENT" | wc -l | tr -d ' ')" != "1" ]; then
  echo "error: ${FILE} must hold exactly one line (the base64 public key)" >&2
  exit 1
fi
if ! [[ "$CONTENT" =~ ^[A-Za-z0-9+/]{43}=$ ]]; then
  echo "error: ${FILE} is not a Sparkle public key (expected 44 characters of base64, got ${#CONTENT})" >&2
  exit 1
fi
printf '%s\n' "$CONTENT"
