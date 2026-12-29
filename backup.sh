#!/usr/bin/env bash
# Incremental phone backup over SFTP. See README.md.
set -euo pipefail
export LC_ALL=C

ROOT=$(cd "$(dirname "$0")" && pwd)
CONFIG_DIR=${CONFIG_DIR:-$ROOT/config}
STATE_DIR=${STATE_DIR:-$ROOT/.state}
TERMUX_BIN=/data/data/com.termux/files/usr/bin
[ -d "$TERMUX_BIN" ] && PATH=$TERMUX_BIN:$PATH

die() { echo "error: $*" >&2; exit 1; }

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
echo $$ >"$lock/pid"
work=$(mktemp -d "$STATE_DIR/work.XXXXXX")
trap 'rm -rf "$work" "$lock"' EXIT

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
    sftp "${opts[@]}" -D "$SFTP_DIRECT_SERVER"
  else
    [ -n "$identity_file" ] && opts+=(-i "$identity_file")
    sftp "${opts[@]}" -o Port="$port" -o ConnectTimeout=20 \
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
} >"$work/list.batch"
run_sftp "$work/list.batch" >"$work/list" 2>"$work/list.err" || { cat "$work/list.err" >&2; die "cannot connect"; }

previous=$({ grep -v '^sftp>' "$work/list" || true; } |
  sed -nE 's#^(.*/)?([0-9]{4}-[0-9]{2}-[0-9]{2}_[0-9]{2}-[0-9]{2}-[0-9]{2})/manifest\.tsv *$#\2#p' |
  sort | tail -n 1)

: >"$work/previous"
if [ -n "$previous" ]; then
  echo "get $(q "$remote_dir/$previous/manifest.tsv") $(q "$work/previous")" >"$work/get.batch"
  run_sftp "$work/get.batch" >/dev/null
fi

# --- Compare --------------------------------------------------------------
snapshot=$(date +%Y-%m-%d_%H-%M-%S)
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

# --- Upload ---------------------------------------------------------------
final=$remote_dir/$snapshot
partial=$final.partial
{
  echo "mkdir $(q "$partial")"
  cut -f2 "$work/upload" | awk '
    { n = split($0, a, "/"); d = a[1]; for (i = 2; i <= n; i++) { if (!seen[d]++) print d; d = d "/" a[i] } }
  ' | while IFS= read -r dir; do echo "mkdir $(q "$partial/$dir")"; done
  while IFS=$'\t' read -r local_path backup_path; do
    echo "put $(q "$local_path") $(q "$partial/$backup_path")"
  done <"$work/upload"
  for f in files.json deleted.json manifest.tsv; do
    echo "put $(q "$work/$f") $(q "$partial/$f")"
  done
  echo "rename $(q "$partial") $(q "$final")"
} >"$work/upload.batch"
run_sftp "$work/upload.batch" >/dev/null

echo "$today" >"$STATE_DIR/last_success"
echo "$snapshot: $(wc -l <"$work/upload") uploaded, $(wc -l <"$work/unchanged") unchanged, $(wc -l <"$work/deleted") deleted"
