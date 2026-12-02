#!/bin/bash
# Move every file under one path onto the disk in the pool that already holds most of it.

set -euo pipefail

IFS=: read -r -a disks <<< "${UNBALANCE_DISKS:-/mnt/disk1:/mnt/disk2:/mnt/disk3:/mnt/disk4}"
log_file="$PWD/unbalance.log"
run_id=$(printf '%04x%04x' "$RANDOM" "$RANDOM")

target_path=""
largest_disk=""
data_to_move=0
current_operation=""
disk_sizes=()

print_usage() {
    cat <<EOF
Usage: $(basename "$0") <path>

Move <path>, relative to each disk, onto the disk that holds most of it.

Example: $(basename "$0") 'movies/Inception (2010)'

Disks: ${disks[*]}
Set UNBALANCE_DISKS to a colon-separated list of mounts to change them.
EOF
}

# Print KiB as a human-readable size.
human() {
    awk -v k="$1" 'BEGIN {
        split("KiB MiB GiB TiB PiB", u, " "); i = 1
        while (k >= 1024 && i < 5) { k /= 1024; i++ }
        printf (k < 10 && i > 1 ? "%.1f%s" : "%d%s"), k, u[i]
    }'
}

log() {
    printf '[%s] [%s] %s\n' "$(date +'%Y-%m-%d %H:%M:%S')" "$run_id" "$1" | tee -a "$log_file"
    update_display
}

die() {
    log "❌ $1"
    exit 1
}

# Redraw a status screen; only on a terminal, so piped and logged runs stay plain.
update_display() {
    [ -t 1 ] || return 0
    clear
    echo "Path: $target_path"
    echo "-------------------"
    echo "Logs: $log_file (ID: $run_id)"
    echo "-------------------"
    echo "Path Usage:"
    for i in "${!disks[@]}"; do
        local size=${disk_sizes[$i]:-}
        if [ -z "$size" ]; then
            echo "${disks[$i]}: Not present"
        elif [ "${disks[$i]}" == "$largest_disk" ]; then
            echo "${disks[$i]}: $(human "$size") (Largest)"
        else
            echo "${disks[$i]}: $(human "$size")"
        fi
    done
    echo "-------------------"
    echo "Total data to move: $(human "$data_to_move")"
    echo "-------------------"
    echo "Current operation: ${current_operation:-N/A}"
    echo "-------------------"
    echo "Recent Logs:"
    grep -F "[$run_id]" "$log_file" | tail -n 15 | sed 's/^/  /'
    echo "-------------------"
}

check_disk_space() {
    local available
    available=$(df -Pk "$largest_disk" | awk 'NR == 2 { print $4 }')
    [ "$available" -ge "$data_to_move" ] ||
        die "Not enough space on $largest_disk. Required: $(human "$data_to_move"), Available: $(human "${available:-0}")"
}

confirm_action() {
    local reply=""
    read -r -p "$1 (y/n): " -n 1 reply || true
    echo
    [[ $reply =~ ^[Yy]$ ]]
}

scan_disks() {
    local i disk size largest_size=0 total_size=0 present=0
    current_operation="Scanning disks"
    log "Starting disk scan for path"
    for i in "${!disks[@]}"; do
        disk="${disks[$i]}"
        if [ -d "$disk/$target_path" ]; then
            size=$(du -sk "$disk/$target_path" | cut -f1)
            disk_sizes[i]=$size
            total_size=$((total_size + size))
            present=$((present + 1))
            log "Path present on $disk: $(human "$size")"
            if [ -z "$largest_disk" ] || [ "$size" -gt "$largest_size" ]; then
                largest_size=$size
                largest_disk=$disk
            fi
        else
            log "Path not present on $disk"
        fi
    done

    current_operation="Checking data balance"
    [ "$present" -gt 0 ] || die "Path not found on any disk"
    if [ "$present" -eq 1 ]; then
        log "✔️ Path is already on one disk: $largest_disk"
        exit 0
    fi

    data_to_move=$((total_size - largest_size))
    log "Path is largest on $largest_disk with $(human "$largest_size")"
    log "$(human "$data_to_move") of data should move to $largest_disk"
}

# rsync never overwrites a file already on the largest disk, so a name held by
# two disks stays on its source and stops the run instead of losing a copy.
move_files() {
    local disk removed leftover
    for disk in "${disks[@]}"; do
        [ "$disk" != "$largest_disk" ] && [ -d "$disk/$target_path" ] || continue

        current_operation="Moving files from $disk to $largest_disk"
        log "Starting file transfer from $disk to $largest_disk"
        rsync -avhXWE --numeric-ids --ignore-existing --remove-source-files --progress --log-file="$log_file" \
            "$disk/$target_path/" "$largest_disk/$target_path/" ||
            die "rsync failed for $disk/$target_path"
        log "Completed file transfer from $disk to $largest_disk"

        current_operation="Removing empty directories from $disk"
        removed=$(find "$disk/$target_path" -type d -empty -delete -print | wc -l | tr -d ' ')
        log "Removed $removed empty directories from $disk"

        if [ -e "$disk/$target_path" ]; then
            log "❌ Files left on $disk also exist on $largest_disk; resolve them by hand:"
            while IFS= read -r leftover; do
                log "  $leftover"
            done < <(find "$disk/$target_path" ! -type d)
            exit 1
        fi
    done

    current_operation="Operation complete"
    log "All files for '$target_path' have been moved to $largest_disk"
}

# Reject paths that would reach outside one directory per disk, such as "" or "..".
validate_path() {
    local part parts
    case "/$1/" in
        //) die "Path must not be empty" ;;
        //*) die "Path must be relative to the disks, not absolute: $1" ;;
    esac
    IFS=/ read -r -a parts <<< "$1"
    for part in "${parts[@]}"; do
        [ "$part" != ".." ] || die "Path must not contain '..': $1"
    done
    [ -n "${1//[\/.]/}" ] || die "Path must name a directory below the disk root: $1"
}

main() {
    case "${1:-}" in
        -h | --help) print_usage; exit 0 ;;
    esac
    if [ $# -ne 1 ]; then
        print_usage >&2
        exit 1
    fi
    command -v rsync > /dev/null || { echo "❌ rsync is not installed." >&2; exit 1; }

    target_path="${1%/}"
    touch "$log_file"
    log "🟢 Unbalance started for '$target_path'"
    validate_path "$target_path"
    scan_disks
    check_disk_space

    if ! confirm_action "Proceed with moving files?"; then
        log "Operation cancelled by user"
        exit 1
    fi
    move_files
    log "✔️ Path unbalanced successfully"
}

main "$@"
