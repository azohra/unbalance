
# Unbalance

Unbalance is a script for MergerFS users who also use SnapRAID. It makes sure a path in the pool lives on a single disk.

I wrote unbalance to help migrate from an `mfs` create strategy to `epmfs`, so I could start using SnapRAID and never worry about hitting this quirk:

* https://sourceforge.net/p/snapraid/discussion/1677233/thread/8282fcf886/?limit=25#b71e/a288/884a/1d58.
* https://www.reddit.com/r/Snapraid/comments/1clk039/comment/l2zk8t3/?utm_source=share&utm_medium=web3x&utm_name=web3xcss&utm_term=1&utm_content=share_button

## Features
- Scans every disk for the path and picks the disk that already holds most of it.
- Moves the rest onto that disk with `rsync`, then removes the empty directories left behind.
- Checks the destination has room before moving anything, and asks before it starts.
- Never overwrites a file: if the same file exists on two disks, both copies stay and the run stops so you can resolve it.
- Logs every step, and shows a live status screen when run in a terminal.

## Installation
1. Install `rsync` (3.x).
2. Make the script executable with `chmod u+x unbalance.sh`.

The disks default to `/mnt/disk1` through `/mnt/disk4`. Set `UNBALANCE_DISKS` to a colon-separated list to use others:

```bash
export UNBALANCE_DISKS="/mnt/disk1:/mnt/disk2:/mnt/disk3:/mnt/disk4:/mnt/disk5"
```

## Usage
Run the script with the path you want on one disk, relative to the disks. Do not include the disk or pool.

**Example:**
```bash
./unbalance.sh "tv/some-show (2024)"
```

`./unbalance.sh --help` prints the usage and the disks in use.

### For a path that is already un-balanced, you would see
```bash
Path: tv/show-a (2024)
-------------------
Logs: /home/azohra/unbalance.log (ID: 1a4f9c3e)
-------------------
Path Usage:
/mnt/disk1: Not present
/mnt/disk2: Not present
/mnt/disk3: Not present
/mnt/disk4: 7.2GiB (Largest)
-------------------
Total data to move: 0KiB
-------------------
Current operation: Checking data balance
-------------------
Recent Logs:
  [2024-06-23 19:37:24] [1a4f9c3e] 🟢 Unbalance started for 'tv/show-a (2024)'
  [2024-06-23 19:37:24] [1a4f9c3e] Starting disk scan for path
  [2024-06-23 19:37:24] [1a4f9c3e] Path not present on /mnt/disk1
  [2024-06-23 19:37:24] [1a4f9c3e] Path not present on /mnt/disk2
  [2024-06-23 19:37:24] [1a4f9c3e] Path not present on /mnt/disk3
  [2024-06-23 19:37:24] [1a4f9c3e] Path present on /mnt/disk4: 7.2GiB
  [2024-06-23 19:37:24] [1a4f9c3e] ✔️ Path is already on one disk: /mnt/disk4
```

### For a path that requires un-balancing, you would see
```bash
Path: tv/show-b (2020)
-------------------
Logs: /home/azohra/unbalance.log (ID: 7d20b6aa)
-------------------
Path Usage:
/mnt/disk1: 3.6GiB
/mnt/disk2: 8.1GiB
/mnt/disk3: 4.3GiB
/mnt/disk4: 13GiB (Largest)
-------------------
Total data to move: 16GiB
-------------------
Current operation: Checking data balance
-------------------
Recent Logs:
  [2024-06-23 19:57:45] [7d20b6aa] 🟢 Unbalance started for 'tv/show-b (2020)'
  [2024-06-23 19:57:45] [7d20b6aa] Starting disk scan for path
  [2024-06-23 19:57:45] [7d20b6aa] Path present on /mnt/disk1: 3.6GiB
  [2024-06-23 19:57:45] [7d20b6aa] Path present on /mnt/disk2: 8.1GiB
  [2024-06-23 19:57:45] [7d20b6aa] Path present on /mnt/disk3: 4.3GiB
  [2024-06-23 19:57:45] [7d20b6aa] Path present on /mnt/disk4: 13GiB
  [2024-06-23 19:57:45] [7d20b6aa] Path is largest on /mnt/disk4 with 13GiB
  [2024-06-23 20:12:55] [7d20b6aa] 16GiB of data should move to /mnt/disk4
  [2024-06-23 20:12:58] [7d20b6aa] Starting file transfer from /mnt/disk1 to /mnt/disk4
  [2024-06-23 20:13:17] [7d20b6aa] Completed file transfer from /mnt/disk1 to /mnt/disk4
  [2024-06-23 20:13:17] [7d20b6aa] Removed 3 empty directories from /mnt/disk1
  [2024-06-23 20:13:17] [7d20b6aa] Starting file transfer from /mnt/disk2 to /mnt/disk4
  [2024-06-23 20:14:11] [7d20b6aa] Completed file transfer from /mnt/disk2 to /mnt/disk4
  [2024-06-23 20:14:11] [7d20b6aa] Removed 2 empty directories from /mnt/disk2
  [2024-06-23 20:14:11] [7d20b6aa] Starting file transfer from /mnt/disk3 to /mnt/disk4
  [2024-06-23 20:14:40] [7d20b6aa] Completed file transfer from /mnt/disk3 to /mnt/disk4
  [2024-06-23 20:14:40] [7d20b6aa] Removed 2 empty directories from /mnt/disk3
  [2024-06-23 20:14:40] [7d20b6aa] All files for 'tv/show-b (2020)' have been moved to /mnt/disk4
  [2024-06-23 20:14:40] [7d20b6aa] ✔️ Path unbalanced successfully
-------------------
```
 
## Logging
Every step is shown in the terminal and appended to `unbalance.log` in the directory you run the script from, along with `rsync`'s own transfer log. Each run's lines carry its ID.

## Development
`mise run check` runs shellcheck and the safety tests, which run the script against throwaway disk directories and check that no file is ever lost.

## License
This project is licensed under the MIT License.
