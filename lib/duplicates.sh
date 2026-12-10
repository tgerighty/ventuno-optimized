#!/usr/bin/env bash
# Duplicate model report. Never deletes.
if [[ -z "${VENTUNO_COMMON_LOADED:-}" ]]; then
  _here=$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)
  # shellcheck source=SCRIPTDIR/common.sh
  source "$_here/common.sh"
fi

dup_finish() {
  say "Deletes need the owner's approval. This script deletes nothing."
}

print_hash_group() {
  local gid=$1 hash=$2 file=$3
  local h sz mt bn path best_path="" best_score=-1 best_mt=-1 score sug prefix
  while IFS=$'\t' read -r h sz mt bn path; do
    [[ "$h" == "$hash" ]] || continue
    score=0
    case "$path" in
      */models|*/models/*) score=2 ;;
    esac
    if (( score > best_score || (score == best_score && mt > best_mt) )); then
      best_score=$score
      best_mt=$mt
      best_path=$path
    fi
  done < "$file"
  prefix=${hash:0:12}
  while IFS=$'\t' read -r h sz mt bn path; do
    [[ "$h" == "$hash" ]] || continue
    sug="duplicate"
    [[ "$path" == "$best_path" ]] && sug="keep"
    say "group=${gid} hash=${prefix} size=${sz} suggestion=${sug} path=${path}"
  done < "$file"
}

dup_report() {
  local data list meta hashed sz count h bn gid sum rc path s mt name
  say "== Duplicate report =="
  data=$(p "$DATA_DIR")
  if [[ ! -d "$data" ]]; then
    say "data dir missing: $DATA_DIR"
    dup_finish
    return 0
  fi
  list=$(mktemp)
  meta=$(mktemp)
  hashed=$(mktemp)
  if ! timeout 120 find "$data" -xdev -type f -size +100M -print > "$list"; then
    say "duplicate scan timed out or failed"
  fi
  if [[ ! -s "$list" ]]; then
    say "no files over 100 MiB"
    dup_finish
    rm -f -- "$list" "$meta" "$hashed"
    return 0
  fi
  while IFS= read -r path; do
    [[ -n "$path" ]] || continue
    printf '%s\t%s\t%s\t%s\n' \
      "$(stat -c '%s' -- "$path")" \
      "$(stat -c '%Y' -- "$path")" \
      "$(basename -- "$path")" \
      "$path" >> "$meta"
  done < "$list"

  while read -r sz count; do
    [[ "${count:-0}" -ge 2 ]] || continue
    while IFS=$'\t' read -r s mt bn path; do
      [[ "$s" == "$sz" ]] || continue
      rc=0
      sum=$(timeout 120 sha256sum -- "$path" | awk 'NR==1 { print $1 }') || rc=$?
      if [[ "$rc" -ne 0 || -z "$sum" ]]; then
        sum="timeout"
      fi
      printf '%s\t%s\t%s\t%s\t%s\n' "$sum" "$s" "$mt" "$bn" "$path" >> "$hashed"
    done < "$meta"
  done < <(awk -F '\t' '{ c[$1]++ } END { for (s in c) print s, c[s] }' "$meta")

  gid=0
  if [[ -s "$hashed" ]]; then
    while read -r h count; do
      [[ "${count:-0}" -ge 2 ]] || continue
      gid=$((gid + 1))
      print_hash_group "H${gid}" "$h" "$hashed"
    done < <(awk -F '\t' '{ c[$1]++ } END { for (s in c) print s, c[s] }' "$hashed")
  fi

  while read -r name count; do
    [[ "${count:-0}" -ge 2 ]] || continue
    gid=$((gid + 1))
    say "group=N${gid} kind=name name=${name} members=${count}"
    while IFS=$'\t' read -r s mt bn path; do
      [[ "$bn" == "$name" ]] || continue
      say "group=N${gid} path=${path} size=${s}"
    done < "$meta"
  done < <(awk -F '\t' '{ c[$3]++ } END { for (s in c) print s, c[s] }' "$meta")

  dup_finish
  rm -f -- "$list" "$meta" "$hashed"
}
