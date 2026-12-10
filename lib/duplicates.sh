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
  local dev ino key score line reclaim reclaim_total=0
  # ponytail: one row per device+inode. Hardlinks are not extra copies.
  # Reclaimable bytes keep one inode per hash (logical size, not st_blocks).
  local -A seen_line=() seen_score=()
  say "== Duplicate report =="
  data=$(p "$DATA_DIR")
  if [[ ! -d "$data" ]]; then
    say "data dir missing: $DATA_DIR"
    dup_finish
    return 0
  fi
  list=$(track_temp)
  meta=$(track_temp)
  hashed=$(track_temp)
  if ! timeout 120 find "$data" -xdev -type f -size +100M -print > "$list"; then
    say "duplicate scan timed out or failed"
  fi
  if [[ ! -s "$list" ]]; then
    say "no files over 100 MiB"
    dup_finish
    return 0
  fi
  while IFS= read -r path; do
    [[ -n "$path" ]] || continue
    line=$(stat -c '%d %i %s %Y' -- "$path") || die 1 "cannot stat $path"
    read -r dev ino sz mt <<< "$line"
    key="${dev}:${ino}"
    score=0
    case "$path" in
      */models|*/models/*) score=2 ;;
    esac
    if [[ -n "${seen_line[$key]+x}" && "$score" -le "${seen_score[$key]}" ]]; then
      continue
    fi
    printf -v seen_line["$key"] '%s\t%s\t%s\t%s' "$sz" "$mt" "$(basename -- "$path")" "$path"
    seen_score["$key"]=$score
  done < "$list"
  for key in "${!seen_line[@]}"; do
    printf '%s\n' "${seen_line[$key]}" >> "$meta"
  done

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
      # Bytes freed by deleting every extra inode and keeping one copy.
      reclaim=$(awk -F '\t' -v h="$h" '
        $1 == h { n++; sum += $2; if ($2 + 0 > max) max = $2 + 0 }
        END { print (sum - max) + 0 }
      ' "$hashed")
      say "group=H${gid} reclaimable_bytes=${reclaim}"
      reclaim_total=$((reclaim_total + reclaim))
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

  say "reclaimable_bytes=${reclaim_total}"
  dup_finish
}
