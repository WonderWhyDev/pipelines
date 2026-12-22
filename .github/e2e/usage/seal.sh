#!/usr/bin/env bash
# seal.sh <results folder> <out file> [certificate]
#
# Packs each leg's used-*.json (run_units.sh) and encrypts the pack to the
# certificate, recording.crt beside this script. The pipelines repo is public,
# so anyone signed in to GitHub can download its artifacts, and these lists name
# the private wonderWhy code: they leave a runner only this way. open.sh opens
# them on the Mac that holds the key.
#
# Nothing to pack or a failure is one warning and no out file. Always exits 0: a
# recording never changes the run's result.
set -u
dir=$1 out=$2 cert=${3:-$(dirname "$0")/recording.crt}

none() {
  echo "::warning::nothing recorded is uploaded: $1"
  exit 0
}

rm -f "$out"
[ -f "$cert" ] || none "the certificate is missing"
files=()
while IFS= read -r file; do files+=("$file"); done \
  < <(cd "$dir" 2>/dev/null && find . -mindepth 2 -maxdepth 2 -name 'used-*.json' | sort)
[ "${#files[@]}" -gt 0 ] || none "no leg has a used-*.json"
tmp=$(mktemp -d) || none "no temporary folder"
trap 'rm -rf "$tmp"' EXIT
tar -czf "$tmp/used.tar.gz" -C "$dir" "${files[@]}" || none "packing failed"
openssl cms -encrypt -aes256 -binary -outform DER \
  -in "$tmp/used.tar.gz" -out "$tmp/sealed" "$cert" || none "encryption failed"
mv "$tmp/sealed" "$out" || none "the encrypted file could not be moved into place"
echo "Encrypted ${#files[@]} result files."
