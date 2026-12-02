#!/usr/bin/env bats
# Data-safety invariants: a run never loses a file, whatever it decides to do.

setup() {
    cd "$BATS_TEST_TMPDIR" || return
    export UNBALANCE_DISKS="$PWD/disk1:$PWD/disk2:$PWD/disk3"
    mkdir disk1 disk2 disk3
    path="tv/Some Show (2024)"
}

unbalance() {
    run "$BATS_TEST_DIRNAME/../unbalance.sh" "$@" <<< y
}

# Write <kib> KiB of random data to <disk>/<path>/<file>.
put() {
    mkdir -p "$(dirname "$1/$path/$3")"
    head -c "$(($2 * 1024))" /dev/urandom > "$1/$path/$3"
}

# Every file under the path, across all disks, with its checksum.
manifest() {
    local disk
    for disk in disk1 disk2 disk3; do
        [ -d "$disk/$path" ] || continue
        (cd "$disk/$path" && find . -type f -exec cksum {} +)
    done | awk '{ print $1, $2, $3 }' | sort
}

@test "consolidates onto the largest disk without losing a file" {
    put disk1 100 "Season 1/e01.mkv"
    put disk2 400 "Season 1/e02.mkv"
    put disk2 300 "Season 2/e01.mkv"
    put disk3 50 "Season 2/e02.mkv"
    before=$(manifest)

    unbalance "$path"

    [ "$status" -eq 0 ]
    [ ! -e "disk1/$path" ]
    [ ! -e "disk3/$path" ]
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

@test "aborts without moving anything when the largest disk lacks space" {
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
}

@test "keeps both copies of a file present on two disks" {
    put disk1 100 "e01.mkv"
    put disk2 400 "e01.mkv"
    put disk1 50 "e02.mkv"
    before=$(manifest)

    unbalance "$path"

    [ "$status" -ne 0 ]
    [ "$(manifest)" = "$before" ]
    [ -f "disk1/$path/e01.mkv" ]
    [ -f "disk2/$path/e02.mkv" ]
}

@test "refuses paths that reach beyond one directory per disk" {
    put disk1 100 "e01.mkv"
    put disk2 400 "e02.mkv"
    before=$(manifest)

    for bad in "" / . "tv/.." "../disk1"; do
        unbalance "$bad"
        [ "$status" -ne 0 ]
    done
    [ "$(manifest)" = "$before" ]
    [ -f "disk1/$path/e01.mkv" ]
}
