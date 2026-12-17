#!/usr/bin/env bash
set -euo pipefail

ROOT=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)
SCRIPT="$ROOT/raspberry-import"
TMP=$(mktemp -d)
trap 'rm -rf -- "$TMP"' EXIT
MOCK_BIN="$TMP/bin"
PI="$TMP/pi"
REMOTE_BASE="$PI/mnt"
mkdir -p "$MOCK_BIN" "$REMOTE_BASE/disk-a" "$REMOTE_BASE/disk-b" "$REMOTE_BASE/disk-no-uuid" "$REMOTE_BASE/not-a-mount" "$REMOTE_BASE/disk-link-target" "$REMOTE_BASE/root-bind"

# Simulate mount identity without mounting filesystems in the test container.
for disk in disk-a disk-b disk-no-uuid root-bind; do
    touch "$REMOTE_BASE/$disk/.mounted"
done
printf '%s\n' 'UUID-A-1111' > "$REMOTE_BASE/disk-a/.uuid"
printf '%s\n' 'ROOT-UUID-000' > "$REMOTE_BASE/root-bind/.uuid"
printf '%s\n' 'UUID-B-2222' > "$REMOTE_BASE/disk-b/.uuid"
printf '%s\n' '-' > "$REMOTE_BASE/disk-no-uuid/.uuid"
printf '%s\n' '100000000000 60000000000 40000000000' > "$REMOTE_BASE/disk-a/.capacity"
printf '%s\n' '200000000000 40000000000 160000000000' > "$REMOTE_BASE/disk-b/.capacity"
printf '%s\n' '999999999999 1 999999999998' > "$REMOTE_BASE/disk-no-uuid/.capacity"
printf '%s\n' '999999999999 1 999999999998' > "$REMOTE_BASE/root-bind/.capacity"
ln -s "$REMOTE_BASE/disk-a" "$REMOTE_BASE/disk-link"

cat > "$MOCK_BIN/ssh" <<'MOCK'
#!/usr/bin/env bash
set -e
while (($#)); do
    case "$1" in
        -n) shift ;;
        -o) shift 2 ;;
        *) break ;;
    esac
done
(($#)) || exit 2
host="$1"
shift
[[ "$host" == "user@raspberry" ]] || exit 2
(($#)) || exit 0
if (($# == 1)); then
    exec bash -c "$1"
fi
exec "$@"
MOCK

cat > "$MOCK_BIN/mountpoint" <<'MOCK'
#!/usr/bin/env bash
[[ "${1:-}" == -q ]] || exit 2
[[ -f "${2:-}/.mounted" ]]
MOCK

cat > "$MOCK_BIN/findmnt" <<'MOCK'
#!/usr/bin/env bash
path="${@: -1}"
while [[ "$path" != / && ! -f "$path/.uuid" ]]; do path=$(dirname -- "$path"); done
if [[ "$path" == / ]]; then printf 'ROOT-UUID-000\n'; exit 0; fi
[[ -f "$path/.mounted" && -f "$path/.uuid" ]] || exit 1
cat "$path/.uuid"
MOCK

cat > "$MOCK_BIN/df" <<'MOCK'
#!/usr/bin/env bash
path="${@: -1}"
while [[ "$path" != / && ! -f "$path/.capacity" ]]; do path=$(dirname -- "$path"); done
read -r size used avail < "$path/.capacity"
if [[ " $* " == *"--output=avail"* ]]; then
    printf 'Avail\n%s\n' "$avail"
else
    printf 'Size Used Avail\n%s %s %s\n' "$size" "$used" "$avail"
fi
MOCK

cat > "$MOCK_BIN/mv" <<'MOCK'
#!/usr/bin/env bash
if [[ "${MOCK_MV_FAIL_ONCE:-0}" == 1 && "${1:-}" == -T ]]; then
    if [[ ! -e "${MOCK_MV_MARKER:?}" ]]; then
        : > "$MOCK_MV_MARKER"
    else
        exit 1
    fi
fi
exec /bin/mv "$@"
MOCK

cat > "$MOCK_BIN/rsync" <<'MOCK'
#!/usr/bin/env bash
set -e
if [[ "${MOCK_RSYNC_FAIL:-0}" == 1 ]]; then
    exit 23
fi
positional=()
while (($#)); do
    case "$1" in
        -e) shift 2 ;;
        --rsync-path=*)
            [[ "$1" == *'findmnt -n -o UUID --target .'* ]] || exit 4
            shift ;;
        --*) shift ;;
        -*) shift ;;
        *) positional+=("$1"); shift ;;
    esac
done
((${#positional[@]} == 2)) || { printf 'unexpected rsync args: %s\n' "${positional[*]}" >&2; exit 2; }
src="${positional[0]}"
dst="${positional[1]}"
remote_path="${dst#*:}"
mkdir -p -- "$remote_path"
# Model rsync --delete without deleting partial files that still exist in source.
while IFS= read -r -d '' target; do
    rel="${target#"$remote_path"/}"
    if [[ ! -e "$src/$rel" && ! -L "$src/$rel" ]]; then rm -rf -- "$target"; fi
done < <(find "$remote_path" -depth -mindepth 1 -print0)
cp -a -- "$src/." "$remote_path/"
MOCK

chmod +x "$MOCK_BIN/"*

run_import() {
    local source_dir="$1"
    shift
    env PATH="$MOCK_BIN:$PATH" \
        REMOTE=user@raspberry \
        REMOTE_BASE="$REMOTE_BASE" \
        REMOTE_DOWNLOAD_DIR=downloads \
        RESERVE_BYTES=1000 \
        KEEP_LOCAL=1 \
        PARANOID_VERIFY=1 \
        IMPORT_SRC_DIR="$source_dir" \
        "$@" "$SCRIPT"
}

# Disk B has a pre-existing colliding name, so it must be excluded even though
# it otherwise has ample capacity. The filename includes spaces and a quote.
mkdir -p "$REMOTE_BASE/disk-b/downloads"
printf 'pre-existing\n' > "$REMOTE_BASE/disk-b/downloads/space name 'quoted'.txt"
SOURCE="$TMP/source-one"
mkdir -p "$SOURCE/nested folder"
printf 'payload one\n' > "$SOURCE/space name 'quoted'.txt"
printf 'nested payload\n' > "$SOURCE/nested folder/data file.bin"
newline_name=$'line\nbreak.bin'
printf 'filename with a newline\n' > "$SOURCE/nested folder/$newline_name"
mkdir -p "$SOURCE/empty-directory"
find "$SOURCE" -mindepth 1 -exec touch -d '2 minutes ago' -- {} +

run_import "$SOURCE"

copied_local=$(find "$SOURCE/.dl" -path '*/space name*quoted*.txt' -print -quit)
[[ -n "$copied_local" ]]
space_job=$(dirname "$copied_local")
state_file="$SOURCE/.dl/.state/$(basename "$space_job").state"
[[ -f "$state_file" ]]
grep -q '^status=completed$' "$state_file"
grep -q '^target=uuid:UUID-A-1111$' "$state_file"
cmp "$copied_local" "$REMOTE_BASE/disk-a/downloads/space name 'quoted'.txt"
nested_local=$(find "$SOURCE/.dl" -path '*/nested folder/data file.bin' -print -quit)
[[ -n "$nested_local" ]]
cmp "$nested_local" "$REMOTE_BASE/disk-b/downloads/nested folder/data file.bin"
newline_local=$(find "$SOURCE/.dl" -path '*/nested folder/*' -type f -print0 | while IFS= read -r -d '' f; do [[ "${f##*/}" == "$newline_name" ]] && { printf '%s' "$f"; break; }; done)
[[ -n "$newline_local" ]]
cmp "$newline_local" "$REMOTE_BASE/disk-b/downloads/nested folder/$newline_name"
[[ ! -e "$REMOTE_BASE/disk-a/.dl-import/staging/$(basename "$space_job")" ]]

# A bind mount of the Pi root filesystem must never be treated as a data disk.
SOURCE_ROOT="$TMP/source-root-bind"
mkdir -p "$SOURCE_ROOT"
printf 'must not land on root fs\n' > "$SOURCE_ROOT/root-guard.txt"
touch -d '2 minutes ago' -- "$SOURCE_ROOT/root-guard.txt"
run_import "$SOURCE_ROOT"
root_state=$(find "$SOURCE_ROOT/.dl/.state" -name 'job.*.state' -print -quit)
[[ -n "$root_state" ]]
! grep -q '^target=uuid:ROOT-UUID-000
status_output=$(env PATH="$MOCK_BIN:$PATH" IMPORT_SRC_DIR="$SOURCE" "$SCRIPT" --status)
[[ "$status_output" == *"completed"* ]]

# Force an rsync interruption. The state must remain resumable and pin the UUID.
SOURCE2="$TMP/source-two"
mkdir -p "$SOURCE2"
printf 'collision\n' > "$REMOTE_BASE/disk-b/downloads/resume file.txt"
printf 'resume this payload\n' > "$SOURCE2/resume file.txt"
touch -d '2 minutes ago' -- "$SOURCE2/resume file.txt"
set +e
run_import "$SOURCE2" MOCK_RSYNC_FAIL=1
rc=$?
set -e
[[ $rc -ne 0 ]]
state_file2=$(find "$SOURCE2/.dl/.state" -maxdepth 1 -name 'job.*.state' -print -quit)
[[ -n "$state_file2" ]]
grep -q '^status=transferring$' "$state_file2"
grep -q '^target=uuid:UUID-A-1111 UUID-based recovery must find the same volume.
mv "$REMOTE_BASE/disk-a" "$REMOTE_BASE/renamed-disk"
run_import "$SOURCE2"
[[ -f "$REMOTE_BASE/renamed-disk/downloads/resume file.txt" ]]
[[ ! -e "$REMOTE_BASE/renamed-disk/.dl-import/staging/$(basename "$state_file2" .state)/stale.tmp" ]]
grep -q '^target=uuid:UUID-A-1111$' "$state_file2"
grep -q '^status=completed$' "$state_file2"

# Legacy name-based state migrates to UUID; a legacy verified job is checked
# at the old final destination rather than being blindly copied to staging.
SOURCE3="$TMP/source-three"
mkdir -p "$SOURCE3/.dl/job.legacy001" "$SOURCE3/.dl/.state"
printf 'legacy payload\n' > "$SOURCE3/.dl/job.legacy001/legacy.txt"
mkdir -p "$REMOTE_BASE/renamed-disk/downloads"
cp "$SOURCE3/.dl/job.legacy001/legacy.txt" "$REMOTE_BASE/renamed-disk/downloads/legacy.txt"
printf 'verified\n' > "$SOURCE3/.dl/.state/job.legacy001.status"
printf 'renamed-disk\n' > "$SOURCE3/.dl/.state/job.legacy001.target"
env PATH="$MOCK_BIN:$PATH" \
    REMOTE=user@raspberry REMOTE_BASE="$REMOTE_BASE" REMOTE_DOWNLOAD_DIR=downloads \
    RESERVE_BYTES=1000 KEEP_LOCAL=1 PARANOID_VERIFY=1 IMPORT_SRC_DIR="$SOURCE3" \
    "$SCRIPT"
grep -q '^status=completed$' "$SOURCE3/.dl/.state/job.legacy001.state"
grep -q '^target=uuid:UUID-A-1111$' "$SOURCE3/.dl/.state/job.legacy001.state"

# Interrupt a multi-object publication after its first rename. Recovery must
# recognize the already-published object and finish the remaining one.
SOURCE4="$TMP/source-four"
mkdir -p "$SOURCE4/.dl/job.multi001" "$SOURCE4/.dl/.state"
printf 'first item\n' > "$SOURCE4/.dl/job.multi001/first item.txt"
printf 'second item\n' > "$SOURCE4/.dl/job.multi001/second item.txt"
printf 'version=1\nstatus=ready\ntarget=\n' > "$SOURCE4/.dl/.state/job.multi001.state"
set +e
env PATH="$MOCK_BIN:$PATH" \
    REMOTE=user@raspberry REMOTE_BASE="$REMOTE_BASE" REMOTE_DOWNLOAD_DIR=downloads \
    RESERVE_BYTES=1000 KEEP_LOCAL=1 PARANOID_VERIFY=1 IMPORT_SRC_DIR="$SOURCE4" \
    MOCK_MV_FAIL_ONCE=1 MOCK_MV_MARKER="$TMP/mv-marker" "$SCRIPT"
rc=$?
set -e
[[ $rc -ne 0 ]]
grep -q '^status=publishing$' "$SOURCE4/.dl/.state/job.multi001.state"
publish_disk=$(grep '^target=' "$SOURCE4/.dl/.state/job.multi001.state" | cut -d= -f2- | sed 's/^uuid://')
publish_mount=$(find "$REMOTE_BASE" -mindepth 1 -maxdepth 1 -type d ! -name not-a-mount -print | while read -r d; do [[ "$(cat "$d/.uuid" 2>/dev/null || true)" == "$publish_disk" ]] && { printf '%s' "$d"; break; }; done)
[[ -n "$publish_mount" ]]
[[ -e "$publish_mount/downloads/first item.txt" || -e "$publish_mount/downloads/second item.txt" ]]

env PATH="$MOCK_BIN:$PATH" \
    REMOTE=user@raspberry REMOTE_BASE="$REMOTE_BASE" REMOTE_DOWNLOAD_DIR=downloads \
    RESERVE_BYTES=1000 KEEP_LOCAL=0 PARANOID_VERIFY=1 IMPORT_SRC_DIR="$SOURCE4" "$SCRIPT"
[[ ! -e "$SOURCE4/.dl/job.multi001" ]]
[[ ! -e "$SOURCE4/.dl/.state/job.multi001.state" ]]
grep -q 'first item' "$publish_mount/downloads/first item.txt"
grep -q 'second item' "$publish_mount/downloads/second item.txt"

# A completed job whose UUID is offline must not cause local deletion.
SOURCE5="$TMP/source-five"
mkdir -p "$SOURCE5/.dl/job.offline001" "$SOURCE5/.dl/.state"
printf 'keep me until the disk returns\n' > "$SOURCE5/.dl/job.offline001/offline.txt"
printf 'version=1\nstatus=completed\ntarget=uuid:UUID-B-2222\n' > "$SOURCE5/.dl/.state/job.offline001.state"
mv "$REMOTE_BASE/disk-b" "$TMP/disk-b-offline"
set +e
env PATH="$MOCK_BIN:$PATH" \
    REMOTE=user@raspberry REMOTE_BASE="$REMOTE_BASE" REMOTE_DOWNLOAD_DIR=downloads \
    RESERVE_BYTES=1000 KEEP_LOCAL=0 PARANOID_VERIFY=1 IMPORT_SRC_DIR="$SOURCE5" "$SCRIPT"
rc=$?
set -e
[[ $rc -ne 0 ]]
[[ -f "$SOURCE5/.dl/job.offline001/offline.txt" ]]
mv "$TMP/disk-b-offline" "$REMOTE_BASE/disk-b"

printf 'All integration tests passed.\n'
 "$root_state"
grep -q '^target=uuid:UUID-A-1111
status_output=$(env PATH="$MOCK_BIN:$PATH" IMPORT_SRC_DIR="$SOURCE" "$SCRIPT" --status)
[[ "$status_output" == *"completed"* ]]

# Force an rsync interruption. The state must remain resumable and pin the UUID.
SOURCE2="$TMP/source-two"
mkdir -p "$SOURCE2"
printf 'collision\n' > "$REMOTE_BASE/disk-b/downloads/resume file.txt"
printf 'resume this payload\n' > "$SOURCE2/resume file.txt"
touch -d '2 minutes ago' -- "$SOURCE2/resume file.txt"
set +e
run_import "$SOURCE2" MOCK_RSYNC_FAIL=1
rc=$?
set -e
[[ $rc -ne 0 ]]
state_file2=$(find "$SOURCE2/.dl/.state" -maxdepth 1 -name 'job.*.state' -print -quit)
[[ -n "$state_file2" ]]
grep -q '^status=transferring$' "$state_file2"
grep -q '^target=uuid:UUID-A-1111$' "$state_file2"

# Rename the mount directory. UUID-based recovery must find the same volume.
mv "$REMOTE_BASE/disk-a" "$REMOTE_BASE/renamed-disk"
run_import "$SOURCE2"
[[ -f "$REMOTE_BASE/renamed-disk/downloads/resume file.txt" ]]
grep -q '^target=uuid:UUID-A-1111$' "$state_file2"
grep -q '^status=completed$' "$state_file2"

# Legacy name-based state migrates to UUID; a legacy verified job is checked
# at the old final destination rather than being blindly copied to staging.
SOURCE3="$TMP/source-three"
mkdir -p "$SOURCE3/.dl/job.legacy001" "$SOURCE3/.dl/.state"
printf 'legacy payload\n' > "$SOURCE3/.dl/job.legacy001/legacy.txt"
mkdir -p "$REMOTE_BASE/renamed-disk/downloads"
cp "$SOURCE3/.dl/job.legacy001/legacy.txt" "$REMOTE_BASE/renamed-disk/downloads/legacy.txt"
printf 'verified\n' > "$SOURCE3/.dl/.state/job.legacy001.status"
printf 'renamed-disk\n' > "$SOURCE3/.dl/.state/job.legacy001.target"
env PATH="$MOCK_BIN:$PATH" \
    REMOTE=user@raspberry REMOTE_BASE="$REMOTE_BASE" REMOTE_DOWNLOAD_DIR=downloads \
    RESERVE_BYTES=1000 KEEP_LOCAL=1 PARANOID_VERIFY=1 IMPORT_SRC_DIR="$SOURCE3" \
    "$SCRIPT"
grep -q '^status=completed$' "$SOURCE3/.dl/.state/job.legacy001.state"
grep -q '^target=uuid:UUID-A-1111$' "$SOURCE3/.dl/.state/job.legacy001.state"

# Interrupt a multi-object publication after its first rename. Recovery must
# recognize the already-published object and finish the remaining one.
SOURCE4="$TMP/source-four"
mkdir -p "$SOURCE4/.dl/job.multi001" "$SOURCE4/.dl/.state"
printf 'first item\n' > "$SOURCE4/.dl/job.multi001/first item.txt"
printf 'second item\n' > "$SOURCE4/.dl/job.multi001/second item.txt"
printf 'version=1\nstatus=ready\ntarget=\n' > "$SOURCE4/.dl/.state/job.multi001.state"
set +e
env PATH="$MOCK_BIN:$PATH" \
    REMOTE=user@raspberry REMOTE_BASE="$REMOTE_BASE" REMOTE_DOWNLOAD_DIR=downloads \
    RESERVE_BYTES=1000 KEEP_LOCAL=1 PARANOID_VERIFY=1 IMPORT_SRC_DIR="$SOURCE4" \
    MOCK_MV_FAIL_ONCE=1 MOCK_MV_MARKER="$TMP/mv-marker" "$SCRIPT"
rc=$?
set -e
[[ $rc -ne 0 ]]
grep -q '^status=publishing$' "$SOURCE4/.dl/.state/job.multi001.state"
publish_disk=$(grep '^target=' "$SOURCE4/.dl/.state/job.multi001.state" | cut -d= -f2- | sed 's/^uuid://')
publish_mount=$(find "$REMOTE_BASE" -mindepth 1 -maxdepth 1 -type d ! -name not-a-mount -print | while read -r d; do [[ "$(cat "$d/.uuid" 2>/dev/null || true)" == "$publish_disk" ]] && { printf '%s' "$d"; break; }; done)
[[ -n "$publish_mount" ]]
[[ -e "$publish_mount/downloads/first item.txt" || -e "$publish_mount/downloads/second item.txt" ]]

env PATH="$MOCK_BIN:$PATH" \
    REMOTE=user@raspberry REMOTE_BASE="$REMOTE_BASE" REMOTE_DOWNLOAD_DIR=downloads \
    RESERVE_BYTES=1000 KEEP_LOCAL=0 PARANOID_VERIFY=1 IMPORT_SRC_DIR="$SOURCE4" "$SCRIPT"
[[ ! -e "$SOURCE4/.dl/job.multi001" ]]
[[ ! -e "$SOURCE4/.dl/.state/job.multi001.state" ]]
grep -q 'first item' "$publish_mount/downloads/first item.txt"
grep -q 'second item' "$publish_mount/downloads/second item.txt"

# A completed job whose UUID is offline must not cause local deletion.
SOURCE5="$TMP/source-five"
mkdir -p "$SOURCE5/.dl/job.offline001" "$SOURCE5/.dl/.state"
printf 'keep me until the disk returns\n' > "$SOURCE5/.dl/job.offline001/offline.txt"
printf 'version=1\nstatus=completed\ntarget=uuid:UUID-B-2222\n' > "$SOURCE5/.dl/.state/job.offline001.state"
mv "$REMOTE_BASE/disk-b" "$TMP/disk-b-offline"
set +e
env PATH="$MOCK_BIN:$PATH" \
    REMOTE=user@raspberry REMOTE_BASE="$REMOTE_BASE" REMOTE_DOWNLOAD_DIR=downloads \
    RESERVE_BYTES=1000 KEEP_LOCAL=0 PARANOID_VERIFY=1 IMPORT_SRC_DIR="$SOURCE5" "$SCRIPT"
rc=$?
set -e
[[ $rc -ne 0 ]]
[[ -f "$SOURCE5/.dl/job.offline001/offline.txt" ]]
mv "$TMP/disk-b-offline" "$REMOTE_BASE/disk-b"

printf 'All integration tests passed.\n'
 "$root_state"

# Nested symlinks are rejected before moving the original directory into .dl.
SOURCE_LINK="$TMP/source-link"
mkdir -p "$SOURCE_LINK/unsafe-tree"
printf 'keep source\n' > "$SOURCE_LINK/unsafe-tree/inside.txt"
ln -s "$TMP" "$SOURCE_LINK/unsafe-tree/external"
touch -d '2 minutes ago' "$SOURCE_LINK/unsafe-tree/inside.txt" "$SOURCE_LINK/unsafe-tree"
touch -h -d '2 minutes ago' "$SOURCE_LINK/unsafe-tree/external"
set +e
run_import "$SOURCE_LINK"
rc=$?
set -e
[[ $rc -ne 0 ]]
[[ -L "$SOURCE_LINK/unsafe-tree/external" ]]
[[ -f "$SOURCE_LINK/unsafe-tree/inside.txt" ]]
[[ ! -d "$SOURCE_LINK/.dl/job."* ]]

# A downloading job with already-moved payload is recovered as ready.
SOURCE_RECOVER="$TMP/source-downloading"
mkdir -p "$SOURCE_RECOVER/.dl/job.interrupted001" "$SOURCE_RECOVER/.dl/.state"
printf 'moved before crash\n' > "$SOURCE_RECOVER/.dl/job.interrupted001/recovered.txt"
printf 'version=1\nstatus=downloading\ntarget=\n' > "$SOURCE_RECOVER/.dl/.state/job.interrupted001.state"
env PATH="$MOCK_BIN:$PATH" REMOTE=user@raspberry REMOTE_BASE="$REMOTE_BASE" \
    REMOTE_DOWNLOAD_DIR=downloads RESERVE_BYTES=1000 KEEP_LOCAL=1 PARANOID_VERIFY=1 \
    IMPORT_SRC_DIR="$SOURCE_RECOVER" "$SCRIPT"
grep -q '^status=completed
status_output=$(env PATH="$MOCK_BIN:$PATH" IMPORT_SRC_DIR="$SOURCE" "$SCRIPT" --status)
[[ "$status_output" == *"completed"* ]]

# Force an rsync interruption. The state must remain resumable and pin the UUID.
SOURCE2="$TMP/source-two"
mkdir -p "$SOURCE2"
printf 'collision\n' > "$REMOTE_BASE/disk-b/downloads/resume file.txt"
printf 'resume this payload\n' > "$SOURCE2/resume file.txt"
touch -d '2 minutes ago' -- "$SOURCE2/resume file.txt"
set +e
run_import "$SOURCE2" MOCK_RSYNC_FAIL=1
rc=$?
set -e
[[ $rc -ne 0 ]]
state_file2=$(find "$SOURCE2/.dl/.state" -maxdepth 1 -name 'job.*.state' -print -quit)
[[ -n "$state_file2" ]]
grep -q '^status=transferring$' "$state_file2"
grep -q '^target=uuid:UUID-A-1111$' "$state_file2"

# Rename the mount directory. UUID-based recovery must find the same volume.
mv "$REMOTE_BASE/disk-a" "$REMOTE_BASE/renamed-disk"
run_import "$SOURCE2"
[[ -f "$REMOTE_BASE/renamed-disk/downloads/resume file.txt" ]]
grep -q '^target=uuid:UUID-A-1111$' "$state_file2"
grep -q '^status=completed$' "$state_file2"

# Legacy name-based state migrates to UUID; a legacy verified job is checked
# at the old final destination rather than being blindly copied to staging.
SOURCE3="$TMP/source-three"
mkdir -p "$SOURCE3/.dl/job.legacy001" "$SOURCE3/.dl/.state"
printf 'legacy payload\n' > "$SOURCE3/.dl/job.legacy001/legacy.txt"
mkdir -p "$REMOTE_BASE/renamed-disk/downloads"
cp "$SOURCE3/.dl/job.legacy001/legacy.txt" "$REMOTE_BASE/renamed-disk/downloads/legacy.txt"
printf 'verified\n' > "$SOURCE3/.dl/.state/job.legacy001.status"
printf 'renamed-disk\n' > "$SOURCE3/.dl/.state/job.legacy001.target"
env PATH="$MOCK_BIN:$PATH" \
    REMOTE=user@raspberry REMOTE_BASE="$REMOTE_BASE" REMOTE_DOWNLOAD_DIR=downloads \
    RESERVE_BYTES=1000 KEEP_LOCAL=1 PARANOID_VERIFY=1 IMPORT_SRC_DIR="$SOURCE3" \
    "$SCRIPT"
grep -q '^status=completed$' "$SOURCE3/.dl/.state/job.legacy001.state"
grep -q '^target=uuid:UUID-A-1111$' "$SOURCE3/.dl/.state/job.legacy001.state"

# Interrupt a multi-object publication after its first rename. Recovery must
# recognize the already-published object and finish the remaining one.
SOURCE4="$TMP/source-four"
mkdir -p "$SOURCE4/.dl/job.multi001" "$SOURCE4/.dl/.state"
printf 'first item\n' > "$SOURCE4/.dl/job.multi001/first item.txt"
printf 'second item\n' > "$SOURCE4/.dl/job.multi001/second item.txt"
printf 'version=1\nstatus=ready\ntarget=\n' > "$SOURCE4/.dl/.state/job.multi001.state"
set +e
env PATH="$MOCK_BIN:$PATH" \
    REMOTE=user@raspberry REMOTE_BASE="$REMOTE_BASE" REMOTE_DOWNLOAD_DIR=downloads \
    RESERVE_BYTES=1000 KEEP_LOCAL=1 PARANOID_VERIFY=1 IMPORT_SRC_DIR="$SOURCE4" \
    MOCK_MV_FAIL_ONCE=1 MOCK_MV_MARKER="$TMP/mv-marker" "$SCRIPT"
rc=$?
set -e
[[ $rc -ne 0 ]]
grep -q '^status=publishing$' "$SOURCE4/.dl/.state/job.multi001.state"
publish_disk=$(grep '^target=' "$SOURCE4/.dl/.state/job.multi001.state" | cut -d= -f2- | sed 's/^uuid://')
publish_mount=$(find "$REMOTE_BASE" -mindepth 1 -maxdepth 1 -type d ! -name not-a-mount -print | while read -r d; do [[ "$(cat "$d/.uuid" 2>/dev/null || true)" == "$publish_disk" ]] && { printf '%s' "$d"; break; }; done)
[[ -n "$publish_mount" ]]
[[ -e "$publish_mount/downloads/first item.txt" || -e "$publish_mount/downloads/second item.txt" ]]

env PATH="$MOCK_BIN:$PATH" \
    REMOTE=user@raspberry REMOTE_BASE="$REMOTE_BASE" REMOTE_DOWNLOAD_DIR=downloads \
    RESERVE_BYTES=1000 KEEP_LOCAL=0 PARANOID_VERIFY=1 IMPORT_SRC_DIR="$SOURCE4" "$SCRIPT"
[[ ! -e "$SOURCE4/.dl/job.multi001" ]]
[[ ! -e "$SOURCE4/.dl/.state/job.multi001.state" ]]
grep -q 'first item' "$publish_mount/downloads/first item.txt"
grep -q 'second item' "$publish_mount/downloads/second item.txt"

# A completed job whose UUID is offline must not cause local deletion.
SOURCE5="$TMP/source-five"
mkdir -p "$SOURCE5/.dl/job.offline001" "$SOURCE5/.dl/.state"
printf 'keep me until the disk returns\n' > "$SOURCE5/.dl/job.offline001/offline.txt"
printf 'version=1\nstatus=completed\ntarget=uuid:UUID-B-2222\n' > "$SOURCE5/.dl/.state/job.offline001.state"
mv "$REMOTE_BASE/disk-b" "$TMP/disk-b-offline"
set +e
env PATH="$MOCK_BIN:$PATH" \
    REMOTE=user@raspberry REMOTE_BASE="$REMOTE_BASE" REMOTE_DOWNLOAD_DIR=downloads \
    RESERVE_BYTES=1000 KEEP_LOCAL=0 PARANOID_VERIFY=1 IMPORT_SRC_DIR="$SOURCE5" "$SCRIPT"
rc=$?
set -e
[[ $rc -ne 0 ]]
[[ -f "$SOURCE5/.dl/job.offline001/offline.txt" ]]
mv "$TMP/disk-b-offline" "$REMOTE_BASE/disk-b"

printf 'All integration tests passed.\n'
 "$SOURCE_RECOVER/.dl/.state/job.interrupted001.state"

# The status command is local-only and reports the versioned single-file state.
status_output=$(env PATH="$MOCK_BIN:$PATH" IMPORT_SRC_DIR="$SOURCE" "$SCRIPT" --status)
[[ "$status_output" == *"completed"* ]]

# Force an rsync interruption. The state must remain resumable and pin the UUID.
SOURCE2="$TMP/source-two"
mkdir -p "$SOURCE2"
printf 'collision\n' > "$REMOTE_BASE/disk-b/downloads/resume file.txt"
printf 'resume this payload\n' > "$SOURCE2/resume file.txt"
touch -d '2 minutes ago' -- "$SOURCE2/resume file.txt"
set +e
run_import "$SOURCE2" MOCK_RSYNC_FAIL=1
rc=$?
set -e
[[ $rc -ne 0 ]]
state_file2=$(find "$SOURCE2/.dl/.state" -maxdepth 1 -name 'job.*.state' -print -quit)
[[ -n "$state_file2" ]]
grep -q '^status=transferring$' "$state_file2"
grep -q '^target=uuid:UUID-A-1111$' "$state_file2"

# Rename the mount directory. UUID-based recovery must find the same volume.
mv "$REMOTE_BASE/disk-a" "$REMOTE_BASE/renamed-disk"
run_import "$SOURCE2"
[[ -f "$REMOTE_BASE/renamed-disk/downloads/resume file.txt" ]]
grep -q '^target=uuid:UUID-A-1111$' "$state_file2"
grep -q '^status=completed$' "$state_file2"

# Legacy name-based state migrates to UUID; a legacy verified job is checked
# at the old final destination rather than being blindly copied to staging.
SOURCE3="$TMP/source-three"
mkdir -p "$SOURCE3/.dl/job.legacy001" "$SOURCE3/.dl/.state"
printf 'legacy payload\n' > "$SOURCE3/.dl/job.legacy001/legacy.txt"
mkdir -p "$REMOTE_BASE/renamed-disk/downloads"
cp "$SOURCE3/.dl/job.legacy001/legacy.txt" "$REMOTE_BASE/renamed-disk/downloads/legacy.txt"
printf 'verified\n' > "$SOURCE3/.dl/.state/job.legacy001.status"
printf 'renamed-disk\n' > "$SOURCE3/.dl/.state/job.legacy001.target"
env PATH="$MOCK_BIN:$PATH" \
    REMOTE=user@raspberry REMOTE_BASE="$REMOTE_BASE" REMOTE_DOWNLOAD_DIR=downloads \
    RESERVE_BYTES=1000 KEEP_LOCAL=1 PARANOID_VERIFY=1 IMPORT_SRC_DIR="$SOURCE3" \
    "$SCRIPT"
grep -q '^status=completed$' "$SOURCE3/.dl/.state/job.legacy001.state"
grep -q '^target=uuid:UUID-A-1111$' "$SOURCE3/.dl/.state/job.legacy001.state"

# Interrupt a multi-object publication after its first rename. Recovery must
# recognize the already-published object and finish the remaining one.
SOURCE4="$TMP/source-four"
mkdir -p "$SOURCE4/.dl/job.multi001" "$SOURCE4/.dl/.state"
printf 'first item\n' > "$SOURCE4/.dl/job.multi001/first item.txt"
printf 'second item\n' > "$SOURCE4/.dl/job.multi001/second item.txt"
printf 'version=1\nstatus=ready\ntarget=\n' > "$SOURCE4/.dl/.state/job.multi001.state"
set +e
env PATH="$MOCK_BIN:$PATH" \
    REMOTE=user@raspberry REMOTE_BASE="$REMOTE_BASE" REMOTE_DOWNLOAD_DIR=downloads \
    RESERVE_BYTES=1000 KEEP_LOCAL=1 PARANOID_VERIFY=1 IMPORT_SRC_DIR="$SOURCE4" \
    MOCK_MV_FAIL_ONCE=1 MOCK_MV_MARKER="$TMP/mv-marker" "$SCRIPT"
rc=$?
set -e
[[ $rc -ne 0 ]]
grep -q '^status=publishing$' "$SOURCE4/.dl/.state/job.multi001.state"
publish_disk=$(grep '^target=' "$SOURCE4/.dl/.state/job.multi001.state" | cut -d= -f2- | sed 's/^uuid://')
publish_mount=$(find "$REMOTE_BASE" -mindepth 1 -maxdepth 1 -type d ! -name not-a-mount -print | while read -r d; do [[ "$(cat "$d/.uuid" 2>/dev/null || true)" == "$publish_disk" ]] && { printf '%s' "$d"; break; }; done)
[[ -n "$publish_mount" ]]
[[ -e "$publish_mount/downloads/first item.txt" || -e "$publish_mount/downloads/second item.txt" ]]

env PATH="$MOCK_BIN:$PATH" \
    REMOTE=user@raspberry REMOTE_BASE="$REMOTE_BASE" REMOTE_DOWNLOAD_DIR=downloads \
    RESERVE_BYTES=1000 KEEP_LOCAL=0 PARANOID_VERIFY=1 IMPORT_SRC_DIR="$SOURCE4" "$SCRIPT"
[[ ! -e "$SOURCE4/.dl/job.multi001" ]]
[[ ! -e "$SOURCE4/.dl/.state/job.multi001.state" ]]
grep -q 'first item' "$publish_mount/downloads/first item.txt"
grep -q 'second item' "$publish_mount/downloads/second item.txt"

# A completed job whose UUID is offline must not cause local deletion.
SOURCE5="$TMP/source-five"
mkdir -p "$SOURCE5/.dl/job.offline001" "$SOURCE5/.dl/.state"
printf 'keep me until the disk returns\n' > "$SOURCE5/.dl/job.offline001/offline.txt"
printf 'version=1\nstatus=completed\ntarget=uuid:UUID-B-2222\n' > "$SOURCE5/.dl/.state/job.offline001.state"
mv "$REMOTE_BASE/disk-b" "$TMP/disk-b-offline"
set +e
env PATH="$MOCK_BIN:$PATH" \
    REMOTE=user@raspberry REMOTE_BASE="$REMOTE_BASE" REMOTE_DOWNLOAD_DIR=downloads \
    RESERVE_BYTES=1000 KEEP_LOCAL=0 PARANOID_VERIFY=1 IMPORT_SRC_DIR="$SOURCE5" "$SCRIPT"
rc=$?
set -e
[[ $rc -ne 0 ]]
[[ -f "$SOURCE5/.dl/job.offline001/offline.txt" ]]
mv "$TMP/disk-b-offline" "$REMOTE_BASE/disk-b"

printf 'All integration tests passed.\n'
 "$state_file2"
# A stale extra file from a previous failed verification must be removed by --delete.
mkdir -p "$REMOTE_BASE/disk-a/.dl-import/staging/$(basename "$(dirname "$state_file2")")"
printf 'stale staging data\n' > "$REMOTE_BASE/disk-a/.dl-import/staging/$(basename "$(dirname "$state_file2")")/stale.tmp"

# Rename the mount directory. UUID-based recovery must find the same volume.
mv "$REMOTE_BASE/disk-a" "$REMOTE_BASE/renamed-disk"
run_import "$SOURCE2"
[[ -f "$REMOTE_BASE/renamed-disk/downloads/resume file.txt" ]]
grep -q '^target=uuid:UUID-A-1111$' "$state_file2"
grep -q '^status=completed$' "$state_file2"

# Legacy name-based state migrates to UUID; a legacy verified job is checked
# at the old final destination rather than being blindly copied to staging.
SOURCE3="$TMP/source-three"
mkdir -p "$SOURCE3/.dl/job.legacy001" "$SOURCE3/.dl/.state"
printf 'legacy payload\n' > "$SOURCE3/.dl/job.legacy001/legacy.txt"
mkdir -p "$REMOTE_BASE/renamed-disk/downloads"
cp "$SOURCE3/.dl/job.legacy001/legacy.txt" "$REMOTE_BASE/renamed-disk/downloads/legacy.txt"
printf 'verified\n' > "$SOURCE3/.dl/.state/job.legacy001.status"
printf 'renamed-disk\n' > "$SOURCE3/.dl/.state/job.legacy001.target"
env PATH="$MOCK_BIN:$PATH" \
    REMOTE=user@raspberry REMOTE_BASE="$REMOTE_BASE" REMOTE_DOWNLOAD_DIR=downloads \
    RESERVE_BYTES=1000 KEEP_LOCAL=1 PARANOID_VERIFY=1 IMPORT_SRC_DIR="$SOURCE3" \
    "$SCRIPT"
grep -q '^status=completed$' "$SOURCE3/.dl/.state/job.legacy001.state"
grep -q '^target=uuid:UUID-A-1111$' "$SOURCE3/.dl/.state/job.legacy001.state"

# Interrupt a multi-object publication after its first rename. Recovery must
# recognize the already-published object and finish the remaining one.
SOURCE4="$TMP/source-four"
mkdir -p "$SOURCE4/.dl/job.multi001" "$SOURCE4/.dl/.state"
printf 'first item\n' > "$SOURCE4/.dl/job.multi001/first item.txt"
printf 'second item\n' > "$SOURCE4/.dl/job.multi001/second item.txt"
printf 'version=1\nstatus=ready\ntarget=\n' > "$SOURCE4/.dl/.state/job.multi001.state"
set +e
env PATH="$MOCK_BIN:$PATH" \
    REMOTE=user@raspberry REMOTE_BASE="$REMOTE_BASE" REMOTE_DOWNLOAD_DIR=downloads \
    RESERVE_BYTES=1000 KEEP_LOCAL=1 PARANOID_VERIFY=1 IMPORT_SRC_DIR="$SOURCE4" \
    MOCK_MV_FAIL_ONCE=1 MOCK_MV_MARKER="$TMP/mv-marker" "$SCRIPT"
rc=$?
set -e
[[ $rc -ne 0 ]]
grep -q '^status=publishing$' "$SOURCE4/.dl/.state/job.multi001.state"
publish_disk=$(grep '^target=' "$SOURCE4/.dl/.state/job.multi001.state" | cut -d= -f2- | sed 's/^uuid://')
publish_mount=$(find "$REMOTE_BASE" -mindepth 1 -maxdepth 1 -type d ! -name not-a-mount -print | while read -r d; do [[ "$(cat "$d/.uuid" 2>/dev/null || true)" == "$publish_disk" ]] && { printf '%s' "$d"; break; }; done)
[[ -n "$publish_mount" ]]
[[ -e "$publish_mount/downloads/first item.txt" || -e "$publish_mount/downloads/second item.txt" ]]

env PATH="$MOCK_BIN:$PATH" \
    REMOTE=user@raspberry REMOTE_BASE="$REMOTE_BASE" REMOTE_DOWNLOAD_DIR=downloads \
    RESERVE_BYTES=1000 KEEP_LOCAL=0 PARANOID_VERIFY=1 IMPORT_SRC_DIR="$SOURCE4" "$SCRIPT"
[[ ! -e "$SOURCE4/.dl/job.multi001" ]]
[[ ! -e "$SOURCE4/.dl/.state/job.multi001.state" ]]
grep -q 'first item' "$publish_mount/downloads/first item.txt"
grep -q 'second item' "$publish_mount/downloads/second item.txt"

# A completed job whose UUID is offline must not cause local deletion.
SOURCE5="$TMP/source-five"
mkdir -p "$SOURCE5/.dl/job.offline001" "$SOURCE5/.dl/.state"
printf 'keep me until the disk returns\n' > "$SOURCE5/.dl/job.offline001/offline.txt"
printf 'version=1\nstatus=completed\ntarget=uuid:UUID-B-2222\n' > "$SOURCE5/.dl/.state/job.offline001.state"
mv "$REMOTE_BASE/disk-b" "$TMP/disk-b-offline"
set +e
env PATH="$MOCK_BIN:$PATH" \
    REMOTE=user@raspberry REMOTE_BASE="$REMOTE_BASE" REMOTE_DOWNLOAD_DIR=downloads \
    RESERVE_BYTES=1000 KEEP_LOCAL=0 PARANOID_VERIFY=1 IMPORT_SRC_DIR="$SOURCE5" "$SCRIPT"
rc=$?
set -e
[[ $rc -ne 0 ]]
[[ -f "$SOURCE5/.dl/job.offline001/offline.txt" ]]
mv "$TMP/disk-b-offline" "$REMOTE_BASE/disk-b"

printf 'All integration tests passed.\n'
 "$root_state"
grep -q '^target=uuid:UUID-A-1111
status_output=$(env PATH="$MOCK_BIN:$PATH" IMPORT_SRC_DIR="$SOURCE" "$SCRIPT" --status)
[[ "$status_output" == *"completed"* ]]

# Force an rsync interruption. The state must remain resumable and pin the UUID.
SOURCE2="$TMP/source-two"
mkdir -p "$SOURCE2"
printf 'collision\n' > "$REMOTE_BASE/disk-b/downloads/resume file.txt"
printf 'resume this payload\n' > "$SOURCE2/resume file.txt"
touch -d '2 minutes ago' -- "$SOURCE2/resume file.txt"
set +e
run_import "$SOURCE2" MOCK_RSYNC_FAIL=1
rc=$?
set -e
[[ $rc -ne 0 ]]
state_file2=$(find "$SOURCE2/.dl/.state" -maxdepth 1 -name 'job.*.state' -print -quit)
[[ -n "$state_file2" ]]
grep -q '^status=transferring$' "$state_file2"
grep -q '^target=uuid:UUID-A-1111$' "$state_file2"

# Rename the mount directory. UUID-based recovery must find the same volume.
mv "$REMOTE_BASE/disk-a" "$REMOTE_BASE/renamed-disk"
run_import "$SOURCE2"
[[ -f "$REMOTE_BASE/renamed-disk/downloads/resume file.txt" ]]
grep -q '^target=uuid:UUID-A-1111$' "$state_file2"
grep -q '^status=completed$' "$state_file2"

# Legacy name-based state migrates to UUID; a legacy verified job is checked
# at the old final destination rather than being blindly copied to staging.
SOURCE3="$TMP/source-three"
mkdir -p "$SOURCE3/.dl/job.legacy001" "$SOURCE3/.dl/.state"
printf 'legacy payload\n' > "$SOURCE3/.dl/job.legacy001/legacy.txt"
mkdir -p "$REMOTE_BASE/renamed-disk/downloads"
cp "$SOURCE3/.dl/job.legacy001/legacy.txt" "$REMOTE_BASE/renamed-disk/downloads/legacy.txt"
printf 'verified\n' > "$SOURCE3/.dl/.state/job.legacy001.status"
printf 'renamed-disk\n' > "$SOURCE3/.dl/.state/job.legacy001.target"
env PATH="$MOCK_BIN:$PATH" \
    REMOTE=user@raspberry REMOTE_BASE="$REMOTE_BASE" REMOTE_DOWNLOAD_DIR=downloads \
    RESERVE_BYTES=1000 KEEP_LOCAL=1 PARANOID_VERIFY=1 IMPORT_SRC_DIR="$SOURCE3" \
    "$SCRIPT"
grep -q '^status=completed$' "$SOURCE3/.dl/.state/job.legacy001.state"
grep -q '^target=uuid:UUID-A-1111$' "$SOURCE3/.dl/.state/job.legacy001.state"

# Interrupt a multi-object publication after its first rename. Recovery must
# recognize the already-published object and finish the remaining one.
SOURCE4="$TMP/source-four"
mkdir -p "$SOURCE4/.dl/job.multi001" "$SOURCE4/.dl/.state"
printf 'first item\n' > "$SOURCE4/.dl/job.multi001/first item.txt"
printf 'second item\n' > "$SOURCE4/.dl/job.multi001/second item.txt"
printf 'version=1\nstatus=ready\ntarget=\n' > "$SOURCE4/.dl/.state/job.multi001.state"
set +e
env PATH="$MOCK_BIN:$PATH" \
    REMOTE=user@raspberry REMOTE_BASE="$REMOTE_BASE" REMOTE_DOWNLOAD_DIR=downloads \
    RESERVE_BYTES=1000 KEEP_LOCAL=1 PARANOID_VERIFY=1 IMPORT_SRC_DIR="$SOURCE4" \
    MOCK_MV_FAIL_ONCE=1 MOCK_MV_MARKER="$TMP/mv-marker" "$SCRIPT"
rc=$?
set -e
[[ $rc -ne 0 ]]
grep -q '^status=publishing$' "$SOURCE4/.dl/.state/job.multi001.state"
publish_disk=$(grep '^target=' "$SOURCE4/.dl/.state/job.multi001.state" | cut -d= -f2- | sed 's/^uuid://')
publish_mount=$(find "$REMOTE_BASE" -mindepth 1 -maxdepth 1 -type d ! -name not-a-mount -print | while read -r d; do [[ "$(cat "$d/.uuid" 2>/dev/null || true)" == "$publish_disk" ]] && { printf '%s' "$d"; break; }; done)
[[ -n "$publish_mount" ]]
[[ -e "$publish_mount/downloads/first item.txt" || -e "$publish_mount/downloads/second item.txt" ]]

env PATH="$MOCK_BIN:$PATH" \
    REMOTE=user@raspberry REMOTE_BASE="$REMOTE_BASE" REMOTE_DOWNLOAD_DIR=downloads \
    RESERVE_BYTES=1000 KEEP_LOCAL=0 PARANOID_VERIFY=1 IMPORT_SRC_DIR="$SOURCE4" "$SCRIPT"
[[ ! -e "$SOURCE4/.dl/job.multi001" ]]
[[ ! -e "$SOURCE4/.dl/.state/job.multi001.state" ]]
grep -q 'first item' "$publish_mount/downloads/first item.txt"
grep -q 'second item' "$publish_mount/downloads/second item.txt"

# A completed job whose UUID is offline must not cause local deletion.
SOURCE5="$TMP/source-five"
mkdir -p "$SOURCE5/.dl/job.offline001" "$SOURCE5/.dl/.state"
printf 'keep me until the disk returns\n' > "$SOURCE5/.dl/job.offline001/offline.txt"
printf 'version=1\nstatus=completed\ntarget=uuid:UUID-B-2222\n' > "$SOURCE5/.dl/.state/job.offline001.state"
mv "$REMOTE_BASE/disk-b" "$TMP/disk-b-offline"
set +e
env PATH="$MOCK_BIN:$PATH" \
    REMOTE=user@raspberry REMOTE_BASE="$REMOTE_BASE" REMOTE_DOWNLOAD_DIR=downloads \
    RESERVE_BYTES=1000 KEEP_LOCAL=0 PARANOID_VERIFY=1 IMPORT_SRC_DIR="$SOURCE5" "$SCRIPT"
rc=$?
set -e
[[ $rc -ne 0 ]]
[[ -f "$SOURCE5/.dl/job.offline001/offline.txt" ]]
mv "$TMP/disk-b-offline" "$REMOTE_BASE/disk-b"

printf 'All integration tests passed.\n'
 "$root_state"

# Nested symlinks are rejected before moving the original directory into .dl.
SOURCE_LINK="$TMP/source-link"
mkdir -p "$SOURCE_LINK/unsafe-tree"
printf 'keep source\n' > "$SOURCE_LINK/unsafe-tree/inside.txt"
ln -s "$TMP" "$SOURCE_LINK/unsafe-tree/external"
touch -d '2 minutes ago' "$SOURCE_LINK/unsafe-tree/inside.txt" "$SOURCE_LINK/unsafe-tree/external" "$SOURCE_LINK/unsafe-tree"
set +e
run_import "$SOURCE_LINK"
rc=$?
set -e
[[ $rc -ne 0 ]]
[[ -L "$SOURCE_LINK/unsafe-tree/external" ]]
[[ -f "$SOURCE_LINK/unsafe-tree/inside.txt" ]]
[[ ! -d "$SOURCE_LINK/.dl/job."* ]]

# A downloading job with already-moved payload is recovered as ready.
SOURCE_RECOVER="$TMP/source-downloading"
mkdir -p "$SOURCE_RECOVER/.dl/job.interrupted001" "$SOURCE_RECOVER/.dl/.state"
printf 'moved before crash\n' > "$SOURCE_RECOVER/.dl/job.interrupted001/recovered.txt"
printf 'version=1\nstatus=downloading\ntarget=\n' > "$SOURCE_RECOVER/.dl/.state/job.interrupted001.state"
env PATH="$MOCK_BIN:$PATH" REMOTE=user@raspberry REMOTE_BASE="$REMOTE_BASE" \
    REMOTE_DOWNLOAD_DIR=downloads RESERVE_BYTES=1000 KEEP_LOCAL=1 PARANOID_VERIFY=1 \
    IMPORT_SRC_DIR="$SOURCE_RECOVER" "$SCRIPT"
grep -q '^status=completed
status_output=$(env PATH="$MOCK_BIN:$PATH" IMPORT_SRC_DIR="$SOURCE" "$SCRIPT" --status)
[[ "$status_output" == *"completed"* ]]

# Force an rsync interruption. The state must remain resumable and pin the UUID.
SOURCE2="$TMP/source-two"
mkdir -p "$SOURCE2"
printf 'collision\n' > "$REMOTE_BASE/disk-b/downloads/resume file.txt"
printf 'resume this payload\n' > "$SOURCE2/resume file.txt"
touch -d '2 minutes ago' -- "$SOURCE2/resume file.txt"
set +e
run_import "$SOURCE2" MOCK_RSYNC_FAIL=1
rc=$?
set -e
[[ $rc -ne 0 ]]
state_file2=$(find "$SOURCE2/.dl/.state" -maxdepth 1 -name 'job.*.state' -print -quit)
[[ -n "$state_file2" ]]
grep -q '^status=transferring$' "$state_file2"
grep -q '^target=uuid:UUID-A-1111$' "$state_file2"

# Rename the mount directory. UUID-based recovery must find the same volume.
mv "$REMOTE_BASE/disk-a" "$REMOTE_BASE/renamed-disk"
run_import "$SOURCE2"
[[ -f "$REMOTE_BASE/renamed-disk/downloads/resume file.txt" ]]
grep -q '^target=uuid:UUID-A-1111$' "$state_file2"
grep -q '^status=completed$' "$state_file2"

# Legacy name-based state migrates to UUID; a legacy verified job is checked
# at the old final destination rather than being blindly copied to staging.
SOURCE3="$TMP/source-three"
mkdir -p "$SOURCE3/.dl/job.legacy001" "$SOURCE3/.dl/.state"
printf 'legacy payload\n' > "$SOURCE3/.dl/job.legacy001/legacy.txt"
mkdir -p "$REMOTE_BASE/renamed-disk/downloads"
cp "$SOURCE3/.dl/job.legacy001/legacy.txt" "$REMOTE_BASE/renamed-disk/downloads/legacy.txt"
printf 'verified\n' > "$SOURCE3/.dl/.state/job.legacy001.status"
printf 'renamed-disk\n' > "$SOURCE3/.dl/.state/job.legacy001.target"
env PATH="$MOCK_BIN:$PATH" \
    REMOTE=user@raspberry REMOTE_BASE="$REMOTE_BASE" REMOTE_DOWNLOAD_DIR=downloads \
    RESERVE_BYTES=1000 KEEP_LOCAL=1 PARANOID_VERIFY=1 IMPORT_SRC_DIR="$SOURCE3" \
    "$SCRIPT"
grep -q '^status=completed$' "$SOURCE3/.dl/.state/job.legacy001.state"
grep -q '^target=uuid:UUID-A-1111$' "$SOURCE3/.dl/.state/job.legacy001.state"

# Interrupt a multi-object publication after its first rename. Recovery must
# recognize the already-published object and finish the remaining one.
SOURCE4="$TMP/source-four"
mkdir -p "$SOURCE4/.dl/job.multi001" "$SOURCE4/.dl/.state"
printf 'first item\n' > "$SOURCE4/.dl/job.multi001/first item.txt"
printf 'second item\n' > "$SOURCE4/.dl/job.multi001/second item.txt"
printf 'version=1\nstatus=ready\ntarget=\n' > "$SOURCE4/.dl/.state/job.multi001.state"
set +e
env PATH="$MOCK_BIN:$PATH" \
    REMOTE=user@raspberry REMOTE_BASE="$REMOTE_BASE" REMOTE_DOWNLOAD_DIR=downloads \
    RESERVE_BYTES=1000 KEEP_LOCAL=1 PARANOID_VERIFY=1 IMPORT_SRC_DIR="$SOURCE4" \
    MOCK_MV_FAIL_ONCE=1 MOCK_MV_MARKER="$TMP/mv-marker" "$SCRIPT"
rc=$?
set -e
[[ $rc -ne 0 ]]
grep -q '^status=publishing$' "$SOURCE4/.dl/.state/job.multi001.state"
publish_disk=$(grep '^target=' "$SOURCE4/.dl/.state/job.multi001.state" | cut -d= -f2- | sed 's/^uuid://')
publish_mount=$(find "$REMOTE_BASE" -mindepth 1 -maxdepth 1 -type d ! -name not-a-mount -print | while read -r d; do [[ "$(cat "$d/.uuid" 2>/dev/null || true)" == "$publish_disk" ]] && { printf '%s' "$d"; break; }; done)
[[ -n "$publish_mount" ]]
[[ -e "$publish_mount/downloads/first item.txt" || -e "$publish_mount/downloads/second item.txt" ]]

env PATH="$MOCK_BIN:$PATH" \
    REMOTE=user@raspberry REMOTE_BASE="$REMOTE_BASE" REMOTE_DOWNLOAD_DIR=downloads \
    RESERVE_BYTES=1000 KEEP_LOCAL=0 PARANOID_VERIFY=1 IMPORT_SRC_DIR="$SOURCE4" "$SCRIPT"
[[ ! -e "$SOURCE4/.dl/job.multi001" ]]
[[ ! -e "$SOURCE4/.dl/.state/job.multi001.state" ]]
grep -q 'first item' "$publish_mount/downloads/first item.txt"
grep -q 'second item' "$publish_mount/downloads/second item.txt"

# A completed job whose UUID is offline must not cause local deletion.
SOURCE5="$TMP/source-five"
mkdir -p "$SOURCE5/.dl/job.offline001" "$SOURCE5/.dl/.state"
printf 'keep me until the disk returns\n' > "$SOURCE5/.dl/job.offline001/offline.txt"
printf 'version=1\nstatus=completed\ntarget=uuid:UUID-B-2222\n' > "$SOURCE5/.dl/.state/job.offline001.state"
mv "$REMOTE_BASE/disk-b" "$TMP/disk-b-offline"
set +e
env PATH="$MOCK_BIN:$PATH" \
    REMOTE=user@raspberry REMOTE_BASE="$REMOTE_BASE" REMOTE_DOWNLOAD_DIR=downloads \
    RESERVE_BYTES=1000 KEEP_LOCAL=0 PARANOID_VERIFY=1 IMPORT_SRC_DIR="$SOURCE5" "$SCRIPT"
rc=$?
set -e
[[ $rc -ne 0 ]]
[[ -f "$SOURCE5/.dl/job.offline001/offline.txt" ]]
mv "$TMP/disk-b-offline" "$REMOTE_BASE/disk-b"

printf 'All integration tests passed.\n'
 "$SOURCE_RECOVER/.dl/.state/job.interrupted001.state"

# The status command is local-only and reports the versioned single-file state.
status_output=$(env PATH="$MOCK_BIN:$PATH" IMPORT_SRC_DIR="$SOURCE" "$SCRIPT" --status)
[[ "$status_output" == *"completed"* ]]

# Force an rsync interruption. The state must remain resumable and pin the UUID.
SOURCE2="$TMP/source-two"
mkdir -p "$SOURCE2"
printf 'collision\n' > "$REMOTE_BASE/disk-b/downloads/resume file.txt"
printf 'resume this payload\n' > "$SOURCE2/resume file.txt"
touch -d '2 minutes ago' -- "$SOURCE2/resume file.txt"
set +e
run_import "$SOURCE2" MOCK_RSYNC_FAIL=1
rc=$?
set -e
[[ $rc -ne 0 ]]
state_file2=$(find "$SOURCE2/.dl/.state" -maxdepth 1 -name 'job.*.state' -print -quit)
[[ -n "$state_file2" ]]
grep -q '^status=transferring$' "$state_file2"
grep -q '^target=uuid:UUID-A-1111$' "$state_file2"

# Rename the mount directory. UUID-based recovery must find the same volume.
mv "$REMOTE_BASE/disk-a" "$REMOTE_BASE/renamed-disk"
run_import "$SOURCE2"
[[ -f "$REMOTE_BASE/renamed-disk/downloads/resume file.txt" ]]
grep -q '^target=uuid:UUID-A-1111$' "$state_file2"
grep -q '^status=completed$' "$state_file2"

# Legacy name-based state migrates to UUID; a legacy verified job is checked
# at the old final destination rather than being blindly copied to staging.
SOURCE3="$TMP/source-three"
mkdir -p "$SOURCE3/.dl/job.legacy001" "$SOURCE3/.dl/.state"
printf 'legacy payload\n' > "$SOURCE3/.dl/job.legacy001/legacy.txt"
mkdir -p "$REMOTE_BASE/renamed-disk/downloads"
cp "$SOURCE3/.dl/job.legacy001/legacy.txt" "$REMOTE_BASE/renamed-disk/downloads/legacy.txt"
printf 'verified\n' > "$SOURCE3/.dl/.state/job.legacy001.status"
printf 'renamed-disk\n' > "$SOURCE3/.dl/.state/job.legacy001.target"
env PATH="$MOCK_BIN:$PATH" \
    REMOTE=user@raspberry REMOTE_BASE="$REMOTE_BASE" REMOTE_DOWNLOAD_DIR=downloads \
    RESERVE_BYTES=1000 KEEP_LOCAL=1 PARANOID_VERIFY=1 IMPORT_SRC_DIR="$SOURCE3" \
    "$SCRIPT"
grep -q '^status=completed$' "$SOURCE3/.dl/.state/job.legacy001.state"
grep -q '^target=uuid:UUID-A-1111$' "$SOURCE3/.dl/.state/job.legacy001.state"

# Interrupt a multi-object publication after its first rename. Recovery must
# recognize the already-published object and finish the remaining one.
SOURCE4="$TMP/source-four"
mkdir -p "$SOURCE4/.dl/job.multi001" "$SOURCE4/.dl/.state"
printf 'first item\n' > "$SOURCE4/.dl/job.multi001/first item.txt"
printf 'second item\n' > "$SOURCE4/.dl/job.multi001/second item.txt"
printf 'version=1\nstatus=ready\ntarget=\n' > "$SOURCE4/.dl/.state/job.multi001.state"
set +e
env PATH="$MOCK_BIN:$PATH" \
    REMOTE=user@raspberry REMOTE_BASE="$REMOTE_BASE" REMOTE_DOWNLOAD_DIR=downloads \
    RESERVE_BYTES=1000 KEEP_LOCAL=1 PARANOID_VERIFY=1 IMPORT_SRC_DIR="$SOURCE4" \
    MOCK_MV_FAIL_ONCE=1 MOCK_MV_MARKER="$TMP/mv-marker" "$SCRIPT"
rc=$?
set -e
[[ $rc -ne 0 ]]
grep -q '^status=publishing$' "$SOURCE4/.dl/.state/job.multi001.state"
publish_disk=$(grep '^target=' "$SOURCE4/.dl/.state/job.multi001.state" | cut -d= -f2- | sed 's/^uuid://')
publish_mount=$(find "$REMOTE_BASE" -mindepth 1 -maxdepth 1 -type d ! -name not-a-mount -print | while read -r d; do [[ "$(cat "$d/.uuid" 2>/dev/null || true)" == "$publish_disk" ]] && { printf '%s' "$d"; break; }; done)
[[ -n "$publish_mount" ]]
[[ -e "$publish_mount/downloads/first item.txt" || -e "$publish_mount/downloads/second item.txt" ]]

env PATH="$MOCK_BIN:$PATH" \
    REMOTE=user@raspberry REMOTE_BASE="$REMOTE_BASE" REMOTE_DOWNLOAD_DIR=downloads \
    RESERVE_BYTES=1000 KEEP_LOCAL=0 PARANOID_VERIFY=1 IMPORT_SRC_DIR="$SOURCE4" "$SCRIPT"
[[ ! -e "$SOURCE4/.dl/job.multi001" ]]
[[ ! -e "$SOURCE4/.dl/.state/job.multi001.state" ]]
grep -q 'first item' "$publish_mount/downloads/first item.txt"
grep -q 'second item' "$publish_mount/downloads/second item.txt"

# A completed job whose UUID is offline must not cause local deletion.
SOURCE5="$TMP/source-five"
mkdir -p "$SOURCE5/.dl/job.offline001" "$SOURCE5/.dl/.state"
printf 'keep me until the disk returns\n' > "$SOURCE5/.dl/job.offline001/offline.txt"
printf 'version=1\nstatus=completed\ntarget=uuid:UUID-B-2222\n' > "$SOURCE5/.dl/.state/job.offline001.state"
mv "$REMOTE_BASE/disk-b" "$TMP/disk-b-offline"
set +e
env PATH="$MOCK_BIN:$PATH" \
    REMOTE=user@raspberry REMOTE_BASE="$REMOTE_BASE" REMOTE_DOWNLOAD_DIR=downloads \
    RESERVE_BYTES=1000 KEEP_LOCAL=0 PARANOID_VERIFY=1 IMPORT_SRC_DIR="$SOURCE5" "$SCRIPT"
rc=$?
set -e
[[ $rc -ne 0 ]]
[[ -f "$SOURCE5/.dl/job.offline001/offline.txt" ]]
mv "$TMP/disk-b-offline" "$REMOTE_BASE/disk-b"

printf 'All integration tests passed.\n'
