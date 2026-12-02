#!/bin/sh
# Refreshes TuffBrowser/Resources/public_suffix_list.dat (used by PublicSuffix for password
# site matching and extension cookie sites) from publicsuffix.org, without its comments.
set -eu
cd "$(dirname "$0")/.."
out=TuffBrowser/Resources/public_suffix_list.dat
tmp=$(mktemp)
curl -fsSL https://publicsuffix.org/list/public_suffix_list.dat -o "$tmp"
{
  echo "// Public Suffix List (https://publicsuffix.org/list/public_suffix_list.dat), comments stripped."
  echo "// Mozilla Public License 2.0. Refresh with scripts/update-public-suffixes.sh."
  grep -v '^//' "$tmp" | sed 's/[[:space:]].*//' | grep -v '^$'
} > "$out"
rm -f "$tmp"
echo "$(wc -l < "$out") lines → $out"
