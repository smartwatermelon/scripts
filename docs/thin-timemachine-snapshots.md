# thin-timemachine-snapshots

`thin-timemachine-snapshots.sh` keeps free space on `/` at or above a target.
It thins Time Machine local snapshots with `tmutil thinlocalsnapshots`.
It runs as a root LaunchDaemon on each Mac.

## Why every 30 minutes

On 2026-12-10, local snapshots held about 85 GB of deleted CI runner VM disks.
MIMOLETTE fell to 14 GB free within hours.
The runner supervisor refuses to start below 20 GB, so CI runners were off for 5 hours.
The daemon used to run weekly. It now runs every 30 minutes and at load.
The script exits at once when free space meets the target, so frequent runs are cheap.

## Install

Install on each Mac by hand.
The installer replaces an older hand install in place.

```bash
git -C ~/Developer/scripts pull
sudo bash ~/Developer/scripts/thin-timemachine-snapshots-install.sh
```

## Check

```bash
sudo launchctl print system/com.andrewrich.thin-timemachine-snapshots
tail /var/log/thin-timemachine-snapshots.log
sudo lockf -s -t 0 /var/run/thin-timemachine-snapshots.lock \
  /usr/local/sbin/thin-timemachine-snapshots.sh --dry-run 50
```

## Remove

```bash
sudo bash ~/Developer/scripts/thin-timemachine-snapshots-install.sh --uninstall
```

The log file stays in place.
