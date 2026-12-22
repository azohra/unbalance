#!/usr/bin/env bats
# Data-safety invariants and workflow behaviour: a run never loses or corrupts a file.

setup() {
    cd "$BATS_TEST_TMPDIR" || return
    export UNBALANCE_DISKS="$PWD/disk1:$PWD/disk2:$PWD/disk3"
    mkdir disk1 disk2 disk3
    path="tv/Some Show (2024)"
}

unbalance() {
    run "$BATS_TEST_DIRNAME/../unbalance.sh" "$@" <<< y
}

# Write <kib> KiB of random data to <disk>/<relpath>.
put_at() {
    mkdir -p "$(dirname "$1/$3")"
    head -c "$(($2 * 1024))" /dev/urandom > "$1/$3"
}

# Write <kib> KiB of random data to <disk>/<path>/<file>.
put() {
    put_at "$1" "$2" "$path/$3"
}

# Every file under <target> (default: $path), across all disks, with its checksum.
manifest() {
    local target="${1:-$path}" disk
    for disk in disk1 disk2 disk3; do
        [ -d "$disk/$target" ] || continue
        (cd "$disk/$target" && find . -type f -exec cksum {} +)
    done | awk '{ print $1, $2, $3 }' | sort
}

# Unique files across the pool (ignoring duplicate identical copies across disks).
unique_manifest() {
    manifest "$path" | sort -u
}

@test "consolidates onto the largest disk without losing a file and keeps parent dirs for epmfs" {
    put disk1 100 "Season 1/e01.mkv"
    put disk2 400 "Season 1/e02.mkv"
    put disk2 300 "Season 2/e01.mkv"
    put disk3 50 "Season 2/e02.mkv"
    before=$(manifest)

    unbalance "$path"

    [ "$status" -eq 0 ]
    [ ! -e "disk1/$path" ]
    [ ! -e "disk3/$path" ]
    # Top-level parent directories stay intact so MergerFS epmfs can place future shows there.
    [ -d "disk1/tv" ]
    [ -d "disk3/tv" ]
    [ "$(manifest)" = "$before" ]
}

@test "leaves a path already on one disk untouched" {
    put disk2 100 "e01.mkv"
    before=$(manifest)

    unbalance "$path"

    [ "$status" -eq 0 ]
    [ "$(manifest)" = "$before" ]
    [ -f "disk2/$path/e01.mkv" ]
}

@test "removes empty duplicate directories on other disks so epmfs sees one disk" {
    mkdir -p "disk1/$path/Season 1"
    put disk2 200 "Season 1/e01.mkv"
    before=$(manifest)

    unbalance --yes "$path"

    [ "$status" -eq 0 ]
    [ ! -e "disk1/$path" ]
    [ -d "disk1/tv" ]
    [ "$(manifest)" = "$before" ]
}

@test "preserves internal hardlinks on transfer" {
    put disk1 100 "e01.mkv"
    ln "disk1/$path/e01.mkv" "disk1/$path/e01-hardlink.mkv"
    put disk2 400 "e02.mkv"
    before=$(manifest)

    unbalance --yes "$path"

    [ "$status" -eq 0 ]
    [ ! -e "disk1/$path" ]
    [ "disk2/$path/e01.mkv" -ef "disk2/$path/e01-hardlink.mkv" ]
    [ "$(manifest)" = "$before" ]
}

@test "aborts without moving anything when no disk has space or df fails" {
    put disk1 100 "e01.mkv"
    put disk2 400 "e02.mkv"
    before=$(manifest)
    mkdir bin
    printf '#!/bin/sh\necho "Filesystem 1024-blocks Used Available Capacity Mounted"\necho "fake 1 1 0 100%% /"\n' > bin/df
    chmod +x bin/df

    PATH="$PWD/bin:$PATH" unbalance "$path"

    [ "$status" -ne 0 ]
    [ "$(manifest)" = "$before" ]
    [ -f "disk1/$path/e01.mkv" ]

    # Fail closed on unreadable/garbage df output too.
    printf '#!/bin/sh\necho "df: stale mount" >&2; exit 1\n' > bin/df
    PATH="$PWD/bin:$PATH" unbalance "$path"

    [ "$status" -ne 0 ]
    [ "$(manifest)" = "$before" ]
}

@test "falls back to another disk with space when the largest disk cannot fit" {
    put disk1 100 "e01.mkv"
    put disk2 400 "e02.mkv"
    before=$(manifest)
    mkdir bin
    # disk2 (largest) reports only 50 KiB free; disk1 and disk3 report 10000 KiB free.
    cat > bin/df <<'EOF'
#!/bin/sh
echo "Filesystem 1024-blocks Used Available Capacity Mounted"
for arg in "$@"; do :; done
case "$arg" in
    *disk2) echo "/dev/sdb1 20000 19950 50 99% /mnt/disk2" ;;
    *)      echo "/dev/sda1 20000 10000 10000 50% /mnt/other" ;;
esac
EOF
    chmod +x bin/df

    PATH="$PWD/bin:$PATH" unbalance --yes "$path"

    [ "$status" -eq 0 ]
    [ ! -e "disk2/$path" ]
    [ -f "disk1/$path/e01.mkv" ]
    [ -f "disk1/$path/e02.mkv" ]
    [ "$(manifest)" = "$before" ]
}

@test "respects --min-free headroom when selecting a target disk" {
    put disk1 100 "e01.mkv"
    put disk2 400 "e02.mkv"
    before=$(manifest)
    mkdir bin
    # disk2 has 500 KiB free, disk1 has 20000 KiB free; with --min-free 1M, disk2 cannot fit.
    cat > bin/df <<'EOF'
#!/bin/sh
echo "Filesystem 1024-blocks Used Available Capacity Mounted"
for arg in "$@"; do :; done
case "$arg" in
    *disk2) echo "/dev/sdb1 20000 19500 500 97% /mnt/disk2" ;;
    *)      echo "/dev/sda1 40000 20000 20000 50% /mnt/other" ;;
esac
EOF
    chmod +x bin/df

    PATH="$PWD/bin:$PATH" unbalance --yes --min-free 1M "$path"

    [ "$status" -eq 0 ]
    [ ! -e "disk2/$path" ]
    [ -f "disk1/$path/e02.mkv" ]
    [ "$(manifest)" = "$before" ]
}

@test "aborts pre-flight without partial moves when a file collides on two disks" {
    put disk1 100 "e01.mkv"
    put disk2 400 "e01.mkv"
    put disk1 50 "e02.mkv"
    before=$(manifest)

    unbalance "$path"

    [ "$status" -ne 0 ]
    [ "$(manifest)" = "$before" ]
    [ -f "disk1/$path/e01.mkv" ]
    [ -f "disk2/$path/e01.mkv" ]
    # Pre-flight abort leaves non-colliding files untouched too (no half-moved state).
    [ -f "disk1/$path/e02.mkv" ]
    [ ! -e "disk2/$path/e02.mkv" ]
}

@test "aborts pre-flight on source-vs-source collision and file-vs-directory clash" {
    # Source-vs-source collision (disk1 and disk3 both hold e01.mkv; disk2 is largest target).
    put disk1 100 "e01.mkv"
    put disk3 120 "e01.mkv"
    put disk2 500 "e02.mkv"
    before=$(manifest)

    unbalance --yes "$path"

    [ "$status" -ne 0 ]
    [ "$(manifest)" = "$before" ]

    # File-vs-directory clash on different disks.
    rm -rf disk1 disk2 disk3
    mkdir disk1 disk2 disk3
    put disk1 100 "Season 1"
    put disk2 400 "Season 1/e01.mkv"
    before=$(manifest)

    unbalance --yes "$path"

    [ "$status" -ne 0 ]
    [ "$(manifest)" = "$before" ]
}

@test "SnapRAID-safe --copy leaves sources intact, is resumable, and --clean verifies before deleting" {
    put disk1 100 "Season 1/e01.mkv"
    put disk2 400 "Season 1/e02.mkv"
    put disk3 50 "Season 2/e01.mkv"
    touch -t 202406231200.30 "disk1/$path/Season 1/e01.mkv"
    before=$(unique_manifest)

    # Phase 1: copy without removing any source files.
    unbalance --copy --yes "$path"

    [ "$status" -eq 0 ]
    [ -f "disk1/$path/Season 1/e01.mkv" ]
    [ -f "disk3/$path/Season 2/e01.mkv" ]
    [ -f "disk2/$path/Season 1/e01.mkv" ]
    [ -f "disk2/$path/Season 2/e01.mkv" ]
    cmp -s "disk1/$path/Season 1/e01.mkv" "disk2/$path/Season 1/e01.mkv"
    # Timestamps preserved so SnapRAID diff recognizes the file as a copy.
    [ ! "disk1/$path/Season 1/e01.mkv" -nt "disk2/$path/Season 1/e01.mkv" ]
    [ ! "disk2/$path/Season 1/e01.mkv" -nt "disk1/$path/Season 1/e01.mkv" ]

    # Rerunning --copy is idempotent when all files are already identical on target.
    unbalance --copy --yes "$path"
    [ "$status" -eq 0 ]

    # Phase 2: clean verifies byte-for-byte and removes source copies + empty dirs.
    unbalance --clean --yes "$path"

    [ "$status" -eq 0 ]
    [ ! -e "disk1/$path" ]
    [ ! -e "disk3/$path" ]
    [ "$(manifest)" = "$before" ]
}

@test "--clean refuses to delete anything when a source file is missing or differs on target" {
    put disk1 100 "e01.mkv"
    put disk2 400 "e02.mkv"
    before=$(manifest)

    # Missing on target (user skipped --copy).
    unbalance --clean --yes "$path"

    [ "$status" -ne 0 ]
    [ "$(manifest)" = "$before" ]
    [ -f "disk1/$path/e01.mkv" ]

    # Same size, different bytes on target: byte verification must catch it and keep both.
    put disk1 50 "same-size.mkv"
    put disk2 50 "same-size.mkv"
    cp "disk1/$path/e01.mkv" "disk2/$path/e01.mkv"
    before=$(manifest)

    unbalance --clean --yes "$path"

    [ "$status" -ne 0 ]
    [ "$(manifest)" = "$before" ]
    [ -f "disk1/$path/e01.mkv" ]
    [ -f "disk1/$path/same-size.mkv" ]
}

@test "--target moves a single-disk path onto an explicit destination disk" {
    put disk1 100 "e01.mkv"
    before=$(manifest)

    unbalance --yes --target "$PWD/disk3" "$path"

    [ "$status" -eq 0 ]
    [ ! -e "disk1/$path" ]
    [ -f "disk3/$path/e01.mkv" ]
    [ "$(manifest)" = "$before" ]
}

@test "--dry-run leaves files and logs untouched while still enforcing checks" {
    put disk1 100 "e01.mkv"
    put disk2 400 "e02.mkv"
    before=$(manifest)

    unbalance --dry-run "$path"

    [ "$status" -eq 0 ]
    [ "$(manifest)" = "$before" ]
    [ -f "disk1/$path/e01.mkv" ]
    [ ! -e "unbalance.log" ]

    # Dry run still fails on a pre-flight conflict.
    put disk2 100 "e01.mkv"
    unbalance --dry-run "$path"
    [ "$status" -ne 0 ]
    [ ! -e "unbalance.log" ]
}

@test "--scan finds split directories, flags >parity risk, and ignores SnapRAID root dirs" {
    # Split across 3 disks (> 2 parity -> at risk).
    put_at disk1 100 "tv/At Risk Show (2024)/e01.mkv"
    put_at disk2 200 "tv/At Risk Show (2024)/e02.mkv"
    put_at disk3 50  "tv/At Risk Show (2024)/e03.mkv"

    # Split across 2 disks (within 2 parity).
    put_at disk1 80  "tv/Split Show/e01.mkv"
    put_at disk2 120 "tv/Split Show/e02.mkv"

    # Already on one disk (should not appear in split table).
    put_at disk3 300 "tv/Clean Show/e01.mkv"

    # System/SnapRAID directories at root should be ignored when scanning root.
    mkdir -p disk1/.snapraid disk2/.snapraid disk1/lost+found disk2/lost+found

    run "$BATS_TEST_DIRNAME/../unbalance.sh" --scan --parity 2 tv

    [ "$status" -eq 0 ]
    [[ "$output" == *"tv/At Risk Show (2024)"* ]]
    [[ "$output" == *">2P RISK"* ]]
    [[ "$output" == *"tv/Split Show"* ]]
    [[ "$output" != *"tv/Clean Show"* ]]
    [ ! -e "unbalance.log" ]

    run "$BATS_TEST_DIRNAME/../unbalance.sh" --scan
    [ "$status" -eq 0 ]
    [[ "$output" != *".snapraid"* ]]
    [[ "$output" != *"lost+found"* ]]

    run "$BATS_TEST_DIRNAME/../unbalance.sh" --scan nonexistent
    [ "$status" -ne 0 ]
}

@test "discovers disks from a MergerFS mount via --pool" {
    mkdir -p pool
    touch pool/.mergerfs
    mkdir bin
    cat > bin/getfattr <<EOF
#!/bin/sh
printf '%s:%s:%s' "$PWD/disk1" "$PWD/disk2" "$PWD/disk3"
EOF
    chmod +x bin/getfattr

    put disk1 100 "e01.mkv"
    put disk2 400 "e02.mkv"
    before=$(manifest)

    unset UNBALANCE_DISKS
    PATH="$PWD/bin:$PATH" unbalance --yes --pool "$PWD/pool" "$path"

    [ "$status" -eq 0 ]
    [ ! -e "disk1/$path" ]
    [ "$(manifest)" = "$before" ]
}

@test "handles special characters in directory and file names" {
    local special="tv/It's Always Sunny [2005] (HD)"
    put_at disk1 100 "$special/Season 01/-dash & 'quotes' [1080p].mkv"
    put_at disk2 400 "$special/Season 01/S01E02 (Special).mkv"
    before=$(manifest "$special")

    unbalance --yes "$special"

    [ "$status" -eq 0 ]
    [ ! -e "disk1/$special" ]
    [ -f "disk2/$special/Season 01/-dash & 'quotes' [1080p].mkv" ]
    [ "$(manifest "$special")" = "$before" ]
}

@test "refuses unsafe paths, duplicate disks, and symlink targets" {
    put disk1 100 "e01.mkv"
    put disk2 400 "e02.mkv"
    before=$(manifest)

    for bad in "" / . "tv/.." "../disk1" "tv/./show"; do
        unbalance "$bad"
        [ "$status" -ne 0 ]
    done

    # Duplicate canonical disk entries (with and without trailing slash).
    UNBALANCE_DISKS="$PWD/disk1:$PWD/disk1/" unbalance --yes "$path"
    [ "$status" -ne 0 ]

    # Symlink at target path escaping the disk.
    mkdir -p outside disk3/tv
    ln -s "$PWD/outside" "disk3/$path"
    unbalance --yes "$path"
    [ "$status" -ne 0 ]
    rm "disk3/$path"

    [ "$(manifest)" = "$before" ]
    [ -f "disk1/$path/e01.mkv" ]
}
