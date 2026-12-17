# raspberry-import

`raspberry-import` imports files that have already been downloaded on a Linux workstation to one of the filesystems mounted directly below `/mnt` on a Raspberry Pi.

The implementation is intentionally a Bash + SSH + rsync utility. It does not need a daemon, database, container runtime, or third-party Python packages.

## How it works

1. The script scans immediate child directories of `REMOTE_BASE` (default: `/mnt`). Only real mountpoints with a usable filesystem UUID and a simple mountpoint name (`A–Z`, `a–z`, digits, `.`, `_`, `-`) are considered. The root filesystem UUID is always excluded, so a bind mount of `/` cannot be selected as a data disk. UUIDs that appear on more than one candidate mountpoint are treated as ambiguous and excluded from both new assignments and recovery. Ordinary directories, symlinks, filesystems without a UUID, and mountpoint names containing spaces or shell-special characters are ignored.
2. A new job is assigned to the eligible volume with the lowest projected fill percentage after the transfer. Free space must also cover the job size and `RESERVE_BYTES`. Candidate volumes are excluded when a requested top-level name is already present in `downloads/`, in another remote staging job, or in a pending local job pinned to that UUID. Every non-completed local job reserves its top-level names; jobs without a target reserve them on every candidate volume.
3. The assignment is persisted by filesystem UUID, not by the mount directory name. Renaming a mountpoint therefore does not detach a pending job from its volume. Old `.target` files containing mount directory names are migrated when first resumed.
4. `rsync` transfers the job into `.dl-import/staging/<job-id>` on the selected volume. Each retry revalidates the staging path and its filesystem UUID; `rsync --delete` removes stale extra files while retaining partial files that still exist in the source. Interrupted transfers remain resumable.
5. The script verifies a NUL-safe SHA-256 manifest of regular-file paths and contents. Empty directories are copied as part of their containing tree but are not independently represented in the manifest. Only after verification does it publish each top-level file or directory into `downloads/` using a same-filesystem rename.
6. It verifies the published data again. Local data is removed only after the assigned UUID is found and the published content passes verification.

The remote rsync wrapper changes into the target mount and checks its UUID again before starting the receiver. This narrows the check-to-write race and prevents a disappeared mountpoint from silently being used as a path into the Pi's root filesystem. A separate rsync lock avoids overlapping receivers from this importer. Publication waits at most 30 seconds for its remote lock. A foreign object that appears at the destination after assignment is never overwritten; publication stops with an explicit conflict diagnostic so the user can resolve it. The publishing process keeps its working directory inside the mounted volume, so an ordinary unmount should be refused while publication is active. Privileged lazy/forced unmounts and hardware failure cannot be made impossible by a shell script; UUID checks before and after transfer/publication make such failures fail closed rather than silently selecting a different disk.

Publication is atomic per top-level item, not for the entire job as one transaction. If a job contains multiple top-level items and the process stops halfway through publication, the `publishing` state lets the next run finish the remaining renames and verify the whole final set.

## Configuration

Settings can be supplied as environment variables before invoking the script:

| Variable | Default | Description |
|---|---|---|
| `REMOTE` | `user@raspberry` | SSH destination |
| `REMOTE_BASE` | `/mnt` | Root whose immediate child mountpoints are scanned |
| `REMOTE_DOWNLOAD_DIR` | `downloads` | Final directory on each volume |
| `KEEP_LOCAL` | `0` | Keep local job data after successful publication |
| `RSYNC_CHECKSUM` | `1` | Ask rsync to compare file contents when resuming |
| `RSYNC_PRESERVE_OWNER` | `0` | Preserve owner/group (usually requires root on the Pi) |
| `PARANOID_VERIFY` | `1` | Perform an additional SHA-256 verification before local cleanup |
| `RESERVE_BYTES` | `2147483648` | Required free-space reserve, in bytes (decimal integer from 0 to 9223372036854775807) |

`IMPORT_SRC_DIR` is canonicalized to an absolute path before use, so a relative path containing a colon cannot be misparsed by rsync as a remote source. `REMOTE_BASE` must be an absolute path using only letters, digits, `/`, `.`, `_`, and `-`. `REMOTE_DOWNLOAD_DIR` must be a single safe path component. `RESERVE_BYTES` is parsed as decimal (leading zeroes are allowed) and rejected above the signed 64-bit maximum; capacity checks use subtraction rather than potentially overflowing addition.

The Raspberry Pi needs Bash, rsync, util-linux (`findmnt`, `mountpoint`, `flock`), GNU coreutils (`base64`, `df`, `du`, `mv`, `realpath`, `sha256sum`, `sync`), `find`, `awk`, `sort`, and `xargs`. The script checks required commands and GNU options before starting.

## Local state and recovery

Local job data and state live under `.dl/` in the import source directory. A single versioned state file is maintained for each job:

```text
version=1
status=transferring
target=uuid:<filesystem-uuid>
```

Recognized current states are `downloading`, `ready`, `transferring`, `verified`, `publishing`, and `completed`; legacy `synced` is accepted during migration. A non-empty `downloading` job is recovered automatically only after its legacy name-based target is migrated to a UUID. Before moving a source object into `.dl`, the script checks the source/job mount IDs and scans the tree for nested mountpoints; cross-mount moves and nested mounts are rejected. Local tree scans and SHA-256 manifests do not cross filesystem boundaries. Abandoned `.state.XXXXXX` temporary files are cleaned after the exclusive queue lock is acquired. Existing legacy `.status` and `.target` files are read and migrated. Legacy `verified`/`synced` jobs are checked in their old final `downloads/` location before they are treated as completed. If that check fails, the replacement is transferred through staging and the old conflicting destination object is moved into `.dl-import/quarantine/<job-id>/` only for that explicitly marked recovery attempt; ordinary publication conflicts still fail closed.

Use `bash raspberry-import --status` to inspect the local queue without connecting to the Pi. Use `bash raspberry-import --help` for command help. Hidden top-level entries and the `.dl` work directory are not imported; hidden files inside a selected directory are included as part of that directory. Empty directory trees and files that look like unfinished download artifacts are skipped. Items modified in the last 30 seconds are skipped to avoid moving active downloads.

## Tests

Run the isolated integration tests with:

```bash
bash -n raspberry-import
bash -n tests/test_integration.sh
bash tests/test_integration.sh
```

The integration suite uses mocked SSH, mountpoint, findmnt, df, rsync, and flock commands. It exercises volume discovery, UUID binding across mountpoint renames, filenames containing spaces/quotes/newlines, pending-name reservation, collision avoidance, SHA-256 verification, legacy `synced` and `downloading` migration, quarantine-based legacy retry recovery, signed 64-bit reserve boundaries and leading-zero normalization, nested-mount refusal, mount-ID protection for local moves, absolute rsync source handling, lock timeout arguments, stale state-temp cleanup, execution of the generated remote rsync wrapper, interrupted rsync, and recovery from a partial publication. It does not replace a final test against the actual Raspberry Pi and its mounted disks.
