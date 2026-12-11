#!/usr/bin/env bash

# launchagents-sync.sh: keep ~/Library/LaunchAgents linked to the plists in LaunchAgents/.

# Usage: launchagents-sync.sh [--check | --install [label...] | --uninstall label...]

# --check (default): read-only drift report. Exit 0 when in sync, else 1. A disabled label is OFF when not loaded.

# --install: link each plist not in sync, then reload its job.

# --uninstall: boot out each named job and remove its link. Labels required.

# Per-user agents only: it refuses root. A real file at a destination is never touched.

# Test hooks: each command that reads or changes state, and sleep, is a *_BIN variable.

# DEST_DIR and REPO_DIR move the two directories.

# Author: Andrew Rich
# License: MIT

set -euo pipefail
unset CDPATH

LAUNCHCTL_BIN="${LAUNCHCTL_BIN:-/bin/launchctl}"
LN_BIN="${LN_BIN:-/bin/ln}"
RM_BIN="${RM_BIN:-/bin/rm}"
MKDIR_BIN="${MKDIR_BIN:-/bin/mkdir}"
ID_BIN="${ID_BIN:-/usr/bin/id}"
HOSTNAME_BIN="${HOSTNAME_BIN:-/bin/hostname}"
READLINK_BIN="${READLINK_BIN:-/usr/bin/readlink}"
SLEEP_BIN="${SLEEP_BIN:-/bin/sleep}"
# Bound the waits: 20 polls of 0.5 s after bootout (10 s), 3 bootstrap tries 1 s apart.
readonly UNLOAD_POLLS=20 BOOTSTRAP_TRIES=3

# Follow a symlink to this script, so ~/.local/bin/launchagents-sync.sh still finds the repo.
SCRIPT_PATH="${BASH_SOURCE[0]}"
while [[ -L "$SCRIPT_PATH" ]]; do
  LINK_TARGET="$("$READLINK_BIN" "$SCRIPT_PATH")"
  if [[ "$LINK_TARGET" == /* ]]; then SCRIPT_PATH="$LINK_TARGET"; else SCRIPT_PATH="${SCRIPT_PATH%/*}/${LINK_TARGET}"; fi
done
SCRIPT_DIR="$(CDPATH='' cd "$(dirname "$SCRIPT_PATH")" && pwd)"
REPO_DIR="${REPO_DIR:-${SCRIPT_DIR}}"
DEST_DIR="${DEST_DIR:-${HOME}/Library/LaunchAgents}"
readonly REPO_DIR DEST_DIR
readonly SRC_DIR="${REPO_DIR}/LaunchAgents"

# Host table: label -> short host names, upper case, space separated.

# A label with no entry is listed and skipped, never loaded.

# To add a host, append it to the entry and run --install there.

declare -rA LABEL_HOSTS=(
  [com.asiago.claude-config-backup]="ASIAGO"
  [com.andrewrich.tm-caffeinate]="ASIAGO"
  [com.asiago.mount-smb-shares]="ASIAGO"
  [com.andrewrich.updates]="ASIAGO"
  [com.andrewrich.openai-tunnel-filesystem]="ASIAGO"
  [com.asiago.break-watcher]="ASIAGO"
  [com.asiago.disk-cleanup]="ASIAGO"
  [com.asiago.disk-space-alert]="ASIAGO"
  [com.asiago.docs-tidy]="ASIAGO"
  [com.andrewrich.homekitmcp.https]="MIMOLETTE"
  [com.andrewrich.homekitmcp.stdio]="MIMOLETTE"
  [com.andrewrich.notes-mcp]="MIMOLETTE"
  [com.andrewrich.notes-mcp-gateway]="MIMOLETTE"
  [com.andrewrich.openai-tunnel-filesystem-mimolette]="MIMOLETTE"
)

# Tracked but switched off: the plist stays in the repo and must NOT be loaded on these hosts.

# Each label here also needs a LABEL_HOSTS entry. --check reports a loaded job as drift. --install never loads it.

declare -rA LABEL_OFF=(
  [com.asiago.break-watcher]="ASIAGO"
)

die() {
  echo "launchagents-sync.sh: $1" >&2
  exit 1
}

usage() {
  echo "Usage: launchagents-sync.sh [--check | --install [label...] | --uninstall label...]"
}

MODE=check
LABELS=()
if [[ $# -gt 0 ]]; then
  case "$1" in
    --check) MODE=check ;;
    --install) MODE=install ;;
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
  shift
  LABELS=("$@")
fi
if [[ "$MODE" == check && ${#LABELS[@]} -gt 0 ]]; then
  usage >&2
  exit 2
fi
if [[ "$MODE" == uninstall && ${#LABELS[@]} -eq 0 ]]; then
  echo "launchagents-sync.sh: --uninstall needs at least one label" >&2
  usage >&2
  exit 2
fi
for label in "${LABELS[@]}"; do
  [[ "$label" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || die "bad label: ${label}"
done

CALLER_UID="$("$ID_BIN" -u)"
if [[ "$CALLER_UID" -eq 0 ]]; then
  die "refusing to run as root: these are per-user agents"
fi
readonly DOMAIN="gui/${CALLER_UID}"

HOST_SHORT="$("$HOSTNAME_BIN" -s)"
HOST_SHORT="${HOST_SHORT^^}"
readonly HOST_SHORT

# True when the label has a host entry that names this host.
applies_here() {
  local hosts="${LABEL_HOSTS[$1]:-}" h
  for h in ${hosts}; do
    [[ "$h" == "$HOST_SHORT" ]] && return 0
  done
  return 1
}

# True when the label is tracked as switched off on this host.
off_here() {
  local hosts="${LABEL_OFF[$1]:-}" h
  for h in ${hosts}; do
    [[ "$h" == "$HOST_SHORT" ]] && return 0
  done
  return 1
}

# True when the plist has RunAtLoad set to true. Reads the XML text only.
runs_at_load() {
  awk '
    /<key>RunAtLoad<\/key>/ { seen = 1; next }
    seen && /<true\/>/ { found = 1; exit }
    seen && NF { exit }
    END { exit !found }
  ' "$1"
}

# Sets LOADED_PATH to the "path =" value launchd holds for a job. Fails when it is not loaded.
loaded_path() {
  local out line
  LOADED_PATH=""
  out="$("$LAUNCHCTL_BIN" print "${DOMAIN}/$1" 2>/dev/null)" || return 1
  while IFS= read -r line; do
    if [[ "$line" =~ ^[[:space:]]*path\ =\ (.*)$ ]]; then
      LOADED_PATH="${BASH_REMATCH[1]}"
      break
    fi
  done <<<"$out"
  return 0
}

# Sets STATE ("ok" or "drift") and REASON for one label.
inspect() {
  local label="$1" src="${SRC_DIR}/$1.plist" dest="${DEST_DIR}/$1.plist" target
  STATE=ok
  REASON=""
  if [[ ! -e "$dest" && ! -L "$dest" ]]; then
    STATE=drift
    REASON="not linked: ${dest} is missing"
  elif [[ ! -L "$dest" ]]; then
    STATE=drift
    REASON="${dest} is a real file, not a link"
  else
    target="$("$READLINK_BIN" "$dest")"
    if [[ "$target" != "$src" ]]; then
      STATE=drift
      REASON="link points at ${target}, not ${src}"
    fi
  fi
  if loaded_path "$label"; then
    if [[ "$LOADED_PATH" != "$src" && "$LOADED_PATH" != "$dest" ]]; then
      STATE=drift
      REASON="${REASON:+${REASON}; }job is loaded from ${LOADED_PATH}"
    fi
  else
    STATE=drift
    REASON="${REASON:+${REASON}; }job is not loaded"
  fi
}

# Fill TRACKED with the label of every tracked plist.
list_tracked() {
  local f name
  TRACKED=()
  for f in "${SRC_DIR}"/*.plist; do
    [[ -e "$f" ]] || continue
    name="${f##*/}"
    TRACKED+=("${name%.plist}")
  done
}

# Fill DANGLING with one line per link in DEST_DIR that points into this repo and has no target.
list_dangling() {
  local f target
  DANGLING=()
  for f in "${DEST_DIR}"/*.plist; do
    [[ -L "$f" ]] || continue
    target="$("$READLINK_BIN" "$f")"
    if [[ "$target" == "${SRC_DIR}/"* && ! -e "$target" ]]; then
      DANGLING+=("${f} -> ${target}")
    fi
  done
}

do_check() {
  local label drift=0 applicable=0 line
  list_tracked
  for label in "${TRACKED[@]}"; do
    if [[ -z "${LABEL_HOSTS[$label]:-}" ]]; then
      echo "SKIP   ${label}: no host mapping, not managed"
      continue
    fi
    if ! applies_here "$label"; then
      echo "SKIP   ${label}: hosts ${LABEL_HOSTS[$label]}, this host is ${HOST_SHORT}"
      continue
    fi
    ((applicable += 1))
    if off_here "$label"; then
      if loaded_path "$label"; then
        echo "DRIFT  ${label}: tracked as disabled on ${HOST_SHORT}, but the job is loaded from ${LOADED_PATH}"
        ((drift += 1))
      else
        echo "OFF    ${label}: disabled on ${HOST_SHORT}, not loaded"
      fi
      continue
    fi
    inspect "$label"
    if [[ "$STATE" == ok ]]; then
      echo "OK     ${label}"
    else
      echo "DRIFT  ${label}: ${REASON}"
      ((drift += 1))
    fi
  done
  list_dangling
  for line in "${DANGLING[@]}"; do
    echo "DANGLE ${line}: the target no longer exists"
    ((drift += 1))
  done
  if [[ "$applicable" -eq 0 && ${#DANGLING[@]} -eq 0 ]]; then
    echo "No LaunchAgents apply to host ${HOST_SHORT}."
  fi
  if [[ "$drift" -gt 0 ]]; then
    echo "${drift} item(s) out of sync."
    return 1
  fi
  echo "All in sync."
}

# Wait until launchd no longer knows the job. bootout returns before the old job is gone.
wait_unloaded() {
  local n
  for ((n = 0; n < UNLOAD_POLLS; n += 1)); do
    "$LAUNCHCTL_BIN" print "${DOMAIN}/$1" >/dev/null 2>&1 || return 0
    "$SLEEP_BIN" 0.5
  done
  ! "$LAUNCHCTL_BIN" print "${DOMAIN}/$1" >/dev/null 2>&1
}

# Bootstrap with a few bounded retries. A failed bootstrap must never reach a DONE line.
bootstrap_with_retry() {
  local n
  for ((n = 1; n <= BOOTSTRAP_TRIES; n += 1)); do
    "$LAUNCHCTL_BIN" bootstrap "$DOMAIN" "$1" && return 0
    if [[ "$n" -lt "$BOOTSTRAP_TRIES" ]]; then
      echo "       bootstrap try ${n} of ${BOOTSTRAP_TRIES} failed for $1, retrying"
      "$SLEEP_BIN" 1
    fi
  done
  return 1
}

install_one() {
  local label="$1" src="${SRC_DIR}/$1.plist" dest="${DEST_DIR}/$1.plist"
  [[ -f "$src" ]] || {
    echo "FAIL   ${label}: ${src} does not exist" >&2
    return 1
  }
  inspect "$label"
  if [[ "$STATE" == ok ]]; then
    echo "OK     ${label}: already in sync"
    return 0
  fi
  if [[ ( -e "$dest" || -L "$dest" ) && ! -L "$dest" ]]; then
    echo "REFUSE ${label}: ${dest} is a real file. Move it aside by hand first." >&2
    return 1
  fi
  if runs_at_load "$src"; then
    echo "WARN   ${label}: RunAtLoad is true, so the job starts as soon as it loads"
  fi
  if loaded_path "$label"; then
    if ! "$LAUNCHCTL_BIN" bootout "${DOMAIN}/${label}" && loaded_path "$label"; then
      echo "FAIL   ${label}: bootout failed and the job is still loaded" >&2
      return 1
    fi
    echo "       booted out ${DOMAIN}/${label}"
    if ! wait_unloaded "$label"; then
      echo "FAIL   ${label}: the job is still loaded ${UNLOAD_POLLS} polls after bootout; not bootstrapping" >&2
      return 1
    fi
  fi
  "$LN_BIN" -sfn "$src" "$dest"
  echo "       linked ${dest} -> ${src}"
  if ! bootstrap_with_retry "$dest"; then
    echo "FAIL   ${label}: bootstrap failed ${BOOTSTRAP_TRIES} times" >&2
    return 1
  fi
  inspect "$label"
  if [[ "$STATE" != ok ]]; then
    echo "FAIL   ${label}: after bootstrap, ${REASON}" >&2
    return 1
  fi
  echo "DONE   ${label}: linked and loaded"
}

do_install() {
  local label failed=0 applicable=0
  # A linked worktree has a .git file, not a directory. Its links would break when it is removed.
  if [[ -f "${REPO_DIR}/.git" || "$REPO_DIR" == */.claude/worktrees/* ]]; then
    die "REPO_DIR is a worktree (${REPO_DIR}); run --install from the primary checkout"
  fi
  "$MKDIR_BIN" -p "$DEST_DIR"
  if [[ ${#LABELS[@]} -gt 0 ]]; then
    for label in "${LABELS[@]}"; do
      [[ -f "${SRC_DIR}/${label}.plist" ]] || die "no tracked plist for ${label}"
      [[ -n "${LABEL_HOSTS[$label]:-}" ]] || die "${label} has no host mapping in launchagents-sync.sh"
      applies_here "$label" || die "${label} does not apply to host ${HOST_SHORT} (hosts: ${LABEL_HOSTS[$label]})"
      ! off_here "$label" || die "${label} is tracked as disabled on ${HOST_SHORT}; --install never loads it"
    done
    for label in "${LABELS[@]}"; do
      install_one "$label" || failed=1
    done
  else
    list_tracked
    for label in "${TRACKED[@]}"; do
      if [[ -z "${LABEL_HOSTS[$label]:-}" ]]; then
        echo "SKIP   ${label}: no host mapping, not managed"
      elif ! applies_here "$label"; then
        echo "SKIP   ${label}: hosts ${LABEL_HOSTS[$label]}, this host is ${HOST_SHORT}"
      elif off_here "$label"; then
        ((applicable += 1))
        echo "SKIP   ${label}: disabled on ${HOST_SHORT}, never loaded by --install"
      else
        ((applicable += 1))
        install_one "$label" || failed=1
      fi
    done
    if [[ "$applicable" -eq 0 ]]; then
      echo "No LaunchAgents apply to host ${HOST_SHORT}."
    fi
  fi
  return "$failed"
}

uninstall_one() {
  local label="$1" dest="${DEST_DIR}/$1.plist" target
  if [[ ! -e "$dest" && ! -L "$dest" ]]; then
    if loaded_path "$label" && [[ "$LOADED_PATH" == "${SRC_DIR}/"* ]]; then
      "$LAUNCHCTL_BIN" bootout "${DOMAIN}/${label}"
      echo "DONE   ${label}: no link, but the job was loaded from the repo; booted it out"
    else
      echo "OK     ${label}: no link at ${dest}, nothing to do"
    fi
    return 0
  fi
  if [[ ! -L "$dest" ]]; then
    echo "REFUSE ${label}: ${dest} is a real file. This script never removes it." >&2
    return 1
  fi
  target="$("$READLINK_BIN" "$dest")"
  if [[ "$target" != "${SRC_DIR}/"* ]]; then
    echo "REFUSE ${label}: link points at ${target}, outside ${SRC_DIR}" >&2
    return 1
  fi
  if loaded_path "$label"; then
    "$LAUNCHCTL_BIN" bootout "${DOMAIN}/${label}"
    echo "       booted out ${DOMAIN}/${label}"
  fi
  "$RM_BIN" -f "$dest"
  echo "DONE   ${label}: removed ${dest}"
}

do_uninstall() {
  local label failed=0
  for label in "${LABELS[@]}"; do
    uninstall_one "$label" || failed=1
  done
  return "$failed"
}

case "$MODE" in
  check) do_check ;;
  install) do_install ;;
  uninstall) do_uninstall ;;
  *) die "internal error: mode ${MODE}" ;;
esac
