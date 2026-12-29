#!/usr/bin/env bash
# test-rpc.sh — Integration tests for openmediavault-backup RPC methods.
#
# Usage: sudo ./tests/test-rpc.sh
#
# Exercises the plugin RPC methods against the live OMV configuration
# database. The plugin is pointed at a temporary shared folder (created on the
# file system with the most free space that already has a shared folder) and,
# for real ddfull backups, at a small loop device instead of the OS disk.
# rsync and borg are run with everything excluded. The original backup
# settings are restored and all temporary data is deleted on exit.
#
# The dd and fsarchiver methods always read the OS partition and are only
# tested with dummy files.
#
# NOTE: Every backup run, including the ones made here, empties the apt cache
# and the OMV package upload cache, and writes to /var/log/omv-backup.log.
# Do not run this while a scheduled backup is due.
#
# Requirements:
#   - Run as root
#   - OMV with the backup plugin installed (the installed files are tested,
#     not the ones in this repository)
#   - At least one shared folder on a file system with 1 GiB of free space
#
# Optional environment:
#   OMVTEST_QUICK=1    skip the progress output tests (they take over a minute)

set -uo pipefail

if [ "$(id -u)" -ne 0 ]; then
    echo "Must be run as root." >&2
    exit 1
fi

# ---------------------------------------------------------------------------
# Colours / counters
# ---------------------------------------------------------------------------
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
BOLD='\033[1m'
NC='\033[0m'

PASS=0
FAIL=0
SKIP=0
declare -a FAILED_TESTS=()

section() { echo -e "\n${CYAN}${BOLD}=== $* ===${NC}" >&2; }
info()    { echo -e "  ${YELLOW}»${NC} $*" >&2; }

_pass() { echo -e "  ${GREEN}PASS${NC}  $1" >&2; ((PASS++)) || true; }
_fail() {
    echo -e "  ${RED}FAIL${NC}  $1" >&2
    [ -n "${2:-}" ] && echo -e "         ${RED}→${NC} $2" >&2
    ((FAIL++)) || true
    FAILED_TESTS+=("$1")
}
_skip() { echo -e "  ${YELLOW}SKIP${NC}  $1${2:+  ($2)}" >&2; ((SKIP++)) || true; }

# ---------------------------------------------------------------------------
# RPC helpers
# ---------------------------------------------------------------------------

# Last successful RPC output. Never call the assert functions inside a $()
# subshell, the PASS/FAIL counters would be lost.
RPC_OUT=""

rpc() {
    local params=${3:-'{}'}
    omv-rpc -u admin "$1" "$2" "$params"
}

# Usage: assert_rpc DESC SERVICE METHOD [PARAMS] [PATTERN]
assert_rpc() {
    local desc=$1 svc=$2 method=$3 params=${4:-'{}'} pattern=${5:-}
    local out ec=0
    RPC_OUT=""
    out=$(omv-rpc -u admin "$svc" "$method" "$params" 2>&1) || ec=$?
    if [ $ec -ne 0 ]; then
        _fail "$desc" "$(echo "$out" | tail -3)"
        return 1
    fi
    if [ -n "$pattern" ] && ! grep -q -- "$pattern" <<<"$out"; then
        _fail "$desc" "Pattern '$pattern' not found in: ${out:0:300}"
        return 1
    fi
    _pass "$desc"
    RPC_OUT="$out"
}

# Assert that the RPC is rejected right away.
# Usage: assert_rpc_fails DESC SERVICE METHOD [PARAMS] [USER]
assert_rpc_fails() {
    local desc=$1 svc=$2 method=$3 params=${4:-'{}'} user=${5:-admin}
    local out ec=0
    out=$(omv-rpc -u "$user" "$svc" "$method" "$params" 2>&1) || ec=$?
    if [ $ec -eq 0 ] && ! grep -qi "exception" <<<"$out"; then
        _fail "$desc" "Expected failure but RPC succeeded: ${out:0:200}"
        return 1
    fi
    _pass "$desc"
}

# Poll a background job like the web interface does. Sets BG_OUTPUT to its
# output and BG_ERROR to the error, if any. Returns non-zero if it failed.
BG_OUTPUT=""
BG_ERROR=""
wait_bg() {
    local filename timeout=300 pos=0 start=$SECONDS resp meta running pending
    local outfile="$WORK_DIR/bg.out"
    BG_OUTPUT=""
    BG_ERROR=""
    filename=$(python3 -c "import sys,json; print(json.load(sys.stdin))" \
        <<<"$1" 2>/dev/null) || { BG_ERROR="not a background job: ${1:0:200}"; return 1; }
    : >"$outfile"
    while :; do
        if ! resp=$(rpc Exec getOutput "{\"filename\":\"$filename\",\"pos\":$pos}" 2>&1); then
            BG_ERROR=$resp
            break
        fi
        if ! meta=$(python3 -c "
import sys, json
d = json.load(sys.stdin)
with open(sys.argv[1], 'a') as f:
    f.write(d.get('output') or '')
print(d['pos'], int(bool(d['running'])), int(bool(d.get('pendingOutput'))))
" "$outfile" <<<"$resp" 2>/dev/null); then
            BG_ERROR="unexpected getOutput response: ${resp:0:200}"
            break
        fi
        read -r pos running pending <<<"$meta"
        [ "$running" = "0" ] && [ "$pending" = "0" ] && break
        if (( SECONDS - start > timeout )); then
            BG_ERROR="timed out after ${timeout}s"
            break
        fi
        sleep 0.5
    done
    BG_OUTPUT=$(cat "$outfile")
    [ -z "$BG_ERROR" ]
}

# Usage: assert_bg DESC METHOD [PARAMS] [PATTERN]
assert_bg() {
    local desc=$1 method=$2 params=${3:-'{}'} pattern=${4:-} out
    if ! out=$(rpc Backup "$method" "$params" 2>&1); then
        _fail "$desc" "dispatch failed: $(echo "$out" | tail -3)"
        return 1
    fi
    if ! wait_bg "$out"; then
        _fail "$desc" "${BG_ERROR:0:300}"
        return 1
    fi
    if [ -n "$pattern" ] && ! grep -q -- "$pattern" <<<"$BG_OUTPUT"; then
        _fail "$desc" "Pattern '$pattern' not found in: $(tail -c 300 <<<"$BG_OUTPUT")"
        return 1
    fi
    _pass "$desc"
}

# Assert that a background job starts and then fails.
# Usage: assert_bg_fails DESC METHOD [PARAMS] [PATTERN IN OUTPUT OR ERROR]
assert_bg_fails() {
    local desc=$1 method=$2 params=${3:-'{}'} pattern=${4:-} out
    if ! out=$(rpc Backup "$method" "$params" 2>&1); then
        _fail "$desc" "dispatch failed: $(echo "$out" | tail -3)"
        return 1
    fi
    if wait_bg "$out"; then
        _fail "$desc" "Expected failure but job succeeded: $(tail -c 200 <<<"$BG_OUTPUT")"
        return 1
    fi
    if [ -n "$pattern" ] && ! grep -q -- "$pattern" <<<"$BG_OUTPUT$BG_ERROR"; then
        _fail "$desc" "Pattern '$pattern' not found in: ${BG_ERROR:0:300}"
        return 1
    fi
    _pass "$desc"
}

assert_eq() {
    local desc=$1 expected=$2 actual=$3
    if [ "$expected" = "$actual" ]; then
        _pass "$desc"
    else
        _fail "$desc" "expected '$expected', got '${actual:0:300}'"
    fi
}

# Usage: assert_match DESC REGEX TEXT / assert_no_match DESC REGEX TEXT
assert_match() {
    if grep -qE -- "$2" <<<"$3"; then
        _pass "$1"
    else
        _fail "$1" "no match for '$2' in: $(tail -c 300 <<<"$3")"
    fi
}
assert_no_match() {
    if grep -qE -- "$2" <<<"$3"; then
        _fail "$1" "unexpected: $(grep -m1 -E -- "$2" <<<"$3")"
    else
        _pass "$1"
    fi
}

json_get() { python3 -c "import sys,json; print(json.load(sys.stdin).get('$2',''))" <<<"$1" 2>/dev/null; }

# ---------------------------------------------------------------------------
# Saved state — restored on exit
# ---------------------------------------------------------------------------
CONF_ID="conf.system.backup"
CRON_UUID="32664b22-5a9d-11ec-8834-6f00f75b23ee"
NONADMIN_USER="omvtest_nonadmin"
eval "$(. /etc/default/openmediavault 2>/dev/null
    printf 'NEW_UUID=%q DIRTY_FILE=%q DIR_NAME=%q PREFIX=%q MAX_DEPTH=%q\n' \
        "${OMV_CONFIGOBJECT_NEW_UUID:-fa4b1c66-ef79-11e5-87a0-0002b3a176b4}" \
        "${OMV_ENGINED_DIRTY_MODULES_FILE:-/var/lib/openmediavault/dirtymodules.json}" \
        "${OMV_BACKUP_DIR_NAME:-omvbackup}" \
        "${OMV_BACKUP_FILE_PREFIX:-backup-omv}" \
        "${OMV_BACKUP_MAX_DEPTH:-1}")"

ORIG_CONF=$(omv-confdbadm read "$CONF_ID" 2>/dev/null)
if [ -z "$ORIG_CONF" ]; then
    echo "Could not read $CONF_ID. Is openmediavault-backup installed?" >&2
    exit 1
fi
if pgrep -f '/usr/sbin/omv-backup( |$)' >/dev/null; then
    echo "A backup is running. Try again when it has finished." >&2
    exit 1
fi

WORK_DIR=$(mktemp -d -p /var/tmp omvtest_backup.XXXXXX) || exit 1
DIRTY_SAVED="[]"
[ -f "$DIRTY_FILE" ] && DIRTY_SAVED=$(cat "$DIRTY_FILE")
SF_UUID=""
SF_PATH=""
BK_DIR=""
LOOP_DEV=""

# Delete the local borg cache of the temporary repository.
forget_borg_repo() {
    local id
    id=$(sed -n 's/^id = //p' "$1/config" 2>/dev/null)
    [[ "$id" =~ ^[0-9a-f]{64}$ ]] || return 0
    rm -rf "/root/.cache/borg/${id:?}" "/root/.config/borg/security/${id:?}"
}

cleanup() {
    trap - EXIT
    section "Cleanup"
    if [ -n "$BK_DIR" ]; then
        pkill -CONT -f "^zstd .*$BK_DIR/" 2>/dev/null
        mountpoint -q "$BK_DIR" && umount "$BK_DIR"
        forget_borg_repo "$BK_DIR/borgbackup"
    fi
    info "Restoring original backup settings"
    omv-confdbadm update "$CONF_ID" "$ORIG_CONF" >/dev/null 2>&1 \
        || echo -e "  ${RED}Could not restore the backup settings!${NC}" >&2
    if [ -n "$SF_UUID" ]; then
        info "Deleting temporary shared folder"
        rpc ShareMgmt delete "{\"uuid\":\"$SF_UUID\",\"recursive\":true}" >/dev/null 2>&1 \
            || echo -e "  ${RED}Could not delete shared folder $SF_UUID ($SF_PATH)${NC}" >&2
        # Creating and deleting it left nothing to deploy.
        [ -f "$DIRTY_FILE" ] && echo "$DIRTY_SAVED" >"$DIRTY_FILE"
    fi
    [ -n "$LOOP_DEV" ] && losetup -d "$LOOP_DEV" 2>/dev/null
    rm -rf "${WORK_DIR:?}"
}
trap cleanup EXIT
trap 'exit 130' INT TERM

# Backup settings for the tests with JSON overrides applied.
SF_REF=""
ROOT_DEV=""
backup_params() {
    local overrides=${1:-'{}'}
    python3 -c "
import json, sys
p = {'sharedfolderref': sys.argv[1], 'method': 'ddfull', 'root': sys.argv[2],
     'extraoptions': '', 'keep': 0, 'keepmode': 'days', 'passwd': '',
     'verbose': False, 'onlyonerror': False}
p.update(json.loads(sys.argv[3]))
print(json.dumps(p))" "$SF_REF" "$ROOT_DEV" "$overrides"
}
# Abort if they can't be applied, no test may run on the original settings.
configure() {
    local out
    if ! out=$(rpc Backup set "$(backup_params "${1:-}")" 2>&1); then
        _fail "configure ${1:-}" "$out"
        echo "Could not apply the test settings, aborting." >&2
        exit 1
    fi
}

# Dates returned by enumerateBackups, newest first.
listed() {
    rpc Backup enumerateBackups 2>/dev/null \
        | python3 -c "import sys,json; print(' '.join(b['date'] for b in json.load(sys.stdin)))"
}
# Days of the dummy sets with files left on disk, e.g. "01 03".
days_left() {
    find "$BK_DIR" -maxdepth 1 -name "$PREFIX-2001-01-*" 2>/dev/null \
        | sed -n "s/.*$PREFIX-2001-01-\([0-9]*\)_.*/\1/p" | sort -u | xargs
}
# Create dummy sets. Usage: dummy_sets DAY:ARCHIVE_EXTENSION ... (extension
# "-" for a failed backup, which only has the small metadata files)
dummy_sets() {
    local spec base
    mkdir -p "$BK_DIR"
    for spec in "$@"; do
        base="$BK_DIR/$PREFIX-2001-01-${spec%%:*}_01-00-00"
        touch "$base.fdisk" "$base.blkid" "$base.packages"
        [ "${spec#*:}" = "-" ] || echo "dummy" >"$base.${spec#*:}"
    done
}
# Delete the files in the temporary backup folder. Usage: clear_backups [GLOB]
clear_backups() {
    find "${BK_DIR:?}" -maxdepth 1 -type f -name "${1:-*}" -delete 2>/dev/null
}

# ---------------------------------------------------------------------------
section "get"
# ---------------------------------------------------------------------------
assert_rpc "get" Backup get
for key in sharedfolderref method root extraoptions keep keepmode passwd \
    verbose onlyonerror; do
    assert_match "get returns '$key'" "\"$key\"" "$RPC_OUT"
done

# ---------------------------------------------------------------------------
section "set"
# ---------------------------------------------------------------------------
for method in dd ddfull fsarchiver borg rsync; do
    assert_rpc "set method $method" Backup set "$(backup_params "{\"method\":\"$method\"}")" \
        && assert_eq "set stores method $method" "$method" "$(json_get "$(rpc Backup get)" method)"
done
assert_rpc "set all other fields" Backup set "$(backup_params \
    '{"extraoptions":"--exclude=/x","keep":5,"keepmode":"count","passwd":"secret12","verbose":true,"onlyonerror":true}')"
GET_OUT=$(rpc Backup get)
for pair in extraoptions=--exclude=/x keep=5 keepmode=count passwd=secret12 \
    verbose=True onlyonerror=True; do
    assert_eq "set stores ${pair%%=*}" "${pair#*=}" "$(json_get "$GET_OUT" "${pair%%=*}")"
done

while IFS='|' read -r desc override; do
    assert_rpc_fails "set rejects $desc" Backup set "$(backup_params "$override")"
done <<'CASES'
unknown method|{"method":"tar"}
unknown keepmode|{"keepmode":"weeks"}
non-UUID shared folder|{"sharedfolderref":"notauuid"}
non-numeric keep|{"keep":"abc"}
too short password|{"passwd":"12345"}
too long password|{"passwd":"12345678901234567890123456789012345678901234567890123456789012345"}
multi-line password|{"passwd":"secret\nsecret"}
CASES
assert_rpc_fails "set rejects missing method" Backup set '{"sharedfolderref":""}'
assert_rpc_fails "set rejects missing sharedfolderref" Backup set '{"method":"dd"}'
assert_eq "rejected settings are not stored" "$GET_OUT" "$(rpc Backup get)"

# ---------------------------------------------------------------------------
section "Parameter validation and permissions"
# ---------------------------------------------------------------------------
# No shared folder is set from here on until the temporary one exists.
configure

for keep in 0 -1 abc ""; do
    assert_rpc_fails "doPurge rejects keep '$keep'" Backup doPurge "{\"keep\":\"$keep\"}"
done
assert_rpc_fails "doPurge rejects missing keep" Backup doPurge
for method in doDeleteBackup doBackupInfo; do
    for date in "" "2001-01-01" "../2001-01-01_01-00-00" "2001-01-01_01-00-00*"; do
        assert_rpc_fails "$method rejects date '$date'" Backup "$method" "{\"date\":\"$date\"}"
    done
done
assert_rpc_fails "prepareRecoveryUsb rejects unknown filesystem" Backup prepareRecoveryUsb \
    '{"device":"/dev/omvtest","date":"2001-01-01_01-00-00","filesystem":"ntfs","label":"X"}'
assert_rpc_fails "prepareRecoveryUsb rejects missing device" Backup prepareRecoveryUsb \
    '{"date":"2001-01-01_01-00-00","filesystem":"ext4","label":"X"}'

DATE_PARAMS='{"date":"2001-01-01_01-00-00"}'
while IFS='|' read -r method params; do
    assert_rpc_fails "$method rejects non-admin" Backup "$method" "$params" "$NONADMIN_USER"
done <<CASES
get|{}
set|$(backup_params)
doBackup|{}
doPurge|{"keep":"1"}
doDeleteBackup|$DATE_PARAMS
doBackupInfo|$DATE_PARAMS
doFix|{}
enumerateRecoveryDevices|{}
enumerateBackups|{}
prepareRecoveryUsb|{"device":"/dev/omvtest","date":"2001-01-01_01-00-00","filesystem":"ext4","label":"X"}
CASES

# ---------------------------------------------------------------------------
section "No shared folder configured"
# ---------------------------------------------------------------------------
assert_rpc "enumerateBackups" Backup enumerateBackups
assert_eq "enumerateBackups is empty" "" "$(listed)"
assert_bg_fails "doBackup fails" doBackup
assert_match "doBackup shows the reason before the error" "No backup volume set" "$BG_OUTPUT"
assert_bg_fails "doPurge fails" doPurge '{"keep":"1"}'
assert_bg_fails "doBackupInfo fails" doBackupInfo "$DATE_PARAMS"

# ---------------------------------------------------------------------------
section "Cron task"
# ---------------------------------------------------------------------------
if rpc Cron get "{\"uuid\":\"$CRON_UUID\"}" >/dev/null 2>&1; then
    assert_bg "doFix keeps an existing task" doFix '{}' "already exists"
else
    _skip "doFix keeps an existing task" "the task was deleted, use 'Fix cron' to create it"
fi

# ---------------------------------------------------------------------------
section "Recovery devices"
# ---------------------------------------------------------------------------
assert_rpc "enumerateRecoveryDevices" Backup enumerateRecoveryDevices
SYS_DISK=$(lsblk -no PKNAME "$(findmnt -no SOURCE /)" 2>/dev/null | head -1)
if [ -n "$SYS_DISK" ]; then
    assert_no_match "enumerateRecoveryDevices omits the system disk" \
        "\"devicefile\": ?\"[^\"]*/$SYS_DISK\"" "$RPC_OUT"
else
    _skip "enumerateRecoveryDevices omits the system disk" "system disk not found"
fi

# ---------------------------------------------------------------------------
section "Test environment"
# ---------------------------------------------------------------------------
# Use the file system with the most free space.
SF_MNTENT=""
SF_NAME=""
best=1048576
while read -r uuid mntent; do
    path=$(rpc ShareMgmt getPath "{\"uuid\":\"$uuid\"}" 2>/dev/null | tr -d '"\\')
    [ -d "$path" ] || continue
    free=$(df --output=avail -k "$path" 2>/dev/null | tail -1)
    if [ "${free:-0}" -gt "$best" ]; then
        best=$free
        SF_MNTENT=$mntent
    fi
done < <(rpc ShareMgmt enumerateSharedFolders 2>/dev/null | python3 -c "
import sys, json
for s in json.load(sys.stdin):
    print(s['uuid'], s['mntentref'])")

if [ -n "$SF_MNTENT" ]; then
    SF_NAME="omvtest_backup_$(python3 -c 'import secrets; print(secrets.token_hex(3))')"
    if assert_rpc "create temporary shared folder" ShareMgmt set \
        "{\"uuid\":\"$NEW_UUID\",\"name\":\"$SF_NAME\",\"reldirpath\":\"$SF_NAME/\",\"comment\":\"openmediavault-backup test\",\"mntentref\":\"$SF_MNTENT\",\"mode\":\"755\"}"; then
        SF_UUID=$(json_get "$RPC_OUT" uuid)
        SF_PATH=$(rpc ShareMgmt getPath "{\"uuid\":\"$SF_UUID\"}" 2>/dev/null | tr -d '"\\')
        SF_PATH=${SF_PATH%/}
    fi
fi

# Purge and delete must only ever run in the temporary folder.
if [ -n "$SF_NAME" ] && [ -d "$SF_PATH" ] && [ "${SF_PATH##*/}" = "$SF_NAME" ]; then
    SF_REF=$SF_UUID
    configure
    if [ "$(json_get "$(rpc Backup get)" sharedfolderref)" = "$SF_UUID" ]; then
        BK_DIR="$SF_PATH/$DIR_NAME"
    fi
    [ "$MAX_DEPTH" = "1" ] || info "OMV_BACKUP_MAX_DEPTH is $MAX_DEPTH"
fi

if [ -z "$BK_DIR" ]; then
    _skip "all tests that need a backup folder" "no shared folder with 1 GiB of free space"
else
    info "Using $BK_DIR"

    # -----------------------------------------------------------------------
    section "Backup list, info and delete"
    # -----------------------------------------------------------------------
    dummy_sets 01:dd.zst 02:ddfull.zst 03:fsa 04:-
    assert_eq "enumerateBackups lists newest first without failed sets" \
        "2001-01-03_01-00-00 2001-01-02_01-00-00 2001-01-01_01-00-00" "$(listed)"
    assert_eq "enumerateBackups detects the method" "fsarchiver ddfull dd" \
        "$(rpc Backup enumerateBackups | python3 -c "import sys,json; print(' '.join(b['method'] for b in json.load(sys.stdin)))")"
    assert_bg "doBackupInfo lists the files" doBackupInfo \
        '{"date":"2001-01-02_01-00-00"}' "2001-01-02_01-00-00.ddfull.zst"
    assert_bg "doDeleteBackup" doDeleteBackup '{"date":"2001-01-02_01-00-00"}'
    assert_eq "doDeleteBackup only deletes the given set" "01 03 04" "$(days_left)"

    # -----------------------------------------------------------------------
    section "Purge"
    # -----------------------------------------------------------------------
    # DESC|KEEP|EXPECTED DAYS LEFT|SETS
    while IFS='|' read -r desc keep expected sets; do
        clear_backups
        # shellcheck disable=SC2086
        dummy_sets $sets
        assert_bg "doPurge ($desc)" doPurge "{\"keep\":\"$keep\"}"
        assert_eq "doPurge result ($desc)" "$expected" "$(days_left)"
    done <<'CASES'
keeps the newest|2|03 04|01:dd.zst 02:fsa 03:ddfull.zst 04:ddfull.zst
fewer than keep|3|01 02|01:ddfull.zst 02:ddfull.zst
does not count failed sets|2|02 03 04 05|01:ddfull.zst 02:ddfull.zst 03:- 04:- 05:ddfull.zst
deletes old failed sets|1|03|01:- 02:ddfull.zst 03:ddfull.zst
only failed sets|1|01 02|01:- 02:-
CASES
    clear_backups
    touch "$BK_DIR/other-file"
    dummy_sets 01:ddfull.zst 02:ddfull.zst
    assert_bg "doPurge with a foreign file" doPurge '{"keep":"1"}'
    if [ -e "$BK_DIR/other-file" ]; then
        _pass "doPurge leaves other files alone"
    else
        _fail "doPurge leaves other files alone" "file was deleted"
    fi
    clear_backups

    # -----------------------------------------------------------------------
    section "Backup (rsync)"
    # -----------------------------------------------------------------------
    configure "{\"method\":\"rsync\",\"extraoptions\":\"--exclude='*'\"}"
    assert_bg "doBackup rsync" doBackup '{}' "Backup complete"
    assert_match "rsync manifest" 'method="rsync"' "$(cat "$BK_DIR"/*.manifest 2>/dev/null)"
    assert_bg "doPurge rsync has nothing to purge" doPurge '{"keep":"1"}' "nothing to purge"
    clear_backups

    # -----------------------------------------------------------------------
    section "Backup (borg)"
    # -----------------------------------------------------------------------
    if command -v borg >/dev/null; then
        configure "{\"method\":\"borg\",\"passwd\":\"omvtest-secret\",\"extraoptions\":\"-e 're:.*'\"}"
        assert_bg "doBackup borg (first run)" doBackup '{}' "Backup complete"
        assert_bg "doBackup borg (second run)" doBackup '{}' "Backup complete"
        LIST=$(listed)
        assert_eq "enumerateBackups lists both archives" 2 "$(wc -w <<<"$LIST")"
        assert_bg "doBackupInfo borg" doBackupInfo "{\"date\":\"${LIST%% *}\"}" "borg archive"
        assert_bg "doPurge borg" doPurge '{"keep":"1"}'
        assert_eq "doPurge borg keeps the newest" "${LIST%% *}" "$(listed)"
        assert_bg "doDeleteBackup borg" doDeleteBackup "{\"date\":\"${LIST%% *}\"}"
        assert_eq "doDeleteBackup borg removes the archive" "" "$(listed)"
        forget_borg_repo "$BK_DIR/borgbackup"
        rm -rf "${BK_DIR:?}/borgbackup"
        clear_backups
    else
        _skip "borg backup" "borg not installed"
    fi

    # -----------------------------------------------------------------------
    section "Backup (ddfull from a loop device)"
    # -----------------------------------------------------------------------
    IMG="$WORK_DIR/disk.img"
    if head -c 256M /dev/urandom >"$IMG" \
        && echo ',,83' | sfdisk --quiet --label dos "$IMG" >/dev/null 2>&1; then
        LOOP_DEV=$(losetup --find --show "$IMG" 2>/dev/null)
    fi
    if [ -z "$LOOP_DEV" ]; then
        _skip "ddfull backups" "could not set up a loop device"
    else
        ROOT_DEV=$LOOP_DEV

        # Three good and two failed sets, the backup itself is the newest.
        configure '{"keep":2,"keepmode":"count"}'
        dummy_sets 01:ddfull.zst 02:ddfull.zst 03:ddfull.zst 04:- 05:-
        assert_bg "doBackup ddfull" doBackup '{}' "Backup complete"
        assert_no_match "doBackup has no errors or warnings" '\[(ERROR|WARNING)\]' "$BG_OUTPUT"
        assert_eq "automatic purge does not count failed sets" "03 04 05" "$(days_left)"
        clear_backups "$PREFIX-2001-*"

        DATE=$(listed)
        ARCHIVE="$BK_DIR/$PREFIX-$DATE.ddfull.zst"
        if zstd -dcq --long=31 "$ARCHIVE" 2>/dev/null | cmp -s - "$LOOP_DEV"; then
            _pass "archive is identical to the device"
        else
            _fail "archive is identical to the device" "$ARCHIVE"
        fi
        MANIFEST=$(cat "$BK_DIR/$PREFIX-$DATE.manifest" 2>/dev/null)
        assert_match "manifest has the method" '^method="ddfull"$' "$MANIFEST"
        assert_match "manifest has the disk" "^root_disk=\"$LOOP_DEV\"\$" "$MANIFEST"
        assert_match "manifest has the archive" "^file_ddfull=\"$PREFIX-$DATE.ddfull.zst\"\$" "$MANIFEST"
        for f in omv-restore-helper RESTORE-README.txt "$PREFIX-$DATE.sfdisk" "$PREFIX-$DATE.grub"; do
            if [ -s "$BK_DIR/$f" ]; then
                _pass "backup includes ${f/$DATE/DATE}"
            else
                _fail "backup includes ${f/$DATE/DATE}" "missing or empty"
            fi
        done

        # A loop device is not removable, so it must be refused and untouched.
        BEFORE=$(sfdisk --dump "$LOOP_DEV" 2>/dev/null)
        assert_bg_fails "prepareRecoveryUsb refuses a non-removable device" prepareRecoveryUsb \
            "{\"device\":\"$LOOP_DEV\",\"date\":\"$DATE\",\"filesystem\":\"ext4\",\"label\":\"OMVTEST\"}" \
            "not a removable"
        assert_eq "refused device is unchanged" "$BEFORE" "$(sfdisk --dump "$LOOP_DEV" 2>/dev/null)"
        assert_bg_fails "prepareRecoveryUsb refuses a missing device" prepareRecoveryUsb \
            "{\"device\":\"/dev/omvtest_missing\",\"date\":\"$DATE\",\"filesystem\":\"ext4\",\"label\":\"OMVTEST\"}" \
            "not a block device"
        clear_backups

        # -------------------------------------------------------------------
        section "Failed backup"
        # -------------------------------------------------------------------
        configure
        if mount -t tmpfs -o size=16M omvtest "$BK_DIR"; then
            assert_bg_fails "doBackup fails on a full destination" doBackup
            assert_match "output shows the zstd error" "No space left on device" "$BG_OUTPUT"
            assert_match "output shows the backup error" "dd full disk backup failed" "$BG_OUTPUT"
            assert_eq "incomplete archive is deleted" "" \
                "$(find "$BK_DIR" -name '*.ddfull.zst')"
            assert_eq "failed backup is not listed" "" "$(listed)"

            configure '{"onlyonerror":true}'
            OUT=$(/usr/sbin/omv-backup 2>&1 </dev/null)
            assert_eq "scheduled run returns the exit code" 16 $?
            assert_match "scheduled run prints the error with 'only on error'" \
                "dd full disk backup failed" "$OUT"
            umount "$BK_DIR"
        else
            _skip "failed backup" "could not mount a tmpfs"
        fi

        # -------------------------------------------------------------------
        section "Scheduled run"
        # -------------------------------------------------------------------
        configure '{"onlyonerror":true}'
        OUT=$(/usr/sbin/omv-backup 2>&1 </dev/null)
        assert_eq "scheduled run succeeds" 0 $?
        assert_eq "no output with 'only on error'" "" "$OUT"
        clear_backups

        # -------------------------------------------------------------------
        section "Progress output"
        # -------------------------------------------------------------------
        # Suspend zstd once it has started to read, for longer than the
        # interval of 30 seconds between two progress lines.
        suspend_zstd() {
            local pid pos deadline=$((SECONDS + 30))
            while [ $SECONDS -lt $deadline ]; do
                pid=$(pgrep -o -f "^zstd .*$BK_DIR/")
                if [ -n "$pid" ]; then
                    pos=$(awk '/^pos:/ { print $2 }' "/proc/$pid/fdinfo/0" 2>/dev/null)
                    if [ "${pos:-0}" -gt 0 ] && kill -STOP "$pid" 2>/dev/null; then
                        sleep 33
                        kill -CONT "$pid"
                        return 0
                    fi
                fi
                sleep 0.02
            done
            return 1
        }
        PROGRESS_RE='Progress: [0-9]+% \([0-9.]+ of [0-9.]+ GiB read\), (about [0-9]+ min left|less than 1 min left|finishing)'
        if [ "${OMVTEST_QUICK:-0}" = "1" ]; then
            _skip "progress output" "OMVTEST_QUICK=1"
        else
            configure
            info "Suspending zstd for 33 seconds, twice"
            JOB=$(rpc Backup doBackup 2>&1)
            if suspend_zstd; then
                if wait_bg "$JOB"; then
                    _pass "doBackup continues after the pause"
                else
                    _fail "doBackup continues after the pause" "${BG_ERROR:0:300}"
                fi
                assert_match "doBackup prints the progress" "$PROGRESS_RE" "$BG_OUTPUT"
                assert_no_match "progress is not logged" "Progress: " \
                    "$(tail -n 60 /var/log/omv-backup.log)"
            else
                wait_bg "$JOB"
                _skip "doBackup prints the progress" "zstd finished too fast"
            fi
            clear_backups

            /usr/sbin/omv-backup >"$WORK_DIR/cron.out" 2>&1 </dev/null &
            CRON_PID=$!
            if suspend_zstd; then
                wait "$CRON_PID"
                assert_match "scheduled run prints the normal output" "Backup complete" \
                    "$(cat "$WORK_DIR/cron.out")"
                assert_no_match "scheduled run prints no progress" "Progress: |Still running" \
                    "$(cat "$WORK_DIR/cron.out")"
            else
                wait "$CRON_PID"
                _skip "scheduled run prints no progress" "zstd finished too fast"
            fi
            clear_backups
        fi
    fi
fi

# ---------------------------------------------------------------------------
# Summary
# ---------------------------------------------------------------------------
cleanup
echo "" >&2
echo -e "${BOLD}Results: ${GREEN}${PASS} passed${NC}, ${RED}${FAIL} failed${NC}, ${YELLOW}${SKIP} skipped${NC}" >&2
if [ ${#FAILED_TESTS[@]} -gt 0 ]; then
    echo -e "${RED}Failed tests:${NC}" >&2
    for t in "${FAILED_TESTS[@]}"; do
        echo -e "  - $t" >&2
    done
    exit 1
fi
exit 0
