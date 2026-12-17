#!/usr/bin/env bash

# raspberry-import — безопасный импорт уже скачанных файлов на Raspberry Pi.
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
make_manifest() {
    local dir="$1"
    (
        set -o pipefail
        cd "$dir" || exit 1
        find . -type f -print0 | xargs -0 -r sha256sum -z | LC_ALL=C sort -z
    )
}

cleanup_manifests() {
    [[ -n "${MANIFEST_LOCAL:-}" ]] && rm -f -- "$MANIFEST_LOCAL"
    [[ -n "${MANIFEST_REMOTE:-}" ]] && rm -f -- "$MANIFEST_REMOTE"
    MANIFEST_LOCAL=""
    MANIFEST_REMOTE=""
}

MANIFEST_LOCAL=""
MANIFEST_REMOTE=""
cleanup() { cleanup_manifests; }
trap cleanup EXIT
trap 'echo "Прервано." >&2; exit 130' INT TERM

verify_remote() {
    local job="$1" mount="$2" dir="$3" expected_uuid="$4"
    local encoded_names
    local -a names=()
    mapfile -d '' -t names < <(job_names "$job")
    if (( ${#names[@]} == 0 )); then
        echo "ОШИБКА: в задании нет файлов. Локальные данные сохранены."
        return 1
    fi

    MANIFEST_LOCAL=$(mktemp) || return 1
    MANIFEST_REMOTE=$(mktemp) || {
        rm -f -- "$MANIFEST_LOCAL"
        MANIFEST_LOCAL=""
        return 1
    }
    if ! make_manifest "$job" > "$MANIFEST_LOCAL"; then
        echo "Не удалось создать локальный SHA-256 манифест."
        cleanup_manifests
        return 1
    fi
    if [[ ! -s "$MANIFEST_LOCAL" ]]; then
        echo "ОШИБКА: в задании нет файлов. Локальные данные сохранены."
        cleanup_manifests
        return 1
    fi

    encoded_names=$(encode_names "${names[@]}") || { cleanup_manifests; return 1; }
    if ! ssh "${SSH_OPTS[@]}" "$REMOTE" bash -s -- \
        "$mount" "$dir" "$expected_uuid" "$encoded_names" <<'REMOTE' > "$MANIFEST_REMOTE"
set -euo pipefail
mount="$1"
dir="$2"
expected="$3"
encoded_names="$4"
mapfile -d '' -t names < <(printf '%s' "$encoded_names" | base64 --decode)
mountpoint -q "$mount"
actual=$(findmnt -n -o UUID --target "$mount" | awk 'NF {print $1; exit}')
[[ "$actual" == "$expected" ]]
real_mount=$(realpath -e -- "$mount")
real_dir=$(realpath -e -- "$dir")
case "$real_dir/" in
    "$real_mount/"*) ;;
    *) echo "ОШИБКА: каталог проверки находится вне тома." >&2; exit 1 ;;
esac
dir_uuid=$(findmnt -n -o UUID --target "$dir" | awk 'NF {print $1; exit}')
[[ "$dir_uuid" == "$expected" ]]
[[ -d "$dir" && ! -L "$dir" ]]
cd "$dir"
paths=()
for n in "${names[@]}"; do
    [[ -n "$n" ]] || continue
    if [[ ! -e "./$n" && ! -L "./$n" ]]; then
        echo "ОШИБКА: на сервере нет объекта: $n" >&2
        exit 1
    fi
    paths+=("./$n")
done
(( ${#paths[@]} > 0 ))
special=$(find "${paths[@]}" ! -type d ! -type f -print -quit)
[[ -z "$special" ]] || { echo "ОШИБКА: на сервере есть ссылки или специальные файлы." >&2; exit 1; }
sync -f . 2>/dev/null || sync
find "${paths[@]}" -type f -print0 | xargs -0 -r sha256sum -z | LC_ALL=C sort -z
REMOTE
    then
        echo "Не удалось проверить файлы на сервере."
        cleanup_manifests
        return 1
    fi

    if cmp -s "$MANIFEST_LOCAL" "$MANIFEST_REMOTE"; then
        echo "SHA-256: все файлы совпадают."
        cleanup_manifests
        return 0
    fi
    echo "ОШИБКА: SHA-256 не совпадает! Локальные файлы сохранены."
    cleanup_manifests
    return 1
}

publish_remote() {
    local mount="$1" stage="$2" dest="$3" uuid="$4" encoded_names
    shift 4
    local -a names=("$@")
    encoded_names=$(encode_names "${names[@]}") || return 1

    # The working directory pins the mount during normal (non-lazy) unmounts.
    ssh "${SSH_OPTS[@]}" "$REMOTE" flock -x -- "$mount/.dl-import/lock" \
        bash -s -- "$mount" "$stage" "$dest" "$uuid" "$encoded_names" <<'REMOTE'
set -euo pipefail
mount="$1"
stage="$2"
dest="$3"
expected="$4"
encoded_names="$5"
mapfile -d '' -t names < <(printf '%s' "$encoded_names" | base64 --decode)
cd "$mount"
mountpoint -q "$mount"
actual=$(findmnt -n -o UUID --target "$mount" | awk 'NF {print $1; exit}')
[[ "$actual" == "$expected" ]]
real_mount=$(realpath -e -- "$mount")
for path in "$stage" "$dest"; do
    real_path=$(realpath -e -- "$path")
    case "$real_path/" in
        "$real_mount/"*) ;;
        *) echo "ОШИБКА: staging или назначение вне тома." >&2; exit 1 ;;
    esac
    path_uuid=$(findmnt -n -o UUID --target "$path" | awk 'NF {print $1; exit}')
    [[ "$path_uuid" == "$expected" ]] || { echo "ОШИБКА: staging или назначение на другом томе." >&2; exit 1; }
done
[[ ! -L "$stage" && ! -L "$dest" ]]
for n in "${names[@]}"; do
    src="$stage/$n"
    dst="$dest/$n"
    if [[ -e "$src" || -L "$src" ]]; then
        if [[ -e "$dst" || -L "$dst" ]]; then
            echo "КОНФЛИКТ: объект уже существует в назначении: $n" >&2
            exit 1
        fi
        mv -T -- "$src" "$dst"
    elif [[ -e "$dst" || -L "$dst" ]]; then
        : # Already moved before an earlier run was interrupted.
    else
        echo "ОШИБКА: объект отсутствует и в staging, и в назначении: $n" >&2
        exit 1
    fi
done
sync -f "$dest" 2>/dev/null || sync
REMOTE
}

cleanup_remote_stage() {
    local mount="$1" stage="$2" uuid="$3"
    ssh "${SSH_OPTS[@]}" "$REMOTE" bash -s -- "$mount" "$stage" "$uuid" <<'REMOTE'
set -euo pipefail
mount="$1"
stage="$2"
expected="$3"
mountpoint -q "$mount"
actual=$(findmnt -n -o UUID --target "$mount" | awk 'NF {print $1; exit}')
[[ "$actual" == "$expected" ]]
real_mount=$(realpath -e -- "$mount")
real_stage=$(realpath -e -- "$stage")
case "$real_stage/" in "$real_mount/"*) ;; *) exit 1 ;; esac
stage_uuid=$(findmnt -n -o UUID --target "$stage" | awk 'NF {print $1; exit}')
[[ "$stage_uuid" == "$expected" ]]
rm -rf -- "$stage"
REMOTE
}

# ==================================================
# JOB PROCESSING
# ==================================================

sync_job() {
    local job="$1"
    local name status target disk uuid mount dest stage bytes
    local was_legacy=0 verified_now=0 completed_now=0
    local -a names=() rsync_opts=()

    name="${job##*/}"
    [[ "$name" =~ ^job\.[A-Za-z0-9._-]+$ && -d "$job" ]] || return 1
    status=$(job_status "$name")
    case "$status" in
        ready|transferring|verified|publishing|completed|synced) ;;
        *) echo "Пропускаю $name (статус: ${status:-unknown})."; return 1 ;;
    esac
    has_legacy_state "$name" && was_legacy=1

    if [[ "$status" == completed && "$KEEP_LOCAL" == 1 ]]; then
        echo "Уже опубликовано (KEEP_LOCAL=1): $name"
        return 0
    fi
    if [[ "$status" == synced && "$KEEP_LOCAL" == 1 ]]; then
        echo "Синхронизировано ранее (KEEP_LOCAL=1): $name"
        return 0
    fi

    check_local_files "$job" || return 1
    bytes=$(du -sb -- "$job" | awk '{print $1}') || return 1
    [[ "$bytes" =~ ^[0-9]+$ ]] || { echo "Не удалось измерить размер задания."; return 1; }
    mapfile -d '' -t names < <(job_names "$job")
    ((${#names[@]} > 0)) || { echo "Пустое задание пропущено: $name"; return 1; }

    target=$(get_target "$name" 2>/dev/null || true)
    if [[ -z "$target" ]]; then
        if [[ "$status" == verified || "$status" == publishing || "$status" == completed || "$status" == synced ]]; then
            echo "ОШИБКА: у задания со статусом $status нет назначенного тома."
            return 1
        fi
        disk=$(pick_disk "$bytes" "${names[@]}") || {
            echo "Ошибка при обнаружении доступных дисков."; return 1;
        }
        [[ -n "$disk" ]] || {
            echo "Нет подходящего диска с нужным запасом свободного места."; return 1;
        }
        uuid=$(get_disk_uuid "$disk") || { echo "Не удалось получить UUID диска $disk."; return 1; }
        check_disk_capacity "$disk" "$uuid" "$bytes" || {
            echo "Диск изменился или больше не располагает достаточным местом."; return 1;
        }
        set_target "$name" "uuid:$uuid" || { echo "Не удалось сохранить UUID назначения."; return 1; }
        target="uuid:$uuid"
    fi

    disk=$(resolve_target "$name" "$target") || {
        echo "Назначенный том недоступен: $target. Локальные данные сохранены."; return 1;
    }
    target=$(get_target "$name") || return 1
    [[ "$target" == uuid:* ]] || return 1
    uuid="${target#uuid:}"
    valid_volume_uuid "$uuid" || return 1

    mount="$REMOTE_BASE/$disk"
    dest="$mount/$REMOTE_DOWNLOAD_DIR"
    stage="$mount/.dl-import/staging/$name"

    echo
    echo "========================================"
    echo "Задание: $name"
    echo "Размер: $bytes байт"
    echo "Том: $disk (UUID $uuid)"
    echo "========================================"

    # Old verified/synced jobs were copied directly to downloads/. Verify there
    # and migrate them; never assume that an old status means data is present.
    if (( was_legacy )) && [[ "$status" == verified || "$status" == synced ]]; then
        if verify_remote "$job" "$mount" "$dest" "$uuid"; then
            set_status "$name" completed || return 1
            status=completed
            completed_now=1
        else
            echo "Старое задание не прошло проверку в downloads; повторяю через staging."
            set_status "$name" ready || return 1
            status=ready
        fi
    fi

    while :; do
        case "$status" in
            ready|transferring)
                check_mount_uuid "$disk" "$uuid" || {
                    echo "Том отключён, сменился или не имеет необходимого резерва. Локальные данные сохранены."; return 1;
                }
                if [[ "$status" == ready ]]; then
                    prepare_remote "$mount" "$stage" "$dest" "$uuid" || {
                        echo "Не удалось подготовить staging на удалённом томе."; return 1;
                    }
                fi
                set_status "$name" transferring || { echo "Не удалось сохранить состояние transferring."; return 1; }
                echo "Передача в staging через rsync..."
                rsync_opts=(-a --partial --human-readable --info=progress2 -e "ssh ${SSH_OPTS[*]}")
                (( RSYNC_PRESERVE_OWNER )) || rsync_opts+=(--no-owner --no-group)
                (( RSYNC_CHECKSUM )) && rsync_opts+=(--checksum)
                rsync_opts+=(--rsync-path="cd -- '$mount' && test \"\$(findmnt -n -o UUID --target .)\" = '$uuid' && flock -n '$mount/.dl-import/rsync.lock' rsync")
                if ! rsync "${rsync_opts[@]}" "$job/" "$REMOTE:$stage/"; then
                    echo "Ошибка rsync. Частичные данные оставлены в staging для возобновления."
                    return 1
                fi
                check_mount_uuid "$disk" "$uuid" || {
                    echo "Том исчез или сменился после rsync. Локальные данные сохранены."; return 1;
                }
                echo "Проверка SHA-256 в staging..."
                if ! verify_remote "$job" "$mount" "$stage" "$uuid"; then
                    set_status "$name" ready || true
                    echo "Проверка staging не пройдена. Локальные данные сохранены."; return 1
                fi
                verified_now=1
                set_status "$name" verified || { echo "Не удалось записать статус verified."; return 1; }
                status=verified
                ;;

            verified)
                if (( verified_now == 0 )); then
                    if ! verify_remote "$job" "$mount" "$stage" "$uuid"; then
                        set_status "$name" ready || true
                        status=ready
                        continue
                    fi
                    verified_now=1
                fi
                set_status "$name" publishing || { echo "Не удалось записать статус publishing."; return 1; }
                status=publishing
                ;;

            publishing)
                echo "Публикация проверенных объектов в downloads..."
                if ! publish_remote "$mount" "$stage" "$dest" "$uuid" "${names[@]}"; then
                    echo "Публикация не завершена. Задание сохранено для безопасного восстановления."; return 1;
                fi
                if ! verify_remote "$job" "$mount" "$dest" "$uuid"; then
                    echo "Проверка опубликованных файлов не пройдена. Локальные данные сохранены."; return 1;
                fi
                cleanup_remote_stage "$mount" "$stage" "$uuid" || {
                    echo "ВНИМАНИЕ: не удалось очистить staging; данные уже опубликованы."
                }
                set_status "$name" completed || { echo "Не удалось сохранить статус completed."; return 1; }
                status=completed
                completed_now=1
                ;;

            completed|synced)
                if (( completed_now == 0 )); then
                    echo "Проверка опубликованных файлов перед завершением..."
                    verify_remote "$job" "$mount" "$dest" "$uuid" || {
                        echo "Проверка не пройдена. Локальные данные сохранены."; return 1;
                    }
                    completed_now=1
                fi
                if (( PARANOID_VERIFY == 1 )); then
                    echo "Дополнительная контрольная проверка перед удалением..."
                    verify_remote "$job" "$mount" "$dest" "$uuid" || {
                        echo "Повторная проверка не пройдена. Локальные данные сохранены."; return 1;
                    }
                fi
                if (( KEEP_LOCAL == 1 )); then
                    echo "Импорт завершён. Локальная копия сохранена."
                    return 0
                fi
                echo "Проверка пройдена. Удаляю локальную копию..."
                rm -rf -- "$job" || { echo "Не удалось удалить локальную копию."; return 1; }
                remove_job_state "$name"
                echo "Локальная копия удалена."
                return 0
                ;;

            *)
                echo "Неизвестный статус задания: $name ($status)"
                return 1
                ;;
        esac
    done
}

# ==================================================
# QUEUE, STATUS, IMPORT
# ==================================================

resume_pending() {
    local job name status errors=0 stale=0
    local -a jobs=()
    shopt -s nullglob
    jobs=("$DL_DIR"/job.*)
    shopt -u nullglob

    for job in "${jobs[@]}"; do
        [[ -d "$job" ]] || continue
        name="${job##*/}"
        status=$(job_status "$name")
        case "$status" in
            ready|transferring|verified|publishing|completed|synced)
                sync_job "$job" || errors=$((errors + 1))
                ;;
            failed|downloading|"")
                echo "Незавершённое задание требует внимания: $name (${status:-без статуса})"
                stale=$((stale + 1))
                ;;
            *)
                echo "Неизвестный статус задания: $name ($status)"
                stale=$((stale + 1))
                ;;
        esac
    done
    if (( errors || stale )); then
        echo "Предыдущие задания: ошибок — $errors, требуют внимания — $stale."
    fi
    (( errors == 0 && stale == 0 ))
}

show_status() {
    local job name status target
    local -a jobs=()
    shopt -s nullglob
    jobs=("$DL_DIR"/job.*)
    shopt -u nullglob
    if ((${#jobs[@]} == 0)); then
        echo "Очередь пуста."
        return 0
    fi
    printf '%-24s %-14s %s\n' "JOB" "STATUS" "TARGET"
    for job in "${jobs[@]}"; do
        [[ -d "$job" ]] || continue
        name="${job##*/}"
        status=$(job_status "$name")
        target=$(get_target "$name" 2>/dev/null || true)
        printf '%-24s %-14s %s\n' "$name" "${status:-unknown}" "${target:--}"
    done
}

usage() {
    cat <<'HELP'
Использование:
  raspberry-import          импортировать файлы из текущего каталога
  raspberry-import --status показать локальную очередь
  raspberry-import --help   показать справку

Диски автоматически обнаруживаются как непосредственные точки монтирования
в REMOTE_BASE (по умолчанию /mnt). Назначение задания сохраняется по UUID.
HELP
}

import_local() {
    local -a items=()
    local item base real job name dl_real errors=0 count=0
    dl_real=$(realpath -e -- "$DL_DIR") || { echo "Не удалось определить рабочий каталог: $DL_DIR" >&2; return 1; }
    while IFS= read -r -d '' item; do
        items+=("$item")
    done < <(find -H "$IMPORT_SRC_DIR" -mindepth 1 -maxdepth 1 ! -name '.*' -print0)

    if ((${#items[@]} == 0)); then
        echo "Нечего отправлять из: $IMPORT_SRC_DIR (скрытые файлы пропускаются)."
        return 0
    fi

    for item in "${items[@]}"; do
        item="${item%/}"
        base="${item##*/}"
        if [[ -z "$base" ]]; then echo "Пропускаю корневой каталог: $item"; continue; fi
        if [[ -L "$item" ]]; then echo "Пропускаю ссылку: $item"; continue; fi
        if [[ ! -e "$item" ]]; then echo "Не найдено: $item" >&2; errors=$((errors + 1)); continue; fi
        real=$(realpath -e -- "$item") || { echo "Не удалось определить путь: $item" >&2; errors=$((errors + 1)); continue; }
        [[ "$real" == "$SELF_REAL" ]] && { echo "Пропускаю сам скрипт: $item"; continue; }
        case "$real/" in "$dl_real/"*) echo "Пропускаю .dl: $item"; continue ;; esac

        # Empty directory trees cannot be verified with a file SHA-256 manifest.
        if [[ -d "$item" ]] && [[ -z "$(find "$item" -mindepth 1 ! -type d -print -quit 2>/dev/null)" ]]; then
            echo "Пропускаю пустой каталог: $base"
            continue
        fi
        case "${base,,}" in
            *.crdownload|*.part|*.download|*.tmp|*.aria2|*.opdownload)
                echo "Пропускаю недокачанное: $base"; continue ;;
        esac
        if [[ -n "$(find "$item" -type f \( -iname '*.crdownload' -o -iname '*.part' -o -iname '*.download' -o -iname '*.tmp' -o -iname '*.aria2' -o -iname '*.opdownload' \) -print -quit 2>/dev/null)" ]]; then
            echo "Пропускаю (внутри недокачанные файлы): $base"
            continue
        fi
        if [[ -n "$(find "$item" -mmin -0.5 -print -quit 2>/dev/null)" ]]; then
            echo "Пропускаю (изменялось только что): $base"
            continue
        fi

        echo "Импорт: $item"
        job=$(mktemp -d "$DL_DIR/job.XXXXXX") || { echo "Не удалось создать задание." >&2; errors=$((errors + 1)); continue; }
        name="${job##*/}"
        if ! write_state "$name" downloading ""; then
            rmdir -- "$job" 2>/dev/null || true
            errors=$((errors + 1))
            continue
        fi
        if ! mv -- "$item" "$job/"; then
            echo "Не удалось переместить: $item" >&2
            set_status "$name" failed || true
            errors=$((errors + 1))
            continue
        fi
        if ! set_status "$name" ready; then
            echo "Не удалось сохранить статус: $name" >&2
            errors=$((errors + 1))
            continue
        fi
        count=$((count + 1))
        sync_job "$job" || { echo "Задание сохранено локально: $job"; errors=$((errors + 1)); }
    done

    echo "Импортировано заданий: $count, ошибок: $errors"
    (( errors == 0 ))
}

main() {
    if (( $# )); then
        (( $# == 1 )) || { echo "Ожидается не более одного аргумента." >&2; usage >&2; return 2; }
        case "$1" in
            --help|-h) usage; return 0 ;;
            --status)
                mkdir -p -- "$DL_DIR" "$STATE_DIR" || return 1
                show_status
                return $?
                ;;
            *) echo "Неизвестный аргумент: $1" >&2; usage >&2; return 2 ;;
        esac
    fi

    mkdir -p -- "$DL_DIR" "$STATE_DIR" || {
        echo "Не удалось создать рабочие каталоги: $DL_DIR" >&2
        return 1
    }
    if [[ -z "$REMOTE_DOWNLOAD_DIR" || "$REMOTE_DOWNLOAD_DIR" == "." ||
          "$REMOTE_DOWNLOAD_DIR" == ".." || ! "$REMOTE_DOWNLOAD_DIR" =~ ^[A-Za-z0-9._-]+$ ]]; then
        echo "Некорректный REMOTE_DOWNLOAD_DIR: $REMOTE_DOWNLOAD_DIR" >&2
        return 1
    fi
    for variable in KEEP_LOCAL RSYNC_CHECKSUM RSYNC_PRESERVE_OWNER PARANOID_VERIFY; do
        value="${!variable}"
        if [[ "$value" != 0 && "$value" != 1 ]]; then
            echo "$variable должен быть 0 или 1." >&2
            return 1
        fi
    done
    [[ "$RESERVE_BYTES" =~ ^[0-9]+$ ]] || { echo "Некорректный RESERVE_BYTES." >&2; return 1; }
    [[ "$REMOTE_BASE" =~ ^/[A-Za-z0-9._/-]+$ && "$REMOTE_BASE" != *..* ]] || {
        echo "REMOTE_BASE должен быть абсолютным путём без пробелов и shell-символов." >&2
        return 1
    }

    for cmd in flock ssh rsync sha256sum find sort xargs du mktemp cmp awk realpath cat base64; do
        command -v "$cmd" >/dev/null 2>&1 || { echo "Не найдена команда: $cmd" >&2; return 1; }
    done
    exec 9>"$DL_DIR/.lock" || { echo "Не удалось открыть lock-файл." >&2; return 1; }
    flock -n 9 || { echo "Уже запущена другая копия dl-import." >&2; return 1; }

    ssh -n "${SSH_OPTS[@]}" "$REMOTE" true || { echo "Нет SSH-соединения с $REMOTE." >&2; return 1; }
    ssh -n "${SSH_OPTS[@]}" "$REMOTE" \
        'command -v bash >/dev/null && command -v mountpoint >/dev/null &&
         command -v df >/dev/null && command -v awk >/dev/null &&
         command -v find >/dev/null && command -v xargs >/dev/null &&
         command -v sha256sum >/dev/null && command -v sort >/dev/null &&
         command -v realpath >/dev/null && command -v sync >/dev/null &&
         command -v rsync >/dev/null && command -v findmnt >/dev/null &&
         command -v flock >/dev/null && command -v mv >/dev/null &&
         command -v du >/dev/null && command -v base64 >/dev/null' || {
            echo "На Raspberry Pi отсутствуют необходимые команды." >&2
            return 1
        }
    ssh -n "${SSH_OPTS[@]}" "$REMOTE" \
        'sha256sum -z </dev/null >/dev/null 2>&1 &&
         sort -z </dev/null >/dev/null 2>&1 &&
         df -B1 --output=size,used,avail / >/dev/null 2>&1' || {
            echo "На Raspberry Pi нет нужных GNU-расширений." >&2
            return 1
        }

    local exit_code=0
    resume_pending || exit_code=1
    import_local || exit_code=1
    return "$exit_code"
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
