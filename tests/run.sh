#!/usr/bin/env bash
# Runs backup.sh against a local sftp-server: real SFTP protocol, no network.
set -u
ROOT=$(cd "$(dirname "$0")/.." && pwd)
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
FAILED=0

SERVER=""
for c in "${PREFIX:-/usr}/libexec/sftp-server" /usr/lib/openssh/sftp-server /usr/libexec/openssh/sftp-server; do
  [ -x "$c" ] && SERVER=$c && break
done
[ -n "$SERVER" ] || { echo "sftp-server not found (install openssh)"; exit 1; }

check() { # description, command...
  local d=$1; shift
  if "$@"; then echo "ok   $d"; else echo "FAIL $d"; FAILED=1; fi
}
has() { grep -qF -- "$2" "$1"; }
hasnt() { [ -f "$1" ] && ! grep -qF -- "$2" "$1"; }
cat >"$TMP/notify" <<'F'
#!/usr/bin/env bash
printf '%s\n' "$@" >>"$NOTIFY_LOG"
[ -z "${NOTIFY_FAIL:-}" ]
F
chmod +x "$TMP/notify"
export NOTIFY_CMD="$TMP/notify" NOTIFY_LOG="$TMP/notifications"
run() {
  sleep 1 # snapshot names have a one second resolution
  SFTP_DIRECT_SERVER=$SERVER CONFIG_DIR="$TMP/config" STATE_DIR="$TMP/state" bash "$ROOT/backup.sh" >"$TMP/log" 2>&1
}
snapshots() { ls "$TMP/remote/backups" 2>/dev/null | sort; }
last() { echo "$TMP/remote/backups/$(snapshots | tail -n 1)"; }

mkdir -p "$TMP/config" "$TMP/internal/sub dir" "$TMP/sd card" "$TMP/remote"
printf 'camera=%s\nsd=%s\n' "$TMP/internal" "$TMP/sd card" >"$TMP/config/sources.conf"
printf 'host=unused\nuser=unused\nremote_dir=%s\nwifi_only=no\nonce_per_day=no\n' "$TMP/remote/backups" >"$TMP/config/sftp.conf"

echo one >"$TMP/internal/a.jpg"
echo two >"$TMP/internal/sub dir/it's [1] *.jpg"
echo three >"$TMP/sd card/say \"hi\".mp4"
echo hidden >"$TMP/internal/.thumb"

# First backup
check "first run succeeds" run
S1=$(last)
check "uploads a file" test -f "$S1/camera/a.jpg"
check "keeps sub folders and odd names" test -f "$S1/camera/sub dir/it's [1] *.jpg"
check "uploads second source" test -f "$S1/sd/say \"hi\".mp4"
check "skips hidden files" test ! -e "$S1/camera/.thumb"
check "nothing unchanged yet" hasnt "$S1/files.json" '"path"'
check "nothing deleted yet" hasnt "$S1/deleted.json" '"path"'

# Second backup: one unchanged, one edited, one deleted, one new
echo "one edited" >"$TMP/internal/a.jpg"
rm "$TMP/sd card/say \"hi\".mp4"
echo four >"$TMP/sd card/new.png"
check "second run succeeds" run
S2=$(last)
check "uploads edited file" test -f "$S2/camera/a.jpg"
check "uploads new file" test -f "$S2/sd/new.png"
check "does not re-upload unchanged" test ! -e "$S2/camera/sub dir"
check "files.json lists unchanged" has "$S2/files.json" "it's [1] *.jpg"
check "files.json omits edited" hasnt "$S2/files.json" 'camera/a.jpg'
check "deleted.json lists deleted" has "$S2/deleted.json" 'say \"hi\".mp4'
check "deleted.json omits edited" hasnt "$S2/deleted.json" 'camera/a.jpg'

# Third backup: unchanged files still point to where they were uploaded
check "third run succeeds" run
S3=$(last)
check "remembers older uploads" has "$S3/files.json" "\"snapshot\":\"$(basename "$S1")\""
check "uploads nothing" test ! -e "$S3/camera"

# An incomplete snapshot (no manifest.tsv) is ignored
mkdir "$TMP/remote/backups/2999-01-01_00-00-00"
check "run with incomplete snapshot succeeds" run
S4="$TMP/remote/backups/$(snapshots | tail -n 2 | head -n 1)"
check "ignores incomplete snapshot" test ! -e "$S4/camera"
rmdir "$TMP/remote/backups/2999-01-01_00-00-00"

# A missing source must not be read as "everything was deleted"
before=$(snapshots | wc -l)
mv "$TMP/sd card" "$TMP/sd gone"
check "missing source fails" eval '! run'
check "missing source creates nothing" test "$(snapshots | wc -l)" -eq "$before"

mv "$TMP/sd gone" "$TMP/sd card"

# Wi-Fi only: silently do nothing without Wi-Fi
sed -i 's/wifi_only=no/wifi_only=yes/' "$TMP/config/sftp.conf"
before=$(snapshots | wc -l)
export IP_CMD=false
check "no wifi exits cleanly" run
check "no wifi creates nothing" test "$(snapshots | wc -l)" -eq "$before"
export IP_CMD=no-such-command
check "missing ip command fails" eval '! run'
unset IP_CMD
sed -i 's/wifi_only=yes/wifi_only=no/' "$TMP/config/sftp.conf"

# Once per day
sed -i 's/once_per_day=no/once_per_day=yes/' "$TMP/config/sftp.conf"
check "first run of the day" run
before=$(snapshots | wc -l)
check "second run of the day exits cleanly" run
check "second run of the day creates nothing" test "$(snapshots | wc -l)" -eq "$before"
sed -i 's/once_per_day=yes/once_per_day=no/' "$TMP/config/sftp.conf"

# Only one run at a time; a lock left by a dead process is taken over
mkdir -p "$TMP/state/lock"; echo $$ >"$TMP/state/lock/pid"
before=$(snapshots | wc -l)
check "locked run exits cleanly" run
check "locked run creates nothing" test "$(snapshots | wc -l)" -eq "$before"
echo 999999999 >"$TMP/state/lock/pid"
check "stale lock run succeeds" run
check "stale lock is taken over" test "$(snapshots | wc -l)" -gt "$before"

# --- Resuming an interrupted upload -----------------------------------------
# sftp wrapper: FAIL_AFTER=n drops the "connection" after the n-th put
cat >"$TMP/flaky-sftp" <<'F'
#!/usr/bin/env bash
args=("$@")
for ((i = 0; i < $#; i++)); do [ "${args[i]}" = -b ] && b=$((i + 1)); done
batch=${args[b]}
if [ -n "${FAIL_AFTER:-}" ] && grep -q '^put ' "$batch"; then
  awk -v n="$FAIL_AFTER" '{ print } /^(re)?put / && ++c == n { exit }' "$batch" >"$batch.cut"
  args[b]=$batch.cut
  sftp "${args[@]}"
  exit 255
fi
cp "$batch" "$LAST_BATCH.$(basename "$batch")"
exec sftp "${args[@]}"
F
chmod +x "$TMP/flaky-sftp"
export SFTP_BIN="$TMP/flaky-sftp" LAST_BATCH="$TMP/last"

rm -rf "$TMP/remote/backups" "$TMP/internal" "$TMP/sd card"
mkdir -p "$TMP/internal/été [1]" "$TMP/sd card"
echo done-before-drop >"$TMP/internal/été [1]/à * b.jpg"
echo 0123456789 >"$TMP/internal/big.mp4"
echo will-change >"$TMP/sd card/c.jpg"
echo never-sent >"$TMP/sd card/d.jpg"

export FAIL_AFTER=4 # plan.tsv + 3 files
check "dropped connection makes the run fail" eval '! run'
unset FAIL_AFTER
P=$(last)
check "leaves a partial snapshot" eval '[[ $P == *.partial ]]'

# big.mp4 was cut mid-transfer: a different prefix proves we append to it
big=$(find "$P" -name big.mp4); printf 'XXXX' >"$big"
echo changed-since >"$TMP/sd card/c.jpg"
echo added-since >"$TMP/sd card/e.jpg"
mkdir -p "$TMP/state/work.leftover"

check "next run succeeds" run
check "resume hides harmless mkdir failures" eval '! grep -q "remote mkdir" "$TMP/log"'
check "says it is resuming" has "$TMP/log" "resuming"
check "shows progress for each file" eval 'grep -q "^\[1/[0-9]*\] " "$TMP/log" && has "$TMP/log" "] sd/e.jpg"'
check "progress is not the raw sftp echo" eval '! grep -q "^sftp>" "$TMP/log"'
R=$(last)
check "resumes the same snapshot" test "$R" = "${P%.partial}"
check "no partial left" test ! -e "$P"
check "does not resend a complete file" eval '[ -f "$LAST_BATCH.upload.batch" ] && ! grep -qF "b.jpg" "$LAST_BATCH.upload.batch"'
check "continues a cut file" test "$(cat "$R/camera/big.mp4")" = "XXXX456789"
check "resends a file edited since" cmp -s "$TMP/sd card/c.jpg" "$R/sd/c.jpg"
check "sends the remaining files" test -f "$R/sd/d.jpg"
check "includes files added since" test -f "$R/sd/e.jpg"
check "final snapshot has no plan.tsv" test ! -e "$R/plan.tsv"
check "removes leftover work folders" test ! -e "$TMP/state/work.leftover"
check "run after a resume starts a new snapshot" run
check "new snapshot" test "$(last)" != "$R"
check "resumed files are remembered" has "$(last)/files.json" "big.mp4"

# --- Notification when a backup completes -----------------------------------
rm -f "$NOTIFY_LOG"; echo 12345 >"$TMP/internal/notify.jpg"
check "backup with notification succeeds" run
check "notifies the conclusion" has "$NOTIFY_LOG" "1 uploaded, "
check "notification has title" has "$NOTIFY_LOG" "Backup complete"
check "notification shows uploaded size" has "$NOTIFY_LOG" "6 B sent"
check "notification shows duration" grep -qE 'in [0-9]+m [0-9]+s' "$NOTIFY_LOG"
check "notification shows snapshot name" has "$NOTIFY_LOG" "$(basename "$(last)")"

rm -f "$NOTIFY_LOG"; export FAIL_AFTER=1; echo x >"$TMP/internal/x.jpg"
check "interrupted backup fails" eval '! run'
unset FAIL_AFTER
check "no success notification when interrupted" hasnt "$NOTIFY_LOG" "Backup complete"
check "notifies the failure" has "$NOTIFY_LOG" "Backup failed"
check "failure says it will resume" has "$NOTIFY_LOG" "will resume"

rm -f "$NOTIFY_LOG"; mv "$TMP/sd card" "$TMP/sd gone"
check "unreadable source fails" eval '! run'
check "failure notification gives the reason" has "$NOTIFY_LOG" "source not readable"
mv "$TMP/sd gone" "$TMP/sd card"

rm -f "$NOTIFY_LOG"; cp "$TMP/config/sftp.conf" "$TMP/sftp.conf.bak"
sed -i "s#^remote_dir=.*#remote_dir=/proc/nope#" "$TMP/config/sftp.conf"
check "server error fails" eval '! run'
check "server error is notified with its message" grep -qE 'Backup failed|nope' "$NOTIFY_LOG"
check "server error message is included" has "$NOTIFY_LOG" "/proc/nope"
cp "$TMP/sftp.conf.bak" "$TMP/config/sftp.conf"

rm -f "$NOTIFY_LOG"; export NOTIFY_FAIL=1 FAIL_AFTER=1; echo y >"$TMP/internal/y.jpg"
check "failing notification keeps the failure status" eval '! run'
unset NOTIFY_FAIL FAIL_AFTER

rm -f "$NOTIFY_LOG"; export IP_CMD=false
sed -i 's/wifi_only=no/wifi_only=yes/' "$TMP/config/sftp.conf"
check "skipped run exits cleanly" run
check "skipped run sends no notification" test ! -e "$NOTIFY_LOG"
unset IP_CMD; cp "$TMP/sftp.conf.bak" "$TMP/config/sftp.conf"

export NOTIFY_FAIL=1
check "a failing notification does not fail the backup" run
unset NOTIFY_FAIL
export NOTIFY_CMD=no-such-command
check "works without termux-api" run

exit $FAILED
