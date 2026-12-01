#!/bin/bash
# fetch_model.sh NAME: download a model from the mirror into /lab/models, but only if its
# SHA-256 matches the one pinned in /lab/models.lock. Nothing is left behind on failure.
set -euo pipefail
name=$1 lock=/lab/models.lock dest=/lab/models
case $name in */*|.*|"") echo "fetch_model: bad name '$name'" >&2; exit 1 ;; esac
want=$(awk -v n="$name" '$1 == n {print $2}' "$lock")
[ -n "$want" ] || { echo "fetch_model: $name is not pinned in $lock" >&2; exit 1; }
tmp=$(mktemp "$dest/.fetch.XXXXXX")
trap 'rm -f "$tmp"' EXIT
curl -fsS --max-time 60 -o "$tmp" "http://127.0.0.1:8088/$name" || { echo "fetch_model: download failed" >&2; exit 1; }
got=$(sha256sum "$tmp" | cut -d' ' -f1)
[ "$got" = "$want" ] || { echo "fetch_model: $name has sha256 $got, pinned $want: refusing" >&2; exit 1; }
chmod 644 "$tmp"
mv "$tmp" "$dest/$name"
trap - EXIT
