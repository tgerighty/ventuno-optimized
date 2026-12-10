#!/usr/bin/env bash
# Fail if tracked files contain private addresses, hostnames, or secret-shaped strings.
# Pass a directory to scan that tree instead (tests build a bad fixture at runtime).
set -euo pipefail

if [[ $# -gt 1 ]]; then
  printf 'usage: %s [DIR]\n' "$0" >&2
  exit 2
fi

list=$(mktemp)
trap 'rm -f "$list"' EXIT

if [[ $# -eq 1 ]]; then
  [[ -d "$1" ]] || {
    printf 'not a directory: %s\n' "$1" >&2
    exit 2
  }
  find "$1" -type f -print0 > "$list"
else
  root=$(git rev-parse --show-toplevel)
  cd "$root"
  : > "$list"
  while IFS= read -r -d '' f; do
    [[ "$f" == "scripts/privacy-check.sh" ]] && continue
    [[ -f "$f" ]] || continue
    printf '%s\0' "$f" >> "$list"
  done < <(git ls-files -z)
fi

fail=0
scan() {
  local label=$1
  shift
  local out
  if out=$(xargs -0 -r grep -nI -H -E "$@" < "$list"); then
    printf 'privacy: %s\n%s\n' "$label" "$out" >&2
    fail=1
  fi
}

scan "private IPv4" \
  -e '\b10\.[0-9]{1,3}\.[0-9]{1,3}\.[0-9]{1,3}\b' \
  -e '\b172\.(1[6-9]|2[0-9]|3[0-1])\.[0-9]{1,3}\.[0-9]{1,3}\b' \
  -e '\b192\.168\.[0-9]{1,3}\.[0-9]{1,3}\b' \
  -e '\b100\.(6[4-9]|[7-9][0-9]|1[0-1][0-9]|12[0-7])\.[0-9]{1,3}\.[0-9]{1,3}\b'

scan "MAC address" \
  -e '\b([0-9A-Fa-f]{2}:){5}[0-9A-Fa-f]{2}\b' \
  -e '\b([0-9A-Fa-f]{2}-){5}[0-9A-Fa-f]{2}\b'

scan "internal hostname" -i \
  -e '\bventuno-[0-9]' \
  -e '\bspark[0-9]' \
  -e '\bcm[0-9]' \
  -e '\bbuffalo\b'

scan "internal domain" \
  -e '\.(local|lan|internal|home|ts\.net)\b'

scan "home directory" \
  -e '/home/[A-Za-z0-9_][A-Za-z0-9_.-]*' \
  -e '/Users/[A-Za-z0-9_][A-Za-z0-9_.-]*'

# Build secret prefixes at runtime so this file is not itself a fake credential.
ghp='gh''p_'
gho='gh''o_'
gpat='github_''pat_'
sk='s''k-'
akia='AK''IA'
xox='xo''x'
pkey='PRIVATE ''KEY-----'

scan "secret material" \
  -e "${ghp}[A-Za-z0-9]" \
  -e "${gho}[A-Za-z0-9]" \
  -e "${gpat}[A-Za-z0-9]" \
  -e "${sk}[A-Za-z0-9]{20,}" \
  -e "${akia}[0-9A-Z]{16}" \
  -e "-----BEGIN [A-Z ]*${pkey}" \
  -e "${xox}[bap]-"

scan "credential assignment" -i \
  -e '(bearer|api_key|api-key|apikey)[[:space:]]*[:=][[:space:]]*['\''"]?[A-Za-z0-9_./+-]{20,}'

if [[ "$fail" -ne 0 ]]; then
  exit 1
fi
printf 'privacy: ok\n'
