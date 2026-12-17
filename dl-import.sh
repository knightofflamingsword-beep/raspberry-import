#!/usr/bin/env bash

# dl-import — безопасный импорт уже скачанных файлов на Raspberry Pi.
# Новые задания передаются в staging, проверяются SHA-256 и публикуются
# атомарным перемещением каждого верхнеуровневого объекта в downloads/.
# Назначение тома фиксируется UUID файловой системы, а не именем точки монтирования.

set -uo pipefail

# ==================================================
# CONFIG
# ==================================================

IMPORT_SRC_DIR="${IMPORT_SRC_DIR:-$PWD}"
DL_DIR="$IMPORT_SRC_DIR/.dl"
STATE_DIR="$DL_DIR/.state"
SELF_REAL=$(realpath -e -- "${BASH_SOURCE[0]}") || exit 1

REMOTE="${REMOTE:-user@raspberry}"
REMOTE_BASE="${REMOTE_BASE:-/mnt}"
REMOTE_DOWNLOAD_DIR="${REMOTE_DOWNLOAD_DIR:-downloads}"
KEEP_LOCAL="${KEEP_LOCAL:-0}"
RSYNC_CHECKSUM="${RSYNC_CHECKSUM:-1}"
RSYNC_PRESERVE_OWNER="${RSYNC_PRESERVE_OWNER:-0}"
PARANOID_VERIFY="${PARANOID_VERIFY:-1}"
RESERVE_BYTES="${RESERVE_BYTES:-$((2 * 1024 * 1024 * 1024))}"

SSH_OPTS=(
    -o BatchMode=yes
    -o ConnectTimeout=15
    -o ServerAliveInterval=15
    -o ServerAliveCountMax=4
)

# ==================================================
# VERSIONED LOCAL STATE
# ==================================================

state_file() {
    printf '%s/%s.state' "$STATE_DIR" "$1"
}

read_state_field() {
    local name="$1" key="$2" file
    file=$(state_file "$name")
    [[ -f "$file" ]] || return 1
    [[ "$(awk -F= '$1 == "version" {print $2; exit}' "$file")" == 1 ]] || return 1
    awk -F= -v wanted="$key" '$1 == wanted {sub(/^[^=]*=/, ""); print; found=1; exit} END {if (!found) exit 1}' "$file"
}

job_status() {
    local name="$1" value
    if value=$(read_state_field "$name" status 2>/dev/null); then
        printf '%s\n' "$value"
    elif [[ -f "$STATE_DIR/$name.status" ]]; then
        cat -- "$STATE_DIR/$name.status"
    fi
}

get_target() {
    local name="$1" value
    if value=$(read_state_field "$name" target 2>/dev/null); then
        [[ -n "$value" ]] || return 1
        printf '%s\n' "$value"
    elif [[ -f "$STATE_DIR/$name.target" ]]; then
        cat -- "$STATE_DIR/$name.target"
    else
        return 1
    fi
}

write_state() {
    local name="$1" status="$2" target="$3" tmp
    [[ "$name" =~ ^job\.[A-Za-z0-9._-]+$ ]] || return 1
    case "$status" in
        downloading|ready|transferring|verified|publishing|completed|failed) ;;
        *) return 1 ;;
    esac
    if [[ -n "$target" ]]; then
        [[ "$target" == uuid:* ]] && valid_volume_uuid "${target#uuid:}" || return 1
    fi

    tmp=$(mktemp "$STATE_DIR/.state.XXXXXX") || return 1
    if ! {
        printf 'version=1\nstatus=%s\ntarget=%s\n' "$status" "$target" > "$tmp" &&
        chmod 600 "$tmp" &&
        mv -f -- "$tmp" "$(state_file "$name")"
    }; then
        rm -f -- "$tmp"
        return 1
    fi
    # Legacy files are removed only after the new manifest has been committed.
    rm -f -- "$STATE_DIR/$name.status" "$STATE_DIR/$name.target"
}

set_status() {
    local name="$1" status="$2" target=""
    target=$(get_target "$name" 2>/dev/null || true)
    write_state "$name" "$status" "$target"
}

set_target() {
    local name="$1" target="$2" status
    status=$(job_status "$name")
    [[ -n "$status" ]] || status=ready
    write_state "$name" "$status" "$target"
}

has_legacy_state() {
    local name="$1"
    [[ ! -f "$(state_file "$name")" &&
       ( -f "$STATE_DIR/$name.status" || -f "$STATE_DIR/$name.target" ) ]]
}

remove_job_state() {
    local name="$1"
    rm -f -- "$(state_file "$name")" \
        "$STATE_DIR/$name.status" "$STATE_DIR/$name.target"
}

# ==================================================
# REMOTE VOLUME DISCOVERY
# ==================================================

valid_disk_name() {
    [[ "$1" =~ ^[A-Za-z0-9._-]+$ && "$1" != "." && "$1" != ".." ]]
}

valid_volume_uuid() {
    [[ "$1" =~ ^[A-Za-z0-9._:-]+$ && "$1" != "-" && "$1" != "none" && "$1" != "N/A" ]]
}

encode_names() {
    # SSH remote commands are strings, not argv arrays. Encode arbitrary names so
    # spaces, quotes, tabs, and newlines survive the SSH boundary unchanged.
    printf '%s\0' "$@" | base64 -w0
}

get_disk_uuid() {
    local disk="$1"
    valid_disk_name "$disk" || return 1
    ssh "${SSH_OPTS[@]}" "$REMOTE" bash -s -- "$REMOTE_BASE/$disk" <<'REMOTE'
set -euo pipefail
mount="$1"
base="${mount%/*}"
[[ -d "$base" && ! -L "$base" && -d "$mount" && ! -L "$mount" ]] || exit 1
mountpoint -q "$mount" || exit 1
uuid=$(findmnt -n -o UUID --target "$mount" | awk 'NF {print $1; exit}')
[[ "$uuid" =~ ^[A-Za-z0-9._:-]+$ && "$uuid" != "-" && "$uuid" != "none" && "$uuid" != "N/A" ]] || exit 1
printf '%s\n' "$uuid"
REMOTE
}

valid_disk() {
    local disk="$1"
    get_disk_uuid "$disk" >/dev/null 2>&1
}

find_mount_for_uuid() {
    local wanted="$1"
    valid_volume_uuid "$wanted" || return 1
    ssh "${SSH_OPTS[@]}" "$REMOTE" bash -s -- "$REMOTE_BASE" "$wanted" <<'REMOTE'
set -euo pipefail
base="$1"
wanted="$2"
[[ -d "$base" && ! -L "$base" ]] || exit 1
shopt -s nullglob
for mount in "$base"/*; do
    [[ -d "$mount" && ! -L "$mount" ]] || continue
    mountpoint -q "$mount" || continue
    uuid=$(findmnt -n -o UUID --target "$mount" | awk 'NF {print $1; exit}') || continue
    [[ "$uuid" =~ ^[A-Za-z0-9._:-]+$ && "$uuid" != "-" && "$uuid" != "none" && "$uuid" != "N/A" ]] || continue
    if [[ "$uuid" == "$wanted" ]]; then
        printf '%s\n' "${mount##*/}"
        exit 0
    fi
done
exit 1
REMOTE
}

# Returns the current mount directory name and migrates legacy name-based targets.
resolve_target() {
    local name="$1" target="$2" disk uuid
    if [[ "$target" == uuid:* ]]; then
        uuid="${target#uuid:}"
        disk=$(find_mount_for_uuid "$uuid") || return 1
        valid_disk_name "$disk" || return 1
        printf '%s\n' "$disk"
        return 0
    fi

    # Backward compatibility: old .target files stored the mount directory name.
    valid_disk_name "$target" || return 1
    uuid=$(get_disk_uuid "$target") || return 1
    set_target "$name" "uuid:$uuid" || return 1
    printf '%s\n' "$target"
}

pick_disk() {
    local required="$1" encoded_names
    shift
    encoded_names=$(encode_names "$@") || return 1
    ssh "${SSH_OPTS[@]}" "$REMOTE" bash -s -- \
        "$REMOTE_BASE" "$REMOTE_DOWNLOAD_DIR" "$required" "$RESERVE_BYTES" "$encoded_names" <<'REMOTE'
set -uo pipefail
base="$1"
dldir="$2"
required="$3"
reserve="$4"
encoded_names="$5"
[[ -d "$base" && ! -L "$base" ]] || exit 1
mapfile -d '' -t names < <(printf '%s' "$encoded_names" | base64 --decode)
best=""
best_fill=10001
shopt -s nullglob
for mount in "$base"/*; do
    [[ -d "$mount" && ! -L "$mount" ]] || continue
    mountpoint -q "$mount" || continue
    disk="${mount##*/}"
    [[ "$disk" =~ ^[A-Za-z0-9._-]+$ ]] || continue
    uuid=$(findmnt -n -o UUID --target "$mount" | awk 'NF {print $1; exit}')
    [[ "$uuid" =~ ^[A-Za-z0-9._:-]+$ && "$uuid" != "-" && "$uuid" != "none" && "$uuid" != "N/A" ]] || continue

    clash=0
    for n in "${names[@]}"; do
        [[ -n "$n" ]] || continue
        if [[ -e "$mount/$dldir/$n" || -L "$mount/$dldir/$n" ]]; then
            clash=1
            break
        fi
    done
    (( clash )) && continue

    df_data=$(df -B1 --output=size,used,avail "$mount" | awk 'NR==2 {print $1, $2, $3}') || continue
    read -r size used avail <<< "$df_data"
    [[ "$size" =~ ^[0-9]+$ && "$used" =~ ^[0-9]+$ && "$avail" =~ ^[0-9]+$ ]] || continue
    (( size > 0 && avail >= required + reserve )) || continue

    # Choose the lowest projected fill percentage after this job is copied.
    fill=$(((used + required) * 10000 / size))
    if (( fill < best_fill )); then
        best_fill="$fill"
        best="$disk"
    fi
done
printf '%s\n' "$best"
REMOTE
}

check_mount_uuid() {
    local disk="$1" expected_uuid="$2"
    valid_disk_name "$disk" || return 1
    ssh "${SSH_OPTS[@]}" "$REMOTE" bash -s -- \
        "$REMOTE_BASE/$disk" "$expected_uuid" "$RESERVE_BYTES" <<'REMOTE'
set -euo pipefail
mount="$1"
expected="$2"
reserve="$3"
mountpoint -q "$mount"
actual=$(findmnt -n -o UUID --target "$mount" | awk 'NF {print $1; exit}')
[[ "$actual" == "$expected" ]]
avail=$(df -B1 --output=avail "$mount" | awk 'NR==2 {print $1}')
[[ "$avail" =~ ^[0-9]+$ ]]
(( avail >= reserve ))
REMOTE
}

check_disk_capacity() {
    local disk="$1" expected_uuid="$2" required="$3"
    valid_disk_name "$disk" || return 1
    ssh "${SSH_OPTS[@]}" "$REMOTE" bash -s -- \
        "$REMOTE_BASE/$disk" "$expected_uuid" "$required" "$RESERVE_BYTES" <<'REMOTE'
set -euo pipefail
mount="$1"
expected="$2"
required="$3"
reserve="$4"
mountpoint -q "$mount"
actual=$(findmnt -n -o UUID --target "$mount" | awk 'NF {print $1; exit}')
[[ "$actual" == "$expected" ]]
avail=$(df -B1 --output=avail "$mount" | awk 'NR==2 {print $1}')
[[ "$avail" =~ ^[0-9]+$ ]]
(( avail >= required + reserve ))
REMOTE
}

# ==================================================
# REMOTE STAGING AND PUBLISHING
# ==================================================

prepare_remote() {
    local mount="$1" stage="$2" dest="$3" uuid="$4"
    ssh "${SSH_OPTS[@]}" "$REMOTE" bash -s -- \
        "$mount" "$stage" "$dest" "$uuid" <<'REMOTE'
set -euo pipefail
mount="$1"
stage="$2"
dest="$3"
expected="$4"
mountpoint -q "$mount"
actual=$(findmnt -n -o UUID --target "$mount" | awk 'NF {print $1; exit}')
[[ "$actual" == "$expected" ]]
real_mount=$(realpath -e -- "$mount")
meta="$mount/.dl-import"
staging="$meta/staging"
lock="$meta/lock"
[[ ! -L "$meta" && ! -L "$staging" && ! -L "$lock" && ! -L "$dest" ]] || exit 1
mkdir -p -- "$staging" "$dest"
[[ -f "$lock" || ! -e "$lock" ]] || exit 1
: >> "$lock"
for path in "$dest" "$staging"; do
    real_path=$(realpath -e -- "$path")
    case "$real_path/" in
        "$real_mount/"*) ;;
        *) echo "ОШИБКА: путь вышел за пределы тома." >&2; exit 1 ;;
    esac
    path_uuid=$(findmnt -n -o UUID --target "$path" | awk 'NF {print $1; exit}')
    [[ "$path_uuid" == "$expected" ]] || { echo "ОШИБКА: путь находится на другом томе." >&2; exit 1; }
done
[[ ! -L "$stage" ]] || exit 1
mkdir -p -- "$stage"
real_stage=$(realpath -e -- "$stage")
case "$real_stage/" in
    "$real_mount/"*) ;;
    *) echo "ОШИБКА: staging находится за пределами тома." >&2; exit 1 ;;
esac
REMOTE
}

job_names() {
    find "$1" -mindepth 1 -maxdepth 1 -printf '%f\0'
}

check_local_files() {
    local job="$1" out rc
    out=$(find "$job" ! -type d ! -type f -print -quit 2>/dev/null)
    rc=$?
    if (( rc != 0 )); then
        echo "ОШИБКА: find завершился с кодом $rc. Локальные данные сохранены."
        return 1
    fi
    if [[ -n "$out" ]]; then
        echo "ОШИБКА: обнаружены ссылки или специальные файлы: $out"
        echo "Локальные данные сохранены."
        return 1
    fi
    return 0
}
