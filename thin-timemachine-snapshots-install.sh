#!/usr/bin/env bash

# thin-timemachine-snapshots-install.sh: install or remove the snapshot thinner.

# Run by hand with sudo on each Mac, with --uninstall to remove it.

# Idempotent. An older hand install of the same label is replaced in place.

# Test hooks: each state-changing command is a *_BIN variable.
# DEST_ROOT prefixes the destination paths. Tests use stubs and a temp dir.

# Author: Andrew Rich
# License: MIT

set -euo pipefail
unset CDPATH

ID_BIN="${ID_BIN:-/usr/bin/id}"
CP_BIN="${CP_BIN:-/bin/cp}"
CHOWN_BIN="${CHOWN_BIN:-/usr/sbin/chown}"
CHMOD_BIN="${CHMOD_BIN:-/bin/chmod}"
MKDIR_BIN="${MKDIR_BIN:-/bin/mkdir}"
RM_BIN="${RM_BIN:-/bin/rm}"
LAUNCHCTL_BIN="${LAUNCHCTL_BIN:-/bin/launchctl}"
DEST_ROOT="${DEST_ROOT:-}"

readonly LABEL="com.andrewrich.thin-timemachine-snapshots"
readonly SCRIPT_NAME="thin-timemachine-snapshots.sh"
readonly PLIST_NAME="${LABEL}.plist"

SRC_DIR="$(CDPATH='' cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
readonly SRC_DIR
readonly SBIN_DIR="${DEST_ROOT}/usr/local/sbin"
readonly DAEMON_DIR="${DEST_ROOT}/Library/LaunchDaemons"
readonly DEST_SCRIPT="${SBIN_DIR}/${SCRIPT_NAME}"
readonly DEST_PLIST="${DAEMON_DIR}/${PLIST_NAME}"

die() {
  echo "thin-timemachine-snapshots-install.sh: $1" >&2
  exit 1
}

usage() {
  echo "Usage: sudo bash thin-timemachine-snapshots-install.sh [--uninstall]"
}

MODE=install
case "${1:-}" in
  "") ;;
  --uninstall) MODE=uninstall ;;
  -h | --help)
    usage
    exit 0
    ;;
  *)
    usage >&2
    exit 2
    ;;
esac
if [[ $# -gt 1 ]]; then
  usage >&2
  exit 2
fi

CALLER_UID=$("$ID_BIN" -u)
if [[ "$CALLER_UID" -ne 0 ]]; then
  die "must run as root (use sudo)"
fi

# bootstrap fails when the label is already loaded, so unload it first.
unload_daemon() {
  if "$LAUNCHCTL_BIN" print "system/${LABEL}" >/dev/null 2>&1; then
    "$LAUNCHCTL_BIN" bootout "system/${LABEL}"
    echo "Unloaded system/${LABEL}"
  else
    echo "system/${LABEL} was not loaded"
  fi
}

if [[ "$MODE" == uninstall ]]; then
  unload_daemon
  "$RM_BIN" -f "$DEST_PLIST" "$DEST_SCRIPT"
  echo "Removed ${DEST_PLIST}"
  echo "Removed ${DEST_SCRIPT}"
  echo "Left /var/log/thin-timemachine-snapshots.log in place."
  exit 0
fi

[[ -f "${SRC_DIR}/${SCRIPT_NAME}" ]] || die "missing ${SRC_DIR}/${SCRIPT_NAME}"
[[ -f "${SRC_DIR}/LaunchDaemons/${PLIST_NAME}" ]] || die "missing ${SRC_DIR}/LaunchDaemons/${PLIST_NAME}"

"$MKDIR_BIN" -p "$SBIN_DIR" "$DAEMON_DIR"

"$CP_BIN" "${SRC_DIR}/${SCRIPT_NAME}" "$DEST_SCRIPT"
"$CHOWN_BIN" root:wheel "$DEST_SCRIPT"
"$CHMOD_BIN" 755 "$DEST_SCRIPT"
echo "Installed ${DEST_SCRIPT} (root:wheel 755)"

"$CP_BIN" "${SRC_DIR}/LaunchDaemons/${PLIST_NAME}" "$DEST_PLIST"
"$CHOWN_BIN" root:wheel "$DEST_PLIST"
"$CHMOD_BIN" 644 "$DEST_PLIST"
echo "Installed ${DEST_PLIST} (root:wheel 644)"

unload_daemon
"$LAUNCHCTL_BIN" bootstrap system "$DEST_PLIST"
echo "Loaded system/${LABEL}; it runs now and every 30 minutes."
