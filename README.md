# Unbalance

Unbalance consolidates a MergerFS directory onto a single underlying disk so SnapRAID can recover it if the folder is deleted, and so MergerFS `epmfs` keeps future writes in that folder together.

## Why this matters for MergerFS + SnapRAID

SnapRAID computes parity row by row across your data disks. With `P` parity disks, it can recover at most `P` missing blocks in the same parity row.

When MergerFS uses a spreading create policy such as `mfs`, files inside one logical folder (like a TV show) end up scattered across several disks. Deleting that folder through the pool then removes blocks from multiple disks at once. Anywhere more than `P` disks lose blocks in the same parity row — even when a tiny `.nfo` or `.jpg` overlaps a single block of a large video — every overlapping file in that row becomes unrecoverable.

Consolidating a folder onto one disk bounds a folder delete to a single disk (recoverable with even one parity disk) and leaves only that disk containing the folder, so `epmfs` keeps future files in it on the same drive. Top-level parent directories (such as `tv/` or `movies/`) are left intact on every disk so new folders still distribute across the pool.

Background reading:

- [SnapRAID forum explanation of multi-disk folder deletion and parity overlap](https://sourceforge.net/p/snapraid/discussion/1677233/thread/8282fcf886/?limit=25#b71e/a288/884a/1d58)
- [r/Snapraid discussion on MergerFS distribution and partial recovery](https://www.reddit.com/r/Snapraid/comments/1clk039/comment/l2wci6i/)
- [SnapRAID FAQ: safely moving files between disks](https://www.snapraid.it/faq#move)

## Features

- **Pool audit (`--scan`)**: finds child directories split across multiple disks and flags any spanning more than `--parity` disks.
- **SnapRAID-safe two-phase move (`--copy` then `--clean`)**: copies onto the target disk with timestamps preserved so `snapraid diff` detects `copy`, then removes source copies only after byte-for-byte verification (`cmp`).
- **Pre-flight safety checks**: scans disks in parallel, checks free space (with `--min-free` headroom) and falls back to another disk that fits if the largest disk is full, and aborts before moving a single byte if two disks hold colliding paths or a file-vs-directory clash.
- **Preserves links and metadata**: uses `rsync -aHXW --numeric-ids --ignore-existing` to preserve internal hardlinks, xattrs, ownership, and timestamps without ever overwriting an existing destination file.
- **Dry-run and live terminal output**: supports `--dry-run`, `--yes`, `--target`, and `--pool` (MergerFS branch auto-discovery via `getfattr`), with proportional disk bars in a terminal and plain text when piped or with `NO_COLOR`.

## Installation

1. Install `rsync` (3.x). On Linux, install `attr` (`getfattr`) if you want `--pool` auto-discovery.
2. Make the script executable:

```bash
chmod u+x unbalance.sh
```

Disks default to `/mnt/disk1` through `/mnt/disk4`. Override them with `UNBALANCE_DISKS`, `--disks`, or `--pool`:

```bash
export UNBALANCE_DISKS="/mnt/disk1:/mnt/disk2:/mnt/disk3:/mnt/disk4:/mnt/disk5"
# or discover branches directly from a MergerFS mount on Linux:
export UNBALANCE_POOL="/mnt/pool"
```

## Usage

Pass a directory path relative to the data disks — do not include the disk or pool mount prefix.

### 1. Audit which folders are split

```bash
./unbalance.sh --scan --parity 2 tv
```

```text
unbalance  [SCAN]  tv
Disks:     4 configured · SnapRAID parity: 2
────────────────────────────────────────────────────────────────────────
STATUS      DISKS      TOTAL    TO MOVE  LARGEST       PATH
▲ >2P RISK    4/4     29 GiB     16 GiB  /mnt/disk4    tv/show-b (2020)
● SPLIT       2/4    9.0 GiB    2.9 GiB  /mnt/disk3    tv/show-c (2022)
────────────────────────────────────────────────────────────────────────
Summary:   2 of 3 directories split · 19 GiB total to consolidate
▲ Warning: 1 path spans more than 2 parity disks (accidental delete can lose data).
Next:      unbalance.sh --copy 'tv/show-b (2020)'
```

### 2. SnapRAID-safe consolidation (recommended on active arrays without snapshots)

Deleting source files from multiple disks before `snapraid sync` punches the same multi-disk parity holes that this tool exists to prevent. Unless your data disks use SnapRAID-integrated snapshots (Btrfs/ZFS) or you have not run your first `snapraid sync` yet, use the two-phase workflow from the [SnapRAID FAQ](https://www.snapraid.it/faq#move):

```bash
# Phase 1: copy missing files onto the target disk; sources stay untouched
./unbalance.sh --copy --parity 2 --min-free 50G 'tv/show-b (2020)'

# Verify SnapRAID recognizes the new files as copies, then update parity
snapraid diff
snapraid sync

# Phase 2: verify every source file matches the target byte-for-byte, then remove copies and empty dirs
./unbalance.sh --clean --target /mnt/disk4 'tv/show-b (2020)'

# Record the removed source copies in parity
snapraid sync
```

`--copy` is safe to interrupt and rerun: identical files already on the target are skipped. `--clean` refuses to delete anything if any source file is missing from the target or differs by even one byte.

### 3. Direct consolidation (initial migration or snapshot-backed arrays)

```bash
./unbalance.sh 'tv/show-b (2020)'
```

```text
unbalance  [MOVE]  ID: 7d20b6aa
Path:      tv/show-b (2020)
Log:       /home/azohra/unbalance.log
────────────────────────────────────────────────────────────────────────
DISK        SHARE                SIZE   FILES        FREE  ROLE
/mnt/disk1  ██░░░░░░░░░░░░    3.6 GiB       8     1.4 TiB  → move
/mnt/disk2  █████░░░░░░░░░    8.1 GiB      12     1.1 TiB  → move
/mnt/disk3  ██░░░░░░░░░░░░    4.3 GiB       6     1.8 TiB  → move
/mnt/disk4  ████████░░░░░░     13 GiB      24     240 GiB  ★ target
────────────────────────────────────────────────────────────────────────
Spread:    4 of 4 disks
Transfer:  16 GiB from 3 disks → /mnt/disk4
Headroom:  240 GiB free → 224 GiB after
Note:      Direct move removes sources before sync; use --copy + snapraid sync + --clean for zero-gap SnapRAID parity.

Proceed with moving files? (y/n):
```

### Options and environment

| Flag | Environment | Description |
| --- | --- | --- |
| `--copy` | | Phase 1: copy files to target and leave source files untouched |
| `--clean` | | Phase 2: verify source files match target byte-for-byte, then delete sources and empty dirs |
| `--scan [prefix]` | | List immediate subdirectories split across 2+ disks |
| `-n, --dry-run` | | Show the plan and run all checks without copying, deleting, or writing logs |
| `-y, --yes` | | Skip the confirmation prompt |
| `-t, --target <disk>` | | Consolidate onto a specific disk (also evacuates a single-disk path onto another drive) |
| `-m, --min-free <size>` | `UNBALANCE_MIN_FREE` | Keep at least `<size>` free on the target (e.g. `50G`, matching MergerFS `minfreespace`) |
| `-p, --parity <n>` | `UNBALANCE_PARITY` | SnapRAID parity count; flag paths spanning more than `n` disks |
| `-d, --disks <list>` | `UNBALANCE_DISKS` | Colon-separated disk mount points |
| `--pool <mount>` | `UNBALANCE_POOL` | Discover disk mounts from a MergerFS mount via `getfattr` |
| `-l, --log-file <path>` | `UNBALANCE_LOG` | Log file path (default: `./unbalance.log`) |

Run `./unbalance.sh --help` to view usage and active disks.

## Logging

Non-dry-run moves, copies, and cleans append timestamped entries (tagged with the run ID) and `rsync`'s transfer log to `unbalance.log` in the current directory (or `UNBALANCE_LOG` / `--log-file`). `--dry-run` and `--scan` never create or modify a log file.

## Development

`mise run check` runs `mise tasks validate`, `shellcheck`, and the Bats test suite against throwaway disk directories.

## License

This project is licensed under the MIT License.
