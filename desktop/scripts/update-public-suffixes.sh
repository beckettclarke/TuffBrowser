#!/bin/sh
# Refreshes shared/Resources/public_suffix_list.dat (used by PublicSuffix for password site
# matching, extension cookie sites and the address bar, in both apps) from publicsuffix.org, without its comments.
set -eu
cd "$(dirname "$0")/.."
out=../shared/Resources/public_suffix_list.dat
tmp=$(mktemp)
curl -fsSL https://publicsuffix.org/list/public_suffix_list.dat -o "$tmp"
{
  echo "// Public Suffix List (https://publicsuffix.org/list/public_suffix_list.dat), comments stripped."
  echo "// Mozilla Public License 2.0. Refresh with desktop/scripts/update-public-suffixes.sh."
  grep -v '^//' "$tmp" | sed 's/[[:space:]].*//' | grep -v '^$'
} > "$out"
rm -f "$tmp"
echo "$(wc -l < "$out") lines → $out"
