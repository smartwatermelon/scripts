# launchagents-sync

`launchagents-sync.sh` keeps `~/Library/LaunchAgents` linked to the plists in `LaunchAgents/`.
Every LaunchAgent plist lives in that folder.
Each one is a symlink in `~/Library/LaunchAgents/`, and launchd loads the job from it.
Editing the plist in the repo changes what launchd loads at the next bootstrap.

It is for per-user agents only.
It refuses to run as root and never uses sudo.
Root daemons stay with their own installers, such as `thin-timemachine-snapshots-install.sh`.

## Check

`--check` is the default.
It changes nothing.

```bash
~/Developer/scripts/launchagents-sync.sh --check
```

For each plist that applies to this host, it reports one of these:

- `OK`: the link points at the repo file and the job is loaded from it.
- `DRIFT`: the link is missing, is a real file, or points elsewhere, or the job is not loaded, or it is loaded from another path.
- `SKIP`: the plist has no host mapping, or it is for another host.
- `DANGLE`: a link in `~/Library/LaunchAgents` points into this repo, but the target is gone.

It exits 0 when all is in sync and 1 on any drift or dangling link.
On a host with no applicable plists, it says so and exits 0.
Run it outside the Claude sandbox, because `launchctl print` is not allowed there.

## Install on a new Mac

```bash
git -C ~/Developer/scripts pull
~/Developer/scripts/launchagents-sync.sh --install
~/Developer/scripts/launchagents-sync.sh --check
```

`--install` with no label covers every plist that applies to this host.
Name labels to cover only those.
For each plist that is not in sync, it does these steps in order:

1. Refuse if the destination is a real file. Move that file aside by hand first.
2. Warn if the plist has `RunAtLoad` true, because the job starts as soon as it loads.
3. Boot the job out if it is loaded.
4. Run `ln -sfn` to link the repo file into `~/Library/LaunchAgents/`.
5. Bootstrap the job and check that launchd now reports the repo path.

Run it from the primary checkout, not from a worktree.
It refuses a worktree (a `.git` file, or a path under `.claude/worktrees`), because the links would break when the worktree is removed.

## Remove

```bash
~/Developer/scripts/launchagents-sync.sh --uninstall com.asiago.mount-smb-shares
```

Labels are required.
There is no "all".
It boots the job out and removes the link.
If the link is already gone but the job is still loaded from this repo, it boots the job out.
It removes a link only when the link points into this repo.
It never removes a real file.
The plist in the repo stays.

## Which hosts take which plist

The `LABEL_HOSTS` table at the top of `launchagents-sync.sh` maps each label to short host names in upper case.
All four mapped labels are ASIAGO only:

| Label | Hosts |
| --- | --- |
| `com.asiago.claude-config-backup` | ASIAGO |
| `com.andrewrich.tm-caffeinate` | ASIAGO |
| `com.asiago.mount-smb-shares` | ASIAGO |
| `com.andrewrich.updates` | ASIAGO |

A plist with no entry is listed as `SKIP` and never touched.
Today that is `break-watcher` (disabled on purpose), the `openai-tunnel-*` agents, `disk-cleanup`, `disk-space-alert` and `docs-tidy`.
Some of those are loaded on ASIAGO and some are off.
The script does not decide that for you.
To manage one, add a table entry and run `--install` with its label.

To add a host to a label:

1. Edit the label's entry, for example `"ASIAGO MIMOLETTE"`.
2. Add a test case if the host list changes behavior.
3. After the PR merges, pull on that Mac and run `--install <label>`.

The short host name is `hostname -s`, upper-cased.

## Recover a lost `~/Library/LaunchAgents`

1. Pull this repo.
2. Run `--install`.
3. Run `--check` and read the result.

A plist that is not tracked here has no source, so this does not bring it back.
Per the placement rule in `CLAUDE.md`, such a plist is either installer-generated or a gap to fix.

## Tests

`tests/launchagents-sync.bats` stubs `launchctl`, `ln`, `rm`, `mkdir`, `id` and `hostname`.
The `ln`, `rm` and `mkdir` stubs refuse any path outside the test's temp directory.
Every command the script runs is a `*_BIN` variable, and `DEST_DIR` and `REPO_DIR` move the two directories.
