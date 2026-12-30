#!/usr/bin/env bash
# Incremental phone backup over SFTP. See README.md.
set -euo pipefail
export LC_ALL=C

ROOT=$(cd "$(dirname "$0")" && pwd)
CONFIG_DIR=${CONFIG_DIR:-$ROOT/config}
STATE_DIR=${STATE_DIR:-$ROOT/.state}
TERMUX_BIN=/data/data/com.termux/files/usr/bin
[ -d "$TERMUX_BIN" ] && PATH=$TERMUX_BIN:$PATH

reason='' work='' lock='' locked=''
die() { reason=$*; echo "error: $*" >&2; exit 1; }

# --- Notification (needs termux-api, optional) ----------------------------
notify() { # title, content
  local cmd=${NOTIFY_CMD:-termux-notification}
  command -v "$cmd" >/dev/null || return 0
  # timeout: termux-notification hangs if the Termux:API app is missing
  timeout 20 "$cmd" --id phone-sftp-backup --title "$1" --content "$2" ||
    echo "warning: notification failed" >&2
}

on_exit() {
  local status=$?
  if [ "$status" -ne 0 ]; then
    [ -s "$work/errors" ] && reason="${reason:+$reason: }$(tail -n 1 "$work/errors")"
    notify "Backup failed" "${reason:-unexpected error (exit $status)}
The next run will resume or retry"
  fi
  [ -z "$work" ] || rm -rf "$work"
  [ -z "$locked" ] || rm -rf "$lock"
}
trap on_exit EXIT

SECONDS=0 # measures the run duration

# --- Config ---------------------------------------------------------------
host='' user='' port=22 identity_file='' remote_dir='' wifi_only=yes once_per_day=yes
names=() paths=()

expand() { local p=$1; p=${p/#\~/$HOME}; echo "${p//\$HOME/$HOME}"; }

read_config() { # file, handler
  [ -f "$1" ] || die "missing $1 (copy it from $1.example)"
  local line
  while IFS= read -r line || [ -n "$line" ]; do
    line=${line%$'\r'}
    case $line in '' | '#'*) continue ;; esac
    [[ $line == *=* ]] || die "bad line in $1: $line"
    "$2" "${line%%=*}" "${line#*=}"
  done <"$1"
}

sftp_setting() {
  case $1 in
    host | user | port | remote_dir | wifi_only | once_per_day) printf -v "$1" %s "$2" ;;
    identity_file) identity_file=$(expand "$2") ;;
    *) die "unknown setting: $1" ;;
  esac
}

source_setting() {
  [[ $1 =~ ^[A-Za-z0-9_-]+$ ]] || die "bad source name: $1"
  [[ " ${names[*]-} " != *" $1 "* ]] || die "duplicate source name: $1"
  names+=("$1")
  paths+=("$(expand "$2")")
}

read_config "$CONFIG_DIR/sftp.conf" sftp_setting
read_config "$CONFIG_DIR/sources.conf" source_setting
[ -n "$host" ] && [ -n "$user" ] && [ -n "$remote_dir" ] || die "host, user and remote_dir are required"
[ ${#names[@]} -gt 0 ] || die "no source configured"
remote_dir=${remote_dir%/}

# --- Should we run? -------------------------------------------------------
if [ "$wifi_only" = yes ]; then
  command -v "${IP_CMD:-ip}" >/dev/null || die "ip command not found (pkg install iproute2)"
  ${IP_CMD:-ip} -4 addr show wlan0 2>/dev/null | grep -q inet || exit 0
fi
mkdir -p "$STATE_DIR"
today=$(date +%F)
if [ "$once_per_day" = yes ] && [ "$(cat "$STATE_DIR/last_success" 2>/dev/null || true)" = "$today" ]; then
  exit 0
fi

lock=$STATE_DIR/lock
if ! mkdir "$lock" 2>/dev/null; then
  pid=$(cat "$lock/pid" 2>/dev/null || true)
  [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null && exit 0
  rm -rf "$lock"
  mkdir "$lock"
fi
locked=yes
echo $$ >"$lock/pid"
rm -rf "$STATE_DIR"/work.* # left by a killed run
work=$(mktemp -d "$STATE_DIR/work.XXXXXX")

# --- List local files -----------------------------------------------------
# current: size, mtime, absolute path, backup path
: >"$work/current"
for i in "${!names[@]}"; do
  # A missing source (SD card removed...) must not look like a mass deletion
  [ -d "${paths[$i]}" ] && [ -r "${paths[$i]}" ] || die "source not readable: ${paths[$i]}"
  find -H "${paths[$i]}" -mindepth 1 \
    \( -name '.*' -o -name '*[[:cntrl:]]*' \) -prune -o \
    -type f -printf '%s\t%T@\t%P\n' >"$work/found"
  SRC=${paths[$i]%/} NAME=${names[$i]} awk -F '\t' -v OFS='\t' '
    { sub(/\..*/, "", $2); print $1, $2, ENVIRON["SRC"] "/" $3, ENVIRON["NAME"] "/" $3 }
  ' "$work/found" >>"$work/current"
done

# --- SFTP -----------------------------------------------------------------
q() { local s=${1//\\/\\\\}; printf '"%s"' "${s//\"/\\\"}"; }

run_sftp() { # batch file
  local opts=(-q -b "$1")
  if [ -n "${SFTP_DIRECT_SERVER:-}" ]; then # used by the tests
    "${SFTP_BIN:-sftp}" "${opts[@]}" -D "$SFTP_DIRECT_SERVER"
  else
    [ -n "$identity_file" ] && opts+=(-i "$identity_file")
    "${SFTP_BIN:-sftp}" "${opts[@]}" -o Port="$port" -o ConnectTimeout=20 \
      -o ServerAliveInterval=15 "$user@$host"
  fi
}

mkdir_parents() { # path: prints a mkdir for each level, ignoring existing ones
  local path=$1 current='' part parts
  [[ $path == /* ]] && current=/
  IFS=/ read -r -a parts <<<"$path"
  for part in "${parts[@]}"; do
    [ -n "$part" ] || continue
    current=${current:+${current%/}/}$part
    echo "-mkdir $(q "$current")"
  done
}

# --- Previous backup ------------------------------------------------------
# manifest.tsv: size, mtime, snapshot holding the file, backup path
{
  mkdir_parents "$remote_dir"
  echo "-ls -1 $(q "$remote_dir")/*/manifest.tsv"
  echo "-ls -1 $(q "$remote_dir")/*/plan.tsv"
} >"$work/list.batch"
run_sftp "$work/list.batch" >"$work/list" 2>"$work/errors" || { cat "$work/errors" >&2; die "cannot connect"; }
: >"$work/errors" # only ignored mkdir/ls messages

newest() { # file name regex: newest snapshot folder holding it
  { grep -v '^sftp>' "$work/list" || true; } |
    sed -nE "s#^(.*/)?([0-9]{4}-[0-9]{2}-[0-9]{2}_[0-9]{2}-[0-9]{2}-[0-9]{2})$1 *\$#\2#p" |
    sort | tail -n 1
}
previous=$(newest '/manifest\.tsv')
# An upload newer than the last complete backup was interrupted: resume it
resume=$(newest '\.partial/plan\.tsv')
[[ $resume > $previous ]] || resume=''

: >"$work/previous"
if [ -n "$previous" ]; then
  echo "get $(q "$remote_dir/$previous/manifest.tsv") $(q "$work/previous")" >"$work/get.batch"
  run_sftp "$work/get.batch" >/dev/null
fi

# --- Compare --------------------------------------------------------------
snapshot=${resume:-$(date +%Y-%m-%d_%H-%M-%S)}
: >"$work/upload"; : >"$work/manifest.tsv"; : >"$work/unchanged"; : >"$work/deleted"
SNAPSHOT=$snapshot WORK=$work awk -F '\t' -v OFS='\t' '
  BEGIN { w = ENVIRON["WORK"]; now = ENVIRON["SNAPSHOT"] }
  FILENAME == ARGV[1] { size[$4] = $1; mtime[$4] = $2; snap[$4] = $3; next }
  {
    seen[$4] = 1
    if (($4 in size) && size[$4] == $1 && mtime[$4] == $2) {
      print $1, $2, snap[$4], $4 > (w "/manifest.tsv")
      print $1, $2, snap[$4], $4 > (w "/unchanged")
    } else {
      print $3, $4 > (w "/upload")
      print $1, $2, now, $4 > (w "/manifest.tsv")
    }
  }
  END { for (p in size) if (!(p in seen)) print size[p], mtime[p], snap[p], p > (w "/deleted") }
' "$work/previous" "$work/current"

to_json() {
  sort -t $'\t' -k4 "$1" | awk -F '\t' '
    BEGIN { printf "[" }
    {
      p = $4; gsub(/\\/, "\\\\", p); gsub(/"/, "\\\"", p)
      printf "%s\n  {\"path\":\"%s\",\"size\":%s,\"mtime\":%s,\"snapshot\":\"%s\"}", (NR > 1 ? "," : ""), p, $1, $2, $3
    }
    END { print "\n]" }'
}
to_json "$work/unchanged" >"$work/files.json"
to_json "$work/deleted" >"$work/deleted.json"

awk -F '\t' -v OFS='\t' '{ print $1, $2, "-", $4 }' "$work/current" >"$work/current.tsv"

# --- Upload ---------------------------------------------------------------
final=$remote_dir/$snapshot
partial=$final.partial
# Folders holding the files to upload, parents first
cut -f2 "$work/upload" | awk '
  { n = split($0, a, "/"); d = a[1]; for (i = 2; i <= n; i++) { if (!seen[d]++) print d; d = d "/" a[i] } }
' >"$work/dirs"

# What an interrupted run already sent: "size<TAB>path" for files unchanged since
: >"$work/sent"
if [ -n "$resume" ]; then
  echo "get $(q "$partial/plan.tsv") $(q "$work/plan")" >"$work/get.batch"
  run_sftp "$work/get.batch" >/dev/null
  while IFS= read -r dir; do
    path=$(q "$partial/$dir")
    echo "-ls -ln ${path}"
  done <"$work/dirs" >"$work/sizes.batch"
  run_sftp "$work/sizes.batch" >"$work/sizes" 2>/dev/null
  SNAPSHOT=$snapshot awk -F '\t' -v OFS='\t' '
    FILENAME == ARGV[1] { dir[FNR] = $0; next }
    FILENAME == ARGV[2] { if ($3 == ENVIRON["SNAPSHOT"]) planned[$4] = $1 OFS $2; next }
    FILENAME == ARGV[3] { current[$4] = $1 OFS $2; next }
    /^sftp>/ { d++; next }
    {
      name = $0; split($0, f, " +")
      if (f[1] !~ /^-/) next
      for (i = 1; i <= 8; i++) sub(/^[^ ]+ +/, "", name)
      sub(/.*\//, "", name)
      # sftp prints non ASCII bytes as \ooo
      while (match(name, /\\[0-7][0-7][0-7]/)) {
        c = substr(name, RSTART + 1, 1) * 64 + substr(name, RSTART + 2, 1) * 8 + substr(name, RSTART + 3, 1)
        name = substr(name, 1, RSTART - 1) sprintf("%c", c) substr(name, RSTART + 4)
      }
      p = dir[d] "/" name
      if ((p in planned) && planned[p] == current[p]) print f[5], p
    }
  ' "$work/dirs" "$work/plan" "$work/current.tsv" "$work/sizes" >"$work/sent"
fi

# progress: files to send, in batch order
: >"$work/progress"
{
  if [ -n "$resume" ]; then mk=-mkdir; else mk=mkdir; echo "mkdir $(q "$partial")"; fi
  # plan.tsv goes first: it is what makes this upload resumable
  echo "put $(q "$work/manifest.tsv") $(q "$partial/plan.tsv")"
  while IFS= read -r dir; do echo "$mk $(q "$partial/$dir")"; done <"$work/dirs"
  awk -F '\t' -v OFS='\t' '
    FILENAME == ARGV[1] { sent[$2] = $1; next }
    FILENAME == ARGV[2] { size[$4] = $1; next }
    {
      verb = "put"
      if ($2 in sent) {
        if (sent[$2] + 0 == size[$2] + 0) next
        if (sent[$2] + 0 < size[$2] + 0) verb = "reput"
      }
      print verb, $1, $2
    }
  ' "$work/sent" "$work/manifest.tsv" "$work/upload" |
    while IFS=$'\t' read -r verb local_path backup_path; do
      echo "$verb $(q "$local_path") $(q "$partial/$backup_path")"
      echo "$backup_path" >>"$work/progress"
    done
  for f in files.json deleted.json manifest.tsv; do
    echo "put $(q "$work/$f") $(q "$partial/$f")"
  done
  echo "rename $(q "$partial") $(q "$final")"
  echo "-rm $(q "$final/plan.tsv")"
} >"$work/upload.batch"
total=$(wc -l <"$work/progress")
echo "$snapshot: ${resume:+resuming, }$total files to send"

# sftp echoes each command before running it: turn that into a progress line
run_sftp "$work/upload.batch" 2>&1 |
  TOTAL=$total ERRORS=$work/errors awk '
    FILENAME == ARGV[1] { name[FNR] = $0; next }
    /^sftp> (re)?put / { n = puts++; if (n >= 1 && n <= ENVIRON["TOTAL"]) { print "[" n "/" ENVIRON["TOTAL"] "] " name[n]; fflush() } next }
    /^sftp> / { next }
    /^remote mkdir .*: Failure\r?$/ { next } # the folder already exists
    { print > ENVIRON["ERRORS"]; print | "cat >&2" }
  ' "$work/progress" -

echo "$today" >"$STATE_DIR/last_success"
summary="$(wc -l <"$work/upload") uploaded, $(wc -l <"$work/unchanged") unchanged, $(wc -l <"$work/deleted") deleted"
echo "$snapshot: $summary"

sent=$(SNAPSHOT=$snapshot awk -F '\t' '
  $3 == ENVIRON["SNAPSHOT"] { b += $1 }
  END {
    split("B KB MB GB TB", u, " ")
    for (i = 1; b >= 1024 && i < 5; i++) b /= 1024
    printf (i == 1 ? "%d %s" : "%.1f %s"), b, u[i]
  }' "$work/manifest.tsv")
notify "Backup complete" "$summary
$sent sent in $((SECONDS / 60))m $((SECONDS % 60))s
$snapshot"
