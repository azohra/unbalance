#!/bin/bash
# Consolidate a MergerFS path onto a single disk so SnapRAID parity can recover
# from accidental directory deletion and MergerFS epmfs keeps future writes together.

set -euo pipefail

mode="move" # move | copy | clean | scan
dry_run=0
assume_yes=0
logging_enabled=0
explicit_target=""
min_free_raw="${UNBALANCE_MIN_FREE:-0}"
min_free_kib=0
parity_count="${UNBALANCE_PARITY:-}"
disks_spec="${UNBALANCE_DISKS:-}"
pool_mount="${UNBALANCE_POOL:-}"
log_file="${UNBALANCE_LOG:-$PWD/unbalance.log}"
run_id=$(printf '%04x%04x' "$RANDOM" "$RANDOM")

target_path="" target_disk="" largest_disk="" work_dir=""
target_idx=-1 largest_idx=-1
data_to_move=0 total_size=0 present_count=0 source_disk_count=0 source_file_count=0
already_on_target_files=0 already_on_target_kib=0

# Parallel arrays indexed by disk position (Bash 3.2 compatible; no declare -A).
disks=() disk_canonical=() disk_exists=() disk_present=()
disk_sizes=() disk_files=() disk_avail_kib=() disk_mounts=()
conflict_lines=() identical_lines=()

# ANSI 16-color palette (adapts to light/dark terminals; off when piped or NO_COLOR).
use_color=0 is_tty=0
c_reset="" c_bold="" c_dim="" c_red="" c_green="" c_yellow="" c_cyan=""

init_style() {
    [ -t 1 ] || return 0
    is_tty=1
    if [ -z "${NO_COLOR:-}" ] && [ "${TERM:-}" != "dumb" ]; then
        use_color=1
        c_reset=$'\033[0m' c_bold=$'\033[1m' c_dim=$'\033[2m'
        c_red=$'\033[31m' c_green=$'\033[32m' c_yellow=$'\033[33m' c_cyan=$'\033[36m'
    fi
}

cleanup() { [ -n "$work_dir" ] && [ -d "$work_dir" ] && rm -rf -- "$work_dir" || true; }
trap cleanup EXIT

stat_flavor="bsd"
stat -c '%s' /dev/null > /dev/null 2>&1 && stat_flavor="gnu"

file_size_bytes() {
    if [ "$stat_flavor" = "gnu" ]; then stat -c '%s' -- "$1"; else stat -f '%z' -- "$1"; fi
}

print_usage() {
    local prog active_disks
    prog=$(basename "$0")
    if (( ${#disks[@]} > 0 )); then
        active_disks="${disks[*]}"
    else
        active_disks="${disks_spec:-/mnt/disk1:/mnt/disk2:/mnt/disk3:/mnt/disk4}"
        active_disks="${active_disks//:/ }"
    fi
    cat <<EOF
Usage: $prog [options] <path>
       $prog --scan [options] [prefix]

Consolidate a MergerFS path onto one disk so SnapRAID can recover if the folder
is deleted, and so MergerFS epmfs keeps future writes on that disk.

Modes:
  (default)             Move files onto one disk and remove empty source dirs
  --copy                SnapRAID-safe phase 1: copy to target, leave sources intact
  --clean               SnapRAID-safe phase 2: verify and remove copied source files
  --scan                Audit immediate subdirectories split across multiple disks

Options:
  -n, --dry-run         Show the plan without copying, deleting, or writing logs
  -y, --yes             Skip confirmation prompt
  -t, --target <disk>   Consolidate onto a specific disk instead of auto-picking
  -m, --min-free <size> Keep at least <size> free on target (e.g. 50G, 500M)
  -p, --parity <n>      SnapRAID parity count; flag paths spanning more than n disks
  -d, --disks <list>    Colon-separated disk mounts (overrides UNBALANCE_DISKS)
      --pool <mount>    Discover disks from a MergerFS mount (Linux getfattr)
  -l, --log-file <path> Append run and rsync logs here (default: ./unbalance.log)
  -h, --help            Show this help

Examples:
  $prog --scan --parity 2 tv
  $prog --copy 'tv/Some Show (2024)'
  $prog --clean 'tv/Some Show (2024)'
  $prog --dry-run -m 50G 'movies/Inception (2010)'

Disks: $active_disks
Environment: UNBALANCE_DISKS, UNBALANCE_POOL, UNBALANCE_MIN_FREE, UNBALANCE_PARITY, UNBALANCE_LOG
EOF
}

# Format KiB as human-readable binary units in pure Bash (no forks).
human() {
    local val=$1 unit_idx=0
    local -a units=(KiB MiB GiB TiB PiB)
    if (( val < 0 )); then printf -- '-%s' "$(human "$(( -val ))")"; return; fi
    if (( val < 1024 )); then printf '%d %s' "$val" "${units[0]}"; return; fi
    local scaled=$(( val * 10 ))
    while (( scaled >= 10240 && unit_idx < 4 )); do
        scaled=$(( (scaled + 512) / 1024 ))
        unit_idx=$(( unit_idx + 1 ))
    done
    if (( scaled < 100 )); then
        printf '%d.%d %s' "$(( scaled / 10 ))" "$(( scaled % 10 ))" "${units[$unit_idx]}"
    else
        printf '%d %s' "$(( (scaled + 5) / 10 ))" "${units[$unit_idx]}"
    fi
}

parse_size_kib() {
    if [[ $1 =~ ^([0-9]+)([KkMmGgTtPp][Ii]?[Bb]?)?$ ]]; then
        local num="${BASH_REMATCH[1]}" unit="${BASH_REMATCH[2]}"
        case "${unit:0:1}" in
            '' | k | K) printf '%d' "$num" ;;
            m | M)      printf '%d' "$(( num * 1024 ))" ;;
            g | G)      printf '%d' "$(( num * 1024 * 1024 ))" ;;
            t | T)      printf '%d' "$(( num * 1024 * 1024 * 1024 ))" ;;
            p | P)      printf '%d' "$(( num * 1024 * 1024 * 1024 * 1024 ))" ;;
        esac
        return 0
    fi
    return 1
}

format_duration() {
    local s=$1
    if (( s < 60 )); then printf '%ds' "$s"
    elif (( s < 3600 )); then printf '%dm %02ds' "$(( s / 60 ))" "$(( s % 60 ))"
    else printf '%dh %02dm %02ds' "$(( s / 3600 ))" "$(( (s % 3600) / 60 ))" "$(( s % 60 ))"
    fi
}

plural() {
    if (( $1 == 1 )); then printf '%d %s' "$1" "$2"; else printf '%d %s' "$1" "$3"; fi
}

shell_quote() {
    if [[ $1 =~ ^[A-Za-z0-9_./:-]+$ ]]; then printf '%s' "$1"
    else printf "'%s'" "${1//\'/\'\\\'\'}"
    fi
}

render_bar() {
    local part=$1 total=$2 width=${3:-14} filled=0 empty i bar="" fill_ch="#" empty_ch="."
    if (( use_color )); then fill_ch="█"; empty_ch="░"; fi
    if (( total > 0 && part > 0 )); then
        filled=$(( (part * width + total / 2) / total ))
        if (( filled == 0 )); then filled=1; fi
        if (( filled > width )); then filled=$width; fi
    fi
    empty=$(( width - filled ))
    for (( i = 0; i < filled; i++ )); do bar+="$fill_ch"; done
    for (( i = 0; i < empty; i++ )); do bar+="$empty_ch"; done
    printf '%s' "$bar"
}

hr() {
    if (( use_color )); then
        printf '%s────────────────────────────────────────────────────────────────────────%s\n' "$c_dim" "$c_reset"
    else
        printf '%s\n' "------------------------------------------------------------------------"
    fi
}

disk_col_width() {
    local i w=12
    for i in "${!disks[@]}"; do
        (( disk_exists[i] )) || continue
        if (( ${#disks[$i]} > w )); then w=${#disks[$i]}; fi
    done
    printf '%d' "$w"
}

log_line() {
    if (( logging_enabled )); then
        printf '[%s] [%s] %s\n' "$(date +'%Y-%m-%d %H:%M:%S')" "$run_id" "$1" >> "$log_file"
    fi
}

info() { log_line "$1"; printf '%s\n' "$1"; }

warn() {
    log_line "WARNING: $1"
    if (( use_color )); then printf '%s!%s %s\n' "$c_yellow" "$c_reset" "$1" >&2
    else printf 'WARNING: %s\n' "$1" >&2
    fi
}

die() {
    log_line "ERROR: $1"
    if (( use_color )); then printf '%s✗%s %s\n' "$c_red" "$c_reset" "$1" >&2
    else printf 'ERROR: %s\n' "$1" >&2
    fi
    exit 1
}

print_issue_list() {
    local color=$1 header=$2 tag=$3 item
    shift 3
    printf '%s%s%s\n' "$color" "$header" "$c_reset" >&2
    for item in "$@"; do
        printf '  %s\n' "$item" >&2
        log_line "  ${tag}: $item"
    done
}

# Discover MergerFS branches via user.mergerfs.srcmounts xattr on <pool>/.mergerfs.
discover_pool_disks() {
    local mount="${1%/}" ctrl raw
    ctrl="$mount/.mergerfs"
    [ -e "$ctrl" ] || die "Not a MergerFS mount (missing $ctrl): $mount"
    command -v getfattr > /dev/null 2>&1 ||
        die "getfattr is required for --pool (install attr, or set UNBALANCE_DISKS)"
    raw=$(getfattr --only-values -n user.mergerfs.srcmounts "$ctrl" 2>/dev/null) ||
        die "Failed to read user.mergerfs.srcmounts from $ctrl"
    [ -n "$raw" ] || die "No branches reported by MergerFS mount: $mount"
    disks_spec="$raw"
}

load_disks() {
    local raw_spec d norm canon existing_idx seen any_exists=0
    local -a raw_disks=()

    if [ -n "$disks_spec" ]; then raw_spec="$disks_spec"
    elif [ -n "$pool_mount" ]; then discover_pool_disks "$pool_mount"; raw_spec="$disks_spec"
    else raw_spec="/mnt/disk1:/mnt/disk2:/mnt/disk3:/mnt/disk4"
    fi

    IFS=: read -r -a raw_disks <<< "$raw_spec"
    (( ${#raw_disks[@]} > 0 )) || die "No disks configured"

    for d in "${raw_disks[@]}"; do
        [ -n "$d" ] || die "Empty disk entry in disk list: $raw_spec"
        norm="$d"
        while [[ $norm == */ && $norm != "/" ]]; do norm="${norm%/}"; done
        if [ -d "$norm" ]; then
            canon=$(cd -P -- "$norm" 2>/dev/null && pwd -P) || canon="$norm"
            any_exists=1
        else
            canon="$norm"
        fi

        seen=0
        if (( ${#disk_canonical[@]} > 0 )); then
            for existing_idx in "${!disk_canonical[@]}"; do
                if [ "${disk_canonical[$existing_idx]}" = "$canon" ]; then seen=1; break; fi
            done
        fi
        (( seen )) && die "Duplicate disk configured: $norm"

        disks+=("$norm")
        disk_canonical+=("$canon")
        if [ -d "$norm" ]; then disk_exists+=(1); else disk_exists+=(0); fi
    done

    (( any_exists )) || die "None of the configured disks exist: ${disks[*]}"
}

# Reject paths that reach outside a directory beneath each disk root.
validate_path() {
    local raw=$1 norm part clean=""
    local -a parts=()

    [ -n "$raw" ] || die "Path must not be empty"
    [[ $raw != /* ]] || die "Path must be relative to the disks, not absolute: $raw"

    norm="$raw"
    while [[ $norm == */ ]]; do norm="${norm%/}"; done
    [ -n "$norm" ] || die "Path must name a directory below the disk root: $raw"

    IFS=/ read -r -a parts <<< "$norm"
    for part in "${parts[@]}"; do
        [ -n "$part" ] || continue
        [ "$part" != ".." ] || die "Path must not contain '..': $raw"
        [ "$part" != "." ] || die "Path must not contain '.': $raw"
        clean="${clean:+$clean/}$part"
    done
    [ -n "$clean" ] || die "Path must name a directory below the disk root: $raw"
    target_path="$clean"
}

# Parse POSIX df -Pk for a directory: emits "<avail_kib>\t<mount>".
# Anchors on the '%'-suffixed Capacity column so spaces in filesystem or mount names are safe.
df_info() {
    df -Pk -- "$1" 2>/dev/null | awk '
        NR == 2 {
            cap = 0
            for (i = 4; i <= NF; i++) if ($i ~ /^[0-9]+%$/) { cap = i; break }
            if (cap >= 4 && $(cap-1) ~ /^[0-9]+$/) {
                mnt = ""
                for (j = cap + 1; j <= NF; j++) mnt = (mnt == "" ? $j : mnt " " $j)
                printf "%s\t%s\n", $(cap-1), mnt
            }
        }
    '
}

entries_identical() {
    local a=$1 b=$2 sa sb
    if [ -L "$a" ] && [ -L "$b" ]; then [ "$(readlink -- "$a")" = "$(readlink -- "$b")" ]; return; fi
    [ ! -L "$a" ] && [ ! -L "$b" ] && [ -f "$a" ] && [ -f "$b" ] || return 1
    sa=$(file_size_bytes "$a") && sb=$(file_size_bytes "$b") && [ "$sa" = "$sb" ] || return 1
    cmp -s -- "$a" "$b"
}

resolve_explicit_target() {
    local req=$1 canon i
    while [[ $req == */ && $req != "/" ]]; do req="${req%/}"; done
    if [ -d "$req" ]; then canon=$(cd -P -- "$req" 2>/dev/null && pwd -P) || canon="$req"; else canon="$req"; fi
    for i in "${!disks[@]}"; do
        if [ "${disks[$i]}" = "$req" ] || [ "${disk_canonical[$i]}" = "$canon" ]; then
            (( disk_exists[i] )) || die "Target disk does not exist: ${disks[$i]}"
            target_idx=$i; target_disk="${disks[$i]}"
            return 0
        fi
    done
    die "Target disk is not in the configured disk list: $1"
}

# Scan every disk in parallel for df stats, path usage, file count, and manifests.
scan_disks() {
    local i disk full
    local -a pids=()

    work_dir=$(mktemp -d "${TMPDIR:-/tmp}/unbalance.XXXXXX")

    for i in "${!disks[@]}"; do
        disk="${disks[$i]}"
        (
            if (( ! disk_exists[i] )); then printf 'missing\n' > "$work_dir/kind.$i"; exit 0; fi

            local df_out
            df_out=$(df_info "$disk")
            if [ -z "$df_out" ]; then
                printf 'Failed to read disk space for %s\n' "$disk" > "$work_dir/err.$i"
                exit 1
            fi
            printf '%s\n' "$df_out" > "$work_dir/df.$i"

            full="$disk/$target_path"
            if [ -L "$full" ]; then
                printf 'symlink\n' > "$work_dir/kind.$i"
            elif [ -d "$full" ]; then
                local size count
                size=$(du -sk -- "$full" | awk '{ print $1 }')
                if ! [[ $size =~ ^[0-9]+$ ]]; then
                    printf 'Failed to measure size of %s\n' "$full" > "$work_dir/err.$i"
                    exit 1
                fi
                (cd -- "$full" && find . ! -type d -print) > "$work_dir/files.$i"
                (cd -- "$full" && find . -mindepth 1 -type d -print) > "$work_dir/dirs.$i"
                count=$(wc -l < "$work_dir/files.$i" | tr -d ' ')
                printf 'dir\n' > "$work_dir/kind.$i"
                printf '%s\t%s\n' "$size" "$count" > "$work_dir/stat.$i"
            elif [ -e "$full" ]; then
                printf 'file\n' > "$work_dir/kind.$i"
            else
                printf 'absent\n' > "$work_dir/kind.$i"
            fi
        ) &
        pids[i]=$!
    done

    local scan_failed=0
    for i in "${!pids[@]}"; do
        wait "${pids[$i]}" || scan_failed=1
    done
    if (( scan_failed )); then
        for i in "${!disks[@]}"; do
            if [ -s "$work_dir/err.$i" ]; then die "$(cat "$work_dir/err.$i")"; fi
        done
        die "Disk scan failed"
    fi

    local kind a_kib mnt sz fc largest_size=-1
    total_size=0 present_count=0 largest_idx=-1 largest_disk=""

    for i in "${!disks[@]}"; do
        disk="${disks[$i]}"
        kind=$(cat "$work_dir/kind.$i")
        disk_present[i]=0 disk_sizes[i]=0 disk_files[i]=0 disk_avail_kib[i]=0 disk_mounts[i]=""

        if [ "$kind" = "missing" ]; then
            warn "Configured disk does not exist (skipping): $disk"
            continue
        fi

        IFS=$'\t' read -r a_kib mnt < "$work_dir/df.$i"
        disk_avail_kib[i]=$a_kib disk_mounts[i]=$mnt

        case "$kind" in
            symlink) die "Refusing to follow symlink at $disk/$target_path" ;;
            file)    die "Path is a regular file, not a directory: $disk/$target_path" ;;
            absent)  log_line "Path not present on $disk ($(human "$a_kib") free)" ;;
            dir)
                IFS=$'\t' read -r sz fc < "$work_dir/stat.$i"
                disk_present[i]=1 disk_sizes[i]=$sz disk_files[i]=$fc
                total_size=$(( total_size + sz ))
                present_count=$(( present_count + 1 ))
                log_line "Path present on $disk: $(human "$sz") ($fc files, $(human "$a_kib") free)"

                # Pick largest by size; break ties by file count, then most free space.
                if (( largest_idx < 0 )) ||
                   (( sz > largest_size )) ||
                   (( sz == largest_size && fc > disk_files[largest_idx] )) ||
                   (( sz == largest_size && fc == disk_files[largest_idx] && a_kib > disk_avail_kib[largest_idx] )); then
                    largest_size=$sz largest_idx=$i largest_disk=$disk
                fi
                ;;
        esac
    done

    (( present_count > 0 )) || die "Path '$target_path' not found on any disk"
}

# Prefer the disk holding the most of <path> that fits remaining data + min_free_kib,
# falling back to another disk holding <path>, then the freest pool disk that fits.
select_target_disk() {
    local i needed best_idx=-1

    if [ -n "$explicit_target" ]; then
        resolve_explicit_target "$explicit_target"
    elif [ "$mode" = "clean" ]; then
        target_idx=$largest_idx target_disk=$largest_disk
    else
        needed=$(( total_size - disk_sizes[largest_idx] ))
        if (( disk_avail_kib[largest_idx] >= needed + min_free_kib )); then
            target_idx=$largest_idx target_disk=$largest_disk
        else
            for i in "${!disks[@]}"; do
                (( disk_exists[i] && disk_present[i] )) || continue
                needed=$(( total_size - disk_sizes[i] ))
                (( disk_avail_kib[i] >= needed + min_free_kib )) || continue
                if (( best_idx < 0 )) ||
                   (( disk_sizes[i] > disk_sizes[best_idx] )) ||
                   (( disk_sizes[i] == disk_sizes[best_idx] && disk_avail_kib[i] > disk_avail_kib[best_idx] )); then
                    best_idx=$i
                fi
            done
            if (( best_idx < 0 )); then
                for i in "${!disks[@]}"; do
                    (( disk_exists[i] )) || continue
                    needed=$(( total_size - disk_sizes[i] ))
                    (( disk_avail_kib[i] >= needed + min_free_kib )) || continue
                    if (( best_idx < 0 )) || (( disk_avail_kib[i] > disk_avail_kib[best_idx] )); then
                        best_idx=$i
                    fi
                done
            fi
            if (( best_idx >= 0 )); then
                target_idx=$best_idx target_disk="${disks[$best_idx]}"
            else
                target_idx=$largest_idx target_disk=$largest_disk
            fi
        fi
    fi

    data_to_move=$(( total_size - disk_sizes[target_idx] ))
    source_disk_count=0 source_file_count=0
    for i in "${!disks[@]}"; do
        if (( i != target_idx && disk_present[i] )); then
            source_disk_count=$(( source_disk_count + 1 ))
            source_file_count=$(( source_file_count + disk_files[i] ))
        fi
    done

    if (( source_disk_count == 0 )); then
        render_plan
        if (( use_color )); then
            printf '%s✓%s Path is already consolidated on %s%s%s\n' \
                "$c_green" "$c_reset" "$c_bold" "$target_disk" "$c_reset"
        else
            printf 'Path is already consolidated on %s\n' "$target_disk"
        fi
        log_line "Path is already consolidated on $target_disk"
        exit 0
    fi
}

# Pre-flight collision check across all disks holding the path: catches duplicate
# file names (separating conflicts from identical copies) and file-vs-dir clashes.
check_collisions() {
    local i tagged="$work_dir/entries.tsv" dupes="$work_dir/dupes.tsv" clashes="$work_dir/clashes.tsv"
    : > "$tagged"
    for i in "${!disks[@]}"; do
        (( disk_present[i] )) || continue
        awk -v idx="$i" '{ sub(/^\.\//, ""); print "F\t" idx "\t" $0 }' "$work_dir/files.$i" >> "$tagged"
        awk -v idx="$i" '{ sub(/^\.\//, ""); print "D\t" idx "\t" $0 }' "$work_dir/dirs.$i" >> "$tagged"
    done

    awk -F'\t' -v clash_out="$clashes" '
        $1 == "F" { f_list[$3] = ($3 in f_cnt ? f_list[$3] "," $2 : $2); f_cnt[$3]++ }
        $1 == "D" { d_list[$3] = ($3 in d_seen ? d_list[$3] "," $2 : $2); d_seen[$3] = 1 }
        END {
            for (p in f_cnt) {
                if (p in d_seen) print f_list[p] "\t" d_list[p] "\t" p > clash_out
                else if (f_cnt[p] > 1) print f_list[p] "\t" p
            }
        }
    ' "$tagged" | LC_ALL=C sort -t$'\t' -k2,2 > "$dupes"

    if [ -s "$clashes" ]; then
        local f_csv d_csv rel f_names d_names idx
        local -a f_arr=() d_arr=()
        while IFS=$'\t' read -r f_csv d_csv rel; do
            IFS=, read -r -a f_arr <<< "$f_csv"
            IFS=, read -r -a d_arr <<< "$d_csv"
            f_names="" d_names=""
            for idx in "${f_arr[@]}"; do f_names="${f_names:+$f_names, }${disks[$idx]}"; done
            for idx in "${d_arr[@]}"; do d_names="${d_names:+$d_names, }${disks[$idx]}"; done
            conflict_lines+=("$rel (file on $f_names vs directory on $d_names)")
        done < <(LC_ALL=C sort -t$'\t' -k3,3 "$clashes")
    fi

    [ -s "$dupes" ] || return 0

    local idxs_csv rel ref_idx idx ref_path cmp_path all_same detail extra_copies bytes
    local -a idxs=()
    while IFS=$'\t' read -r idxs_csv rel; do
        IFS=, read -r -a idxs <<< "$idxs_csv"
        ref_idx="${idxs[0]}"
        for idx in "${idxs[@]}"; do
            if (( idx == target_idx )); then ref_idx=$idx; break; fi
        done

        ref_path="${disks[$ref_idx]}/$target_path/$rel"
        all_same=1 detail=""
        for idx in "${idxs[@]}"; do
            (( idx == ref_idx )) && continue
            cmp_path="${disks[$idx]}/$target_path/$rel"
            if ! entries_identical "$ref_path" "$cmp_path"; then all_same=0; fi
            detail="${detail:+$detail, }${disks[$idx]}"
        done

        if (( all_same )); then
            identical_lines+=("$rel ($detail == ${disks[$ref_idx]})")
            if (( ref_idx == target_idx )); then
                extra_copies=$(( ${#idxs[@]} - 1 ))
                already_on_target_files=$(( already_on_target_files + extra_copies ))
                if [ -f "$ref_path" ] && [ ! -L "$ref_path" ]; then
                    bytes=$(file_size_bytes "$ref_path" 2>/dev/null || printf '0')
                    already_on_target_kib=$(( already_on_target_kib + extra_copies * ((bytes + 1023) / 1024) ))
                fi
            fi
        else
            conflict_lines+=("$rel (${disks[$ref_idx]} vs $detail)")
        fi
    done < "$dupes"

    if [ "$mode" = "copy" ] && (( already_on_target_kib > 0 )); then
        data_to_move=$(( data_to_move - already_on_target_kib ))
        if (( data_to_move < 0 )); then data_to_move=0; fi
    fi
}

check_disk_space() {
    [ "$mode" = "clean" ] && return 0
    local avail=${disk_avail_kib[$target_idx]} required=$(( data_to_move + min_free_kib ))
    if (( avail < required )); then
        if (( min_free_kib > 0 )); then
            die "Not enough space on $target_disk. Need: $(human "$data_to_move") + $(human "$min_free_kib") min-free, Available: $(human "$avail")"
        fi
        die "Not enough space on $target_disk. Required: $(human "$data_to_move"), Available: $(human "$avail")"
    fi
}

render_plan() {
    local mode_label mode_color i j size fc avail after bar tag disk_w shared_mounts=""
    case "$mode" in
        move)  mode_label="MOVE";                   mode_color="$c_cyan" ;;
        copy)  mode_label="COPY (SnapRAID-safe)";   mode_color="$c_green" ;;
        clean) mode_label="CLEAN (verify & prune)"; mode_color="$c_yellow" ;;
    esac
    if (( dry_run )); then mode_label="$mode_label · DRY RUN"; fi
    disk_w=$(disk_col_width)

    echo
    printf '%sunbalance%s  %s[%s]%s  %sID: %s%s\n' \
        "$c_bold" "$c_reset" "$mode_color" "$mode_label" "$c_reset" "$c_dim" "$run_id" "$c_reset"
    printf 'Path:      %s%s%s\n' "$c_bold" "$target_path" "$c_reset"
    if (( ! dry_run )); then printf 'Log:       %s%s%s\n' "$c_dim" "$log_file" "$c_reset"; fi
    hr

    for i in "${!disks[@]}"; do
        (( disk_exists[i] )) || continue
        for (( j = i + 1; j < ${#disks[@]}; j++ )); do
            (( disk_exists[j] )) || continue
            if [ -n "${disk_mounts[$i]}" ] && [ "${disk_mounts[$i]}" = "${disk_mounts[$j]}" ]; then
                shared_mounts="${disk_mounts[$i]}"; break 2
            fi
        done
    done

    printf '%s%-*s  %-14s %10s %7s %11s  %s%s\n' \
        "$c_dim" "$disk_w" "DISK" "SHARE" "SIZE" "FILES" "FREE" "ROLE" "$c_reset"

    for i in "${!disks[@]}"; do
        (( disk_exists[i] )) || continue
        size=${disk_sizes[$i]} fc=${disk_files[$i]} avail=${disk_avail_kib[$i]}
        if (( disk_present[i] )); then bar=$(render_bar "$size" "$total_size" 14)
        else bar=$(render_bar 0 1 14)
        fi

        if (( i == target_idx )); then
            if [ "$mode" = "clean" ]; then tag="${c_green}★ target (keep)${c_reset}"
            elif (( i != largest_idx )) && [ -z "$explicit_target" ]; then tag="${c_green}★ target (fallback)${c_reset}"
            else tag="${c_green}★ target${c_reset}"
            fi
            printf '%s%-*s%s  %s%s%s %10s %7s %11s  %b\n' \
                "$c_bold" "$disk_w" "${disks[$i]}" "$c_reset" "$c_green" "$bar" "$c_reset" \
                "$(human "$size")" "$fc" "$(human "$avail")" "$tag"
        elif (( disk_present[i] )); then
            case "$mode" in
                move)  tag="${c_cyan}→ move${c_reset}" ;;
                copy)  tag="${c_cyan}→ copy${c_reset}" ;;
                clean) tag="${c_yellow}× clean${c_reset}" ;;
            esac
            if (( i == largest_idx && target_idx != largest_idx )) && [ -z "$explicit_target" ]; then
                tag="${tag} ${c_red}(largest, insufficient space)${c_reset}"
            fi
            printf '%-*s  %s%s%s %10s %7s %11s  %b\n' \
                "$disk_w" "${disks[$i]}" "$c_cyan" "$bar" "$c_reset" \
                "$(human "$size")" "$fc" "$(human "$avail")" "$tag"
        else
            printf '%s%-*s  %s %10s %7s %11s  · absent%s\n' \
                "$c_dim" "$disk_w" "${disks[$i]}" "$bar" "-" "-" "$(human "$avail")" "$c_reset"
        fi
    done

    hr

    if (( present_count > 1 )); then
        if [ -n "$parity_count" ]; then
            if (( present_count > parity_count )); then
                printf '%s▲ SnapRAID risk:%s split across %d disks (> %d parity — folder delete can lose data)\n' \
                    "$c_red" "$c_reset" "$present_count" "$parity_count"
            else
                printf '%s● SnapRAID:%s split across %d disks (within %d parity; %d disk margin left)\n' \
                    "$c_yellow" "$c_reset" "$present_count" "$parity_count" "$(( parity_count - present_count ))"
            fi
        else
            printf 'Spread:    %d of %d disks\n' "$present_count" "${#disks[@]}"
        fi
    fi

    if [ "$mode" = "clean" ]; then
        printf 'Reclaim:   %s%s%s across %s (verified against %s)\n' \
            "$c_bold" "$(human "$data_to_move")" "$c_reset" \
            "$(plural "$source_disk_count" "source disk" "source disks")" "$target_disk"
    elif (( source_disk_count > 0 )); then
        after=$(( disk_avail_kib[target_idx] - data_to_move ))
        printf 'Transfer:  %s%s%s from %s → %s%s%s\n' \
            "$c_bold" "$(human "$data_to_move")" "$c_reset" \
            "$(plural "$source_disk_count" "disk" "disks")" "$c_bold" "$target_disk" "$c_reset"
        if (( after >= 0 )); then
            printf 'Headroom:  %s free → %s after' "$(human "${disk_avail_kib[$target_idx]}")" "$(human "$after")"
            if (( min_free_kib > 0 )); then printf ' (min-free: %s)' "$(human "$min_free_kib")"; fi
            echo
        fi
        if (( already_on_target_files > 0 )) && [ "$mode" = "copy" ]; then
            printf '%sSkipped:%s   %s (%s) already on %s\n' \
                "$c_dim" "$c_reset" "$(plural "$already_on_target_files" "identical file" "identical files")" \
                "$(human "$already_on_target_kib")" "$target_disk"
        fi
        if [ "$mode" = "move" ]; then
            printf '%sNote:%s      Direct move removes sources before sync; use --copy + snapraid sync + --clean for zero-gap SnapRAID parity.\n' \
                "$c_dim" "$c_reset"
        fi
    fi

    if [ -n "$shared_mounts" ] && (( is_tty )); then
        printf '%s! Note:%s    Multiple configured disks share mount %s (verify all drives are mounted).\n' \
            "$c_yellow" "$c_reset" "$shared_mounts"
    fi
    echo
}

confirm_action() {
    if (( assume_yes )); then return 0; fi
    local reply=""
    read -r -p "$1 (y/n): " -n 1 reply || true
    echo
    [[ $reply =~ ^[Yy]$ ]]
}

enforce_collision_policy() {
    if (( ${#conflict_lines[@]} > 0 )); then
        log_line "Pre-flight aborted: ${#conflict_lines[@]} conflicting file(s)"
        print_issue_list "$c_red" \
            "✗ Conflicting files exist on multiple disks with different content; resolve by hand:" \
            "CONFLICT" "${conflict_lines[@]}"
        if (( ${#identical_lines[@]} > 0 )); then
            print_issue_list "$c_yellow" \
                "Additionally, $(plural "${#identical_lines[@]}" "identical duplicate exists" "identical duplicates exist") on multiple disks:" \
                "DUPLICATE" "${identical_lines[@]}"
        fi
        exit 1
    fi

    if [ "$mode" = "move" ] && (( ${#identical_lines[@]} > 0 )); then
        log_line "Pre-flight aborted: ${#identical_lines[@]} duplicate file(s) present on multiple disks"
        print_issue_list "$c_yellow" \
            "✗ Files already exist on multiple disks (byte-identical); keeping all copies:" \
            "DUPLICATE" "${identical_lines[@]}"
        printf 'Resolve by hand, or run --clean after snapraid sync to remove verified duplicates.\n' >&2
        exit 1
    fi
}

run_transfer() {
    local i disk step=0 removed leftover total_removed=0 start_secs=$SECONDS elapsed verb="Moving" done_verb="Consolidated"
    local -a rsync_opts=(-aHXW --numeric-ids --ignore-existing --log-file="$log_file")

    if [ "$mode" = "move" ]; then
        rsync_opts+=(--remove-source-files)
    else
        verb="Copying" done_verb="Copied"
    fi
    if (( is_tty )); then
        rsync_opts+=(--human-readable --no-inc-recursive --info=progress2)
    fi

    mkdir -p -- "$target_disk/$target_path"

    for i in "${!disks[@]}"; do
        (( i != target_idx && disk_present[i] )) || continue
        disk="${disks[$i]}"
        step=$(( step + 1 ))

        printf '%s[%d/%d]%s %s %s (%s) from %s → %s\n' \
            "$c_cyan" "$step" "$source_disk_count" "$c_reset" "$verb" \
            "$(human "${disk_sizes[$i]}")" "$(plural "${disk_files[$i]}" "file" "files")" "$disk" "$target_disk"
        log_line "$verb from $disk to $target_disk ($(human "${disk_sizes[$i]}"))"

        rsync "${rsync_opts[@]}" -- "$disk/$target_path/" "$target_disk/$target_path/" ||
            die "rsync failed for $disk/$target_path"
        log_line "Completed rsync from $disk to $target_disk"

        if [ "$mode" = "move" ]; then
            removed=$(find "$disk/$target_path" -type d -empty -delete -print | wc -l | tr -d ' ')
            total_removed=$(( total_removed + removed ))
            log_line "Removed $removed empty directories from $disk"

            # Defense-in-depth if a file appeared mid-transfer and was skipped by --ignore-existing.
            if [ -e "$disk/$target_path" ] || [ -L "$disk/$target_path" ]; then
                log_line "Files left on $disk also exist on $target_disk"
                printf '%s✗ Files left on %s also exist on %s; resolve by hand:%s\n' \
                    "$c_red" "$disk" "$target_disk" "$c_reset" >&2
                while IFS= read -r leftover; do
                    printf '  %s\n' "$leftover" >&2
                    log_line "  $leftover"
                done < <(find "$disk/$target_path" ! -type d)
                exit 1
            fi
        fi
    done

    elapsed=$(( SECONDS - start_secs ))
    echo
    hr
    printf '%s✓ %s%s %s onto %s in %s' \
        "$c_green" "$done_verb" "$c_reset" "$(human "$data_to_move")" "$target_disk" "$(format_duration "$elapsed")"
    if (( elapsed > 0 && data_to_move > 0 )); then
        printf ' (%s/s)' "$(human "$(( data_to_move / elapsed ))")"
    fi

    if [ "$mode" = "move" ]; then
        printf ' · removed %s\n' "$(plural "$total_removed" "empty dir" "empty dirs")"
        log_line "Consolidated '$target_path' onto $target_disk in $(format_duration "$elapsed") ($total_removed empty dirs removed)"
    else
        printf ' (source files untouched)\n\n%sNext steps (SnapRAID-safe):%s\n' "$c_bold" "$c_reset"
        printf '  1. snapraid diff                     %s# confirm new copies show as "copy"%s\n' "$c_dim" "$c_reset"
        printf '  2. snapraid sync                     %s# write copies into parity%s\n' "$c_dim" "$c_reset"
        printf '  3. %s --clean --target %s %s\n' \
            "$(basename "$0")" "$(shell_quote "$target_disk")" "$(shell_quote "$target_path")"
        printf '  4. snapraid sync                     %s# record source removals%s\n' "$c_dim" "$c_reset"
        log_line "Copied '$target_path' onto $target_disk in $(format_duration "$elapsed"); sources kept for SnapRAID sync"
    fi
}

# Phase 2 (--clean): verify every source entry matches target byte-for-byte
# before deleting verified copies and empty source directories.
verify_and_clean() {
    local i disk rel src dst verified=0 total_to_verify=$source_file_count
    local -a missing_files=() differing_files=()

    if (( total_to_verify > 0 )); then
        printf 'Verifying %s byte-for-byte against %s...\n' \
            "$(plural "$total_to_verify" "source file" "source files")" "$target_disk"
    fi

    for i in "${!disks[@]}"; do
        (( i != target_idx && disk_present[i] )) || continue
        disk="${disks[$i]}"
        while IFS= read -r rel; do
            rel="${rel#./}"
            src="$disk/$target_path/$rel" dst="$target_disk/$target_path/$rel"
            if [ ! -e "$dst" ] && [ ! -L "$dst" ]; then
                missing_files+=("$src (not on $target_disk)")
            elif ! entries_identical "$src" "$dst"; then
                differing_files+=("$src != $dst")
            else
                verified=$(( verified + 1 ))
            fi
        done < "$work_dir/files.$i"
    done

    if (( ${#missing_files[@]} > 0 )) || (( ${#differing_files[@]} > 0 )); then
        if (( ${#missing_files[@]} > 0 )); then
            print_issue_list "$c_red" \
                "✗ $(plural "${#missing_files[@]}" "source file" "source files") missing on $target_disk (run --copy first); nothing deleted:" \
                "MISSING" "${missing_files[@]}"
        fi
        if (( ${#differing_files[@]} > 0 )); then
            print_issue_list "$c_red" \
                "✗ $(plural "${#differing_files[@]}" "source file" "source files") differ from $target_disk; nothing deleted:" \
                "DIFFERS" "${differing_files[@]}"
        fi
        exit 1
    fi

    if (( total_to_verify == 1 )); then
        printf '%s✓ Verified%s 1/1 file matches %s byte-for-byte.\n' "$c_green" "$c_reset" "$target_disk"
    else
        printf '%s✓ Verified%s %d/%d files match %s byte-for-byte.\n' \
            "$c_green" "$c_reset" "$verified" "$total_to_verify" "$target_disk"
    fi

    if (( dry_run )); then
        printf '%sDry run:%s no files deleted.\n' "$c_dim" "$c_reset"
        return 0
    fi

    local clean_prompt
    if (( verified == 0 )); then
        clean_prompt="Remove empty source directories on $(plural "$source_disk_count" "disk" "disks")?"
    else
        clean_prompt="Delete $(plural "$verified" "verified source copy" "verified source copies") (ensure snapraid sync already ran)?"
    fi
    confirm_action "$clean_prompt" || { info "Operation cancelled by user"; exit 1; }

    local removed total_removed=0 deleted=0 start_secs=$SECONDS
    for i in "${!disks[@]}"; do
        (( i != target_idx && disk_present[i] )) || continue
        disk="${disks[$i]}"
        while IFS= read -r rel; do
            rel="${rel#./}"
            src="$disk/$target_path/$rel" dst="$target_disk/$target_path/$rel"
            if [ ! -e "$dst" ] && [ ! -L "$dst" ]; then die "Target file vanished before cleanup: $dst"; fi
            rm -- "$src"
            deleted=$(( deleted + 1 ))
        done < "$work_dir/files.$i"

        removed=$(find "$disk/$target_path" -type d -empty -delete -print | wc -l | tr -d ' ')
        total_removed=$(( total_removed + removed ))
        log_line "Cleaned $disk/$target_path ($removed empty dirs removed)"
    done

    echo
    hr
    printf '%s✓ Cleaned%s %s (%s reclaimed) and %s in %s\n' \
        "$c_green" "$c_reset" "$(plural "$deleted" "verified copy" "verified copies")" \
        "$(human "$data_to_move")" "$(plural "$total_removed" "empty dir" "empty dirs")" \
        "$(format_duration "$(( SECONDS - start_secs ))")"
    printf '%sNext step:%s run %ssnapraid sync%s to record the removed source copies.\n' \
        "$c_bold" "$c_reset" "$c_bold" "$c_reset"
    log_line "Cleaned '$target_path': $deleted verified copies removed, $total_removed empty dirs removed"
}

# --scan [prefix]: list immediate child directories split across 2+ disks.
# Lists names first and runs batched du only on split directories, in parallel.
run_scan() {
    local prefix=${1:-} i disk base
    local -a pids=()

    if [ -n "$prefix" ]; then validate_path "$prefix"; prefix="$target_path"; fi
    work_dir=$(mktemp -d "${TMPDIR:-/tmp}/unbalance-scan.XXXXXX")

    for i in "${!disks[@]}"; do
        disk="${disks[$i]}"
        (
            : > "$work_dir/dirs.$i"
            (( disk_exists[i] )) || exit 0
            base="$disk${prefix:+/$prefix}"
            if [ ! -d "$base" ]; then printf '0\n' > "$work_dir/has_base.$i"; exit 0; fi
            printf '1\n' > "$work_dir/has_base.$i"
            (cd -- "$base" && find . -mindepth 1 -maxdepth 1 -type d ! -type l -print) |
                sed 's|^\./||' |
                awk -v is_root="$([ -z "$prefix" ] && echo 1 || echo 0)" '
                    is_root && ($0 == "lost+found" || $0 ~ /^\.snapraid/ || $0 ~ /^\.Trash/ || $0 == "$RECYCLE.BIN" || $0 == "System Volume Information") { next }
                    { print }
                ' > "$work_dir/dirs.$i"
        ) &
        pids[i]=$!
    done
    for i in "${!pids[@]}"; do wait "${pids[$i]}" || die "Scan failed while listing directories"; done

    if [ -n "$prefix" ]; then
        local any_base=0
        for i in "${!disks[@]}"; do
            if [ -f "$work_dir/has_base.$i" ] && [ "$(cat "$work_dir/has_base.$i")" = "1" ]; then any_base=1; break; fi
        done
        (( any_base )) || die "Path '$prefix' not found on any disk"
    fi

    local counts_file="$work_dir/counts.tsv" split_names="$work_dir/split_names.txt" total_dirs split_count
    awk '{ c[$0]++ } END { for (d in c) print c[d] "\t" d }' "$work_dir"/dirs.* > "$counts_file"
    total_dirs=$(wc -l < "$counts_file" | tr -d ' ')
    awk -F'\t' '$1 >= 2 { print $2 }' "$counts_file" > "$split_names"
    split_count=$(wc -l < "$split_names" | tr -d ' ')

    echo
    printf '%sunbalance%s  %s[SCAN]%s  %s%s%s\n' \
        "$c_bold" "$c_reset" "$c_cyan" "$c_reset" "$c_bold" "${prefix:-<disk root>}" "$c_reset"
    printf 'Disks:     %d configured' "${#disks[@]}"
    if [ -n "$parity_count" ]; then printf ' · SnapRAID parity: %d' "$parity_count"; fi
    echo
    hr

    if (( total_dirs == 0 )); then printf 'No subdirectories found under %s.\n' "${prefix:-<disk root>}"; return 0; fi
    if (( split_count == 0 )); then
        printf '%s✓ All %s under %s are already on a single disk.%s\n' \
            "$c_green" "$(plural "$total_dirs" "directory" "directories")" "${prefix:-<disk root>}" "$c_reset"
        return 0
    fi

    pids=()
    for i in "${!disks[@]}"; do
        disk="${disks[$i]}"
        (
            : > "$work_dir/du.$i"
            (( disk_exists[i] )) || exit 0
            base="$disk${prefix:+/$prefix}"
            [ -d "$base" ] || exit 0
            cd -- "$base"
            local name
            local -a batch=()
            while IFS= read -r name; do
                if [ -d "$name" ] && [ ! -L "$name" ]; then
                    batch+=("$name")
                    if (( ${#batch[@]} >= 200 )); then
                        du -sk -- "${batch[@]}" | DISK="$disk" awk -F'\t' '{ print $2 "\t" ENVIRON["DISK"] "\t" $1 }' >> "$work_dir/du.$i"
                        batch=()
                    fi
                fi
            done < "$split_names"
            if (( ${#batch[@]} > 0 )); then
                du -sk -- "${batch[@]}" | DISK="$disk" awk -F'\t' '{ print $2 "\t" ENVIRON["DISK"] "\t" $1 }' >> "$work_dir/du.$i"
            fi
        ) &
        pids[i]=$!
    done
    for i in "${!pids[@]}"; do wait "${pids[$i]}" || die "Scan failed while measuring disk usage"; done

    local report="$work_dir/report.tsv" disk_w
    awk -F'\t' '
        {
            name = $1; d = $2; sz = $3 + 0; cnt[name]++; tot[name] += sz
            if (!(name in max_sz) || sz > max_sz[name]) { max_sz[name] = sz; max_d[name] = d }
        }
        END {
            for (name in cnt)
                if (cnt[name] >= 2)
                    printf "%d\t%d\t%d\t%s\t%s\n", cnt[name], tot[name] - max_sz[name], tot[name], max_d[name], name
        }
    ' "$work_dir"/du.* | LC_ALL=C sort -t$'\t' -k1,1nr -k2,2nr > "$report"

    disk_w=$(disk_col_width)
    printf '%s%-10s %6s %10s %10s  %-*s  %s%s\n' \
        "$c_dim" "STATUS" "DISKS" "TOTAL" "TO MOVE" "$disk_w" "LARGEST" "PATH" "$c_reset"

    local spread move_kib tot_kib lg_disk name rel_display status_str at_risk=0 sum_move_kib=0 first_path=""
    while IFS=$'\t' read -r spread move_kib tot_kib lg_disk name; do
        rel_display="${prefix:+$prefix/}$name"
        if [ -z "$first_path" ]; then first_path="$rel_display"; fi
        sum_move_kib=$(( sum_move_kib + move_kib ))

        if [ -n "$parity_count" ] && (( spread > parity_count )); then
            at_risk=$(( at_risk + 1 ))
            status_str="${c_red}▲ >${parity_count}P RISK${c_reset}"
        else
            status_str="${c_yellow}● SPLIT   ${c_reset}"
        fi
        printf '%b %4d/%-2d %10s %10s  %-*s  %s\n' \
            "$status_str" "$spread" "${#disks[@]}" "$(human "$tot_kib")" "$(human "$move_kib")" \
            "$disk_w" "$lg_disk" "$rel_display"
    done < "$report"

    hr
    printf 'Summary:   %s%d of %d%s directories split · %s%s%s total to consolidate\n' \
        "$c_bold" "$split_count" "$total_dirs" "$c_reset" "$c_bold" "$(human "$sum_move_kib")" "$c_reset"
    if [ -n "$parity_count" ] && (( at_risk > 0 )); then
        local span_verb="span" parity_noun="disks"
        if (( at_risk == 1 )); then span_verb="spans"; fi
        if (( parity_count == 1 )); then parity_noun="disk"; fi
        printf '%s▲ Warning:%s %s %s more than %d parity %s (accidental delete can lose data).\n' \
            "$c_red" "$c_reset" "$(plural "$at_risk" "path" "paths")" "$span_verb" "$parity_count" "$parity_noun"
    fi
    if [ -n "$first_path" ]; then
        printf '%sNext:%s      %s --copy %s\n' "$c_dim" "$c_reset" "$(basename "$0")" "$(shell_quote "$first_path")"
    fi
}

parse_args() {
    local -a positional=()
    local mode_set=0

    while (( $# > 0 )); do
        case "$1" in
            -h | --help)  print_usage; exit 0 ;;
            --copy | --clean | --scan)
                (( mode_set )) && die "Choose only one mode (--copy, --clean, or --scan)"
                mode="${1#--}"; mode_set=1; shift ;;
            -n | --dry-run) dry_run=1; shift ;;
            -y | --yes)     assume_yes=1; shift ;;
            -t | --target)   (( $# >= 2 )) || die "Missing argument for $1"; explicit_target="$2"; shift 2 ;;
            -m | --min-free) (( $# >= 2 )) || die "Missing argument for $1"; min_free_raw="$2"; shift 2 ;;
            -p | --parity)   (( $# >= 2 )) || die "Missing argument for $1"; parity_count="$2"; shift 2 ;;
            -d | --disks)    (( $# >= 2 )) || die "Missing argument for $1"; disks_spec="$2"; shift 2 ;;
            --pool)          (( $# >= 2 )) || die "Missing argument for $1"; pool_mount="$2"; shift 2 ;;
            -l | --log-file) (( $# >= 2 )) || die "Missing argument for $1"; log_file="$2"; shift 2 ;;
            --) shift; while (( $# > 0 )); do positional+=("$1"); shift; done ;;
            -*) die "Unknown option: $1 (try --help)" ;;
            *)  positional+=("$1"); shift ;;
        esac
    done

    min_free_kib=$(parse_size_kib "$min_free_raw") ||
        die "Invalid --min-free size (use e.g. 50G, 500M, 0): $min_free_raw"
    if [ -n "$parity_count" ] && ! [[ $parity_count =~ ^[1-9][0-9]*$ ]]; then
        die "Invalid --parity count (must be a positive integer): $parity_count"
    fi

    if [ "$mode" = "scan" ]; then
        (( ${#positional[@]} <= 1 )) || { print_usage >&2; exit 1; }
        load_disks
        run_scan "${positional[0]:-}"
        exit 0
    fi

    (( ${#positional[@]} == 1 )) || { print_usage >&2; exit 1; }
    validate_path "${positional[0]}"
}

main() {
    init_style
    parse_args "$@"

    if [ "$mode" = "move" ] || [ "$mode" = "copy" ]; then
        command -v rsync > /dev/null 2>&1 || die "rsync is not installed."
    fi

    load_disks

    if (( ! dry_run )); then
        touch "$log_file"
        logging_enabled=1
        log_line "Unbalance started ($mode) for '$target_path'"
    fi

    scan_disks
    select_target_disk
    if [ "$mode" != "clean" ]; then check_collisions; fi
    render_plan

    if [ "$mode" = "clean" ]; then
        verify_and_clean
        exit 0
    fi

    enforce_collision_policy
    check_disk_space

    if [ "$mode" = "copy" ] && (( source_file_count > 0 && already_on_target_files == source_file_count )); then
        printf '%s✓ All source files are already copied to %s; run snapraid sync, then --clean.%s\n' \
            "$c_green" "$target_disk" "$c_reset"
        log_line "All source files already copied to $target_disk"
        exit 0
    fi

    if (( dry_run )); then
        printf '%sDry run:%s no files moved or copied.\n' "$c_dim" "$c_reset"
        exit 0
    fi

    local prompt="Proceed with moving files?"
    if [ "$mode" = "copy" ]; then prompt="Proceed with copying files (sources will stay intact)?"; fi
    confirm_action "$prompt" || { info "Operation cancelled by user"; exit 1; }

    run_transfer
}

main "$@"
