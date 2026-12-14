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
3. Boot the job out if it is loaded, then poll `launchctl print` until the job is gone (up to 10 seconds).
   If it is still there, the label fails and nothing is bootstrapped.
4. Run `ln -sfn` to link the repo file into `~/Library/LaunchAgents/`.
5. Bootstrap the job, retrying up to 3 times if it fails, and check that launchd now reports the repo path.
   A failed bootstrap prints `FAIL` and never `DONE`.

On MIMOLETTE the clone used for the links is `~/.local/share/scripts`, on the internal disk.
`~/Developer` there is on an external disk, so a link into it can dangle at login.
Update it with `git -C ~/.local/share/scripts pull`, then run `--install` from that clone.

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
Every tracked plist has an entry.
The `LABEL_OFF` table lists the labels that are tracked but switched off on a host.

| Label | Hosts | State |
| --- | --- | --- |
| `com.asiago.claude-config-backup` | ASIAGO | on |
| `com.andrewrich.tm-caffeinate` | ASIAGO | on |
| `com.asiago.mount-smb-shares` | ASIAGO | on |
| `com.andrewrich.updates` | ASIAGO | on |
| `com.andrewrich.openai-tunnel-filesystem` | ASIAGO | on |
| `com.asiago.disk-cleanup` | ASIAGO | on |
| `com.asiago.disk-space-alert` | ASIAGO | on |
| `com.asiago.docs-tidy` | ASIAGO | on |
| `com.andrewrich.homekitmcp.https` | MIMOLETTE | on |
| `com.andrewrich.homekitmcp.stdio` | MIMOLETTE | on |
| `com.andrewrich.notes-mcp` | MIMOLETTE | on |
| `com.andrewrich.notes-mcp-gateway` | MIMOLETTE | on |
| `com.andrewrich.openai-tunnel-filesystem-mimolette` | MIMOLETTE | on |

A disabled label stays in the repo but must not be loaded.
On its host, `--check` prints `OFF` when the job is not loaded, and `DRIFT` when it is loaded.
`--install` skips it, and `--install <label>` refuses it.
`--uninstall` still works on it.
No label is disabled now: `LABEL_OFF` is empty.
To park one, keep its plist and its `LABEL_HOSTS` entry, add `[label]="HOST"` to `LABEL_OFF`, and run `--uninstall <label>` on that host.
To switch one on, remove its `LABEL_OFF` entry, then run `--install <label>`.
To drop one for good, delete the plist and both table entries.

A plist with no `LABEL_HOSTS` entry is listed as `SKIP` and never touched.
A test fails if a tracked plist has no entry.

Dependencies on other paths, noted so a move is not a surprise:

- `openai-tunnel-filesystem` runs `~/.local/bin/openai-tunnel-client`, a link to a script in this repo.
- `openai-tunnel-filesystem-mimolette` runs `~/.local/share/filesystem-mimolette/tunnel-client`, which no repo owns.
  It names its key file by path and holds no key.
- The MIMOLETTE agents run programs that no repo here owns.
  These are `HomeKitMCP/Tunnel` in `~/Library/Application Support`, `~/.local/share/notes-mcp`, `~/.local/share/notes-mcp-gateway` and `/usr/local/libexec/tcc-launcher-notes-mcp`.
  They have no installer, so by the placement rule in `CLAUDE.md` the plist is tracked here.

Some plists are not tracked here, on purpose.
An installer in another repo generates and owns each one:

- `com.<hostname>.mount-nas-media`: `smartwatermelon/mac-server-setup`.
- `com.smartwatermelon.claude-config-deploy`: `smartwatermelon/claude-config`.
- `com.smartwatermelon.lock-sync`: the lock-sync installer. The owner turned it off; see `smartwatermelon/lock-sync` issue 63.
- The runner and site-monitor agents on MIMOLETTE: the `dev-env` installers.
- `mac-dev-server.ssd-mount-notify`: `mac-dev-server-setup`.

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
