#!/usr/bin/env bash
# open.sh <folder of downloaded e2e-usage-* artifacts> <out folder>
#
#   gh run download <run id> -p 'e2e-usage-*' -D <folder>
#   open.sh <folder> <out folder>
#
# Decrypts and unpacks every runner's lists (seal.sh) into
# <out folder>/<leg>/used-*.json; a later attempt's replace an earlier one's.
# The private key is not in any repo: E2E_USAGE_KEY, else
# ~/.config/ww-e2e-usage/recording.key. Keep the out folder out of this repo too.
set -uo pipefail
[ $# -eq 2 ] || {
  echo "usage: open.sh <artifacts folder> <out folder>" >&2
  exit 2
}
key=${E2E_USAGE_KEY:-$HOME/.config/ww-e2e-usage/recording.key}
[ -f "$key" ] || {
  echo "no private key at $key" >&2
  exit 1
}
mkdir -p "$2" || exit 1

opened=0 failed=0
while IFS= read -r sealed; do
  if openssl cms -decrypt -inform DER -binary -inkey "$key" -in "$sealed" | tar -xzf - -C "$2"; then
    opened=$((opened + 1))
  else
    echo "cannot open $sealed" >&2
    failed=$((failed + 1))
  fi
done < <(find "$1" -type f -name '*.cms' | sort -V)

echo "Opened $opened, failed $failed, into $2"
[ "$opened" -gt 0 ] && [ "$failed" -eq 0 ]
