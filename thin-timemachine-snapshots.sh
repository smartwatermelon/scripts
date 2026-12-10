#!/usr/bin/env bash

# thin-timemachine-snapshots.sh: thin Time Machine local snapshots for free space.

# Usage: thin-timemachine-snapshots.sh [--dry-run] [target_gib]
# target_gib is binary GiB (1024^3 bytes). Default 50, max 500.

# Test hooks: TMUTIL_BIN, DF_BIN, LOGGER_BIN and ID_BIN name the commands run.
# Tests point each at a stub, so no test reaches the real tmutil.

# Needs root (runs as a LaunchDaemon) and 64-bit bash arithmetic.

# Author: Andrew Rich
# License: MIT

set -euo pipefail

TMUTIL_BIN="${TMUTIL_BIN:-/usr/bin/tmutil}"
DF_BIN="${DF_BIN:-/bin/df}"
LOGGER_BIN="${LOGGER_BIN:-/usr/bin/logger}"
ID_BIN="${ID_BIN:-/usr/bin/id}"

readonly LOG_TAG="thin-timemachine-snapshots"
readonly MAX_TARGET_GIB=500
readonly THINNING_URGENCY=3  # 1=least aggressive, 4=most aggressive

log() {
    "$LOGGER_BIN" -t "$LOG_TAG" "$1"
    local stamp
    stamp=$(date '+%Y-%m-%d %H:%M:%S')
    echo "$stamp $1"
}

fatal() {
    log "FATAL: $1"
    exit 1
}

# The LaunchDaemon wraps this script in lockf to stop overlapping runs.

# To run by hand, use lockf -t 0 on /var/run/thin-timemachine-snapshots.lock.

# Validate running as root
CALLER_UID=$("$ID_BIN" -u)
if [[ "$CALLER_UID" -ne 0 ]]; then
    fatal "This script must be run as root"
fi

# Parse arguments
DRY_RUN=false
TARGET_GIB=50

for arg in "$@"; do
    case "$arg" in
        --dry-run)
            DRY_RUN=true
            ;;
        [0-9]*)
            if [[ "$arg" =~ ^[0-9]+$ ]]; then
                # Strip leading zeros to avoid octal interpretation
                TARGET_GIB=$((10#$arg))
            else
                fatal "Invalid target '$arg': must be a whole number"
            fi
            ;;
        *)
            fatal "Unknown argument: '$arg'"
            ;;
    esac
done

# Validate target is within bounds
if [[ $TARGET_GIB -lt 1 || $TARGET_GIB -gt $MAX_TARGET_GIB ]]; then
    fatal "Target must be between 1 and $MAX_TARGET_GIB GiB (got: $TARGET_GIB)"
fi

# Free space comes from df, which is steadier than diskutil across macOS versions.

# df -k gives 1K blocks; field 4 is the available space.
FREE_1K_BLOCKS=$("$DF_BIN" -k / 2>/dev/null | awk 'NR==2 {print $4}')

if [[ -z "$FREE_1K_BLOCKS" || ! "$FREE_1K_BLOCKS" =~ ^[0-9]+$ ]]; then
    fatal "Could not determine free space (df returned: '$FREE_1K_BLOCKS')"
fi

# Validate reasonable range (guard against overflow: max ~9 exabytes)
if [[ $FREE_1K_BLOCKS -gt 9000000000000000 ]]; then
    fatal "Free space value implausibly large: $FREE_1K_BLOCKS"
fi

# Use consistent binary units: 1 GiB = 1024^3 bytes = 1048576 1K-blocks
FREE_GIB=$((FREE_1K_BLOCKS / 1048576))
FREE_BYTES=$((FREE_1K_BLOCKS * 1024))
TARGET_BYTES=$((TARGET_GIB * 1073741824))  # 1 GiB = 1024^3 = 1073741824 bytes

# Count current snapshots (note: grep -c exits 1 on no matches)
SNAPSHOT_COUNT=0
if snapshot_output=$("$TMUTIL_BIN" listlocalsnapshots / 2>&1); then
    SNAPSHOT_COUNT=$(echo "$snapshot_output" | grep -c "com.apple.TimeMachine") || SNAPSHOT_COUNT=0
else
    log "WARNING: tmutil listlocalsnapshots failed: $snapshot_output"
fi

log "Current state: ${FREE_GIB} GiB free, ${SNAPSHOT_COUNT} snapshot(s), target: ${TARGET_GIB} GiB free"

if [[ "$DRY_RUN" == true ]]; then
    log "DRY RUN - no changes made"
    "$TMUTIL_BIN" listlocalsnapshots / 2>/dev/null || true
    exit 0
fi

if [[ $FREE_BYTES -ge $TARGET_BYTES ]]; then
    log "Already have ${FREE_GIB} GiB free (target: ${TARGET_GIB} GiB). No thinning needed."
    exit 0
fi

NEEDED_BYTES=$((TARGET_BYTES - FREE_BYTES))
NEEDED_GIB=$((NEEDED_BYTES / 1073741824))
log "Need to free approximately ${NEEDED_GIB} GiB to reach target"

log "Running: tmutil thinlocalsnapshots / $NEEDED_BYTES $THINNING_URGENCY"
THINNING_FAILED=false
if output=$("$TMUTIL_BIN" thinlocalsnapshots / "$NEEDED_BYTES" "$THINNING_URGENCY" 2>&1); then
    log "Thinning complete: $output"
else
    log "ERROR: Thinning failed: $output"
    THINNING_FAILED=true
fi

# Report final state (even on failure, for debugging)
NEW_FREE_1K_BLOCKS=$("$DF_BIN" -k / 2>/dev/null | awk 'NR==2 {print $4}')
if [[ -n "$NEW_FREE_1K_BLOCKS" && "$NEW_FREE_1K_BLOCKS" =~ ^[0-9]+$ ]]; then
    NEW_FREE_GIB=$((NEW_FREE_1K_BLOCKS / 1048576))
else
    log "WARNING: Could not determine final free space"
    NEW_FREE_GIB="unknown"
fi

NEW_SNAPSHOT_COUNT=0
if new_snapshot_output=$("$TMUTIL_BIN" listlocalsnapshots / 2>&1); then
    NEW_SNAPSHOT_COUNT=$(echo "$new_snapshot_output" | grep -c "com.apple.TimeMachine") || NEW_SNAPSHOT_COUNT=0
else
    log "WARNING: Could not list snapshots after thinning"
fi

log "Final state: ${NEW_FREE_GIB} GiB free, ${NEW_SNAPSHOT_COUNT} snapshot(s)"

if [[ "$THINNING_FAILED" == true ]]; then
    exit 1
fi

# Warn if target was not reached (tmutil can succeed while freeing nothing)
if [[ "$NEW_FREE_GIB" != "unknown" && $NEW_FREE_GIB -lt $TARGET_GIB ]]; then
    log "WARNING: Target of ${TARGET_GIB} GiB not reached. May need manual intervention or there are no eligible snapshots."
fi

exit 0
