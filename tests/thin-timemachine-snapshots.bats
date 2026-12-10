#!/usr/bin/env bats
# bats tests for thin-timemachine-snapshots.sh and its installer
#
# Run from repo root:  bats tests/thin-timemachine-snapshots.bats
#
# Every command that reads or changes system state is a *_BIN variable, and
# setup() points each at a stub in the per-test temp dir (BATS_TEST_TMPDIR,
# which bats removes). The stubs record their arguments in REC. Nothing here
# can reach the real tmutil, launchctl or chown, and nothing needs root.

setup() {
  REPO_ROOT="$(cd "$(dirname "${BATS_TEST_FILENAME:?must be run via bats}")/.." && pwd)"
  T="${BATS_TEST_TMPDIR:?bats 1.4 or later is required}"
  STUBS="${T}/stubs"
  export REC="${T}/rec"
  mkdir -p "${STUBS}" "${REC}"

  cat >"${STUBS}/tmutil" <<'EOF2'
#!/usr/bin/env bash
echo "$*" >>"${REC}/tmutil.log"
case "$1" in
  listlocalsnapshots) echo "com.apple.TimeMachine.2026-12-10-010101.local" ;;
  thinlocalsnapshots) echo "thin out"; exit "${STUB_THIN_RC:-0}" ;;
esac
EOF2
  cat >"${STUBS}/df" <<'EOF2'
#!/usr/bin/env bash
echo "$*" >>"${REC}/df.log"
echo "Filesystem 1024-blocks Used Available Capacity Mounted"
echo "/dev/disk3s1 976490576 1000 ${STUB_FREE_KB} 10% /"
EOF2
  cat >"${STUBS}/logger" <<'EOF2'
#!/usr/bin/env bash
echo "$*" >>"${REC}/logger.log"
EOF2
  cat >"${STUBS}/id" <<'EOF2'
#!/usr/bin/env bash
echo "${STUB_UID:-0}"
EOF2
  cat >"${STUBS}/chown" <<'EOF2'
#!/usr/bin/env bash
echo "$*" >>"${REC}/chown.log"
EOF2
  cat >"${STUBS}/launchctl" <<'EOF2'
#!/usr/bin/env bash
echo "$*" >>"${REC}/launchctl.log"
if [[ "$1" == print ]]; then exit "${STUB_LOADED_RC:-0}"; fi
EOF2
  chmod +x "${STUBS}"/*

  export TMUTIL_BIN="${STUBS}/tmutil" DF_BIN="${STUBS}/df" LOGGER_BIN="${STUBS}/logger"
  export ID_BIN="${STUBS}/id" CHOWN_BIN="${STUBS}/chown" LAUNCHCTL_BIN="${STUBS}/launchctl"
  export DEST_ROOT="${T}/dest"
  export STUB_UID=0
  LABEL=com.andrewrich.thin-timemachine-snapshots
}

gib() { echo $(($1 * 1048576)); } # GiB -> 1K blocks
thin_calls() {
  if [[ -f "${REC}/tmutil.log" ]]; then grep -c '^thinlocalsnapshots' "${REC}/tmutil.log" || true; else echo 0; fi
}

@test "free above target does not thin" {
  STUB_FREE_KB="$(gib 60)" run "${REPO_ROOT}/thin-timemachine-snapshots.sh"
  [ "${status}" -eq 0 ]
  [ "$(thin_calls)" -eq 0 ]
}

@test "free equal to target does not thin" {
  STUB_FREE_KB="$(gib 50)" run "${REPO_ROOT}/thin-timemachine-snapshots.sh"
  [ "${status}" -eq 0 ]
  [ "$(thin_calls)" -eq 0 ]
}

@test "free below target thins the needed bytes at urgency 3" {
  STUB_FREE_KB="$(gib 40)" run "${REPO_ROOT}/thin-timemachine-snapshots.sh"
  [ "${status}" -eq 0 ]
  [ "$(thin_calls)" -eq 1 ]
  grep -qxF "thinlocalsnapshots / 10737418240 3" "${REC}/tmutil.log"
}

@test "target argument changes the needed bytes" {
  STUB_FREE_KB="$(gib 40)" run "${REPO_ROOT}/thin-timemachine-snapshots.sh" 70
  [ "${status}" -eq 0 ]
  grep -qxF "thinlocalsnapshots / 32212254720 3" "${REC}/tmutil.log"
}

@test "dry-run never thins" {
  STUB_FREE_KB="$(gib 10)" run "${REPO_ROOT}/thin-timemachine-snapshots.sh" --dry-run
  [ "${status}" -eq 0 ]
  [ "$(thin_calls)" -eq 0 ]
}

@test "bad arguments fail and never thin" {
  for arg in abc --nope 0 501 5x; do
    rm -f "${REC:?}"/*
    STUB_FREE_KB="$(gib 10)" run "${REPO_ROOT}/thin-timemachine-snapshots.sh" "${arg}"
    [ "${status}" -ne 0 ]
    [ "$(thin_calls)" -eq 0 ]
  done
}

@test "non-root fails and never thins" {
  STUB_UID=501 STUB_FREE_KB="$(gib 10)" run "${REPO_ROOT}/thin-timemachine-snapshots.sh"
  [ "${status}" -ne 0 ]
  [ "$(thin_calls)" -eq 0 ]
}

@test "thinning failure exits 1" {
  STUB_THIN_RC=1 STUB_FREE_KB="$(gib 10)" run "${REPO_ROOT}/thin-timemachine-snapshots.sh"
  [ "${status}" -eq 1 ]
}

@test "unreadable free space fails" {
  STUB_FREE_KB="" run "${REPO_ROOT}/thin-timemachine-snapshots.sh"
  [ "${status}" -ne 0 ]
  [ "$(thin_calls)" -eq 0 ]
}

@test "installer places both files with the right modes and reloads the daemon" {
  STUB_LOADED_RC=0 run "${REPO_ROOT}/thin-timemachine-snapshots-install.sh"
  [ "${status}" -eq 0 ]
  s="${DEST_ROOT}/usr/local/sbin/thin-timemachine-snapshots.sh"
  p="${DEST_ROOT}/Library/LaunchDaemons/${LABEL}.plist"
  [ -f "${s}" ]
  [ -f "${p}" ]
  [ "$(stat -f %Lp "${s}" 2>/dev/null || stat -c %a "${s}")" = 755 ]
  [ "$(stat -f %Lp "${p}" 2>/dev/null || stat -c %a "${p}")" = 644 ]
  cmp -s "${s}" "${REPO_ROOT}/thin-timemachine-snapshots.sh"
  cmp -s "${p}" "${REPO_ROOT}/LaunchDaemons/${LABEL}.plist"
  grep -qxF "root:wheel ${s}" "${REC}/chown.log"
  grep -qxF "root:wheel ${p}" "${REC}/chown.log"
  mapfile -t lc <"${REC}/launchctl.log"
  [ "${#lc[@]}" -eq 3 ]
  [ "${lc[0]}" = "print system/${LABEL}" ]
  [ "${lc[1]}" = "bootout system/${LABEL}" ]
  [ "${lc[2]}" = "bootstrap system ${p}" ]
}

@test "installer skips bootout when not loaded, and a rerun succeeds" {
  export STUB_LOADED_RC=1
  run "${REPO_ROOT}/thin-timemachine-snapshots-install.sh"
  [ "${status}" -eq 0 ]
  run "${REPO_ROOT}/thin-timemachine-snapshots-install.sh"
  [ "${status}" -eq 0 ]
  run grep -q '^bootout' "${REC}/launchctl.log"
  [ "${status}" -ne 0 ]
  grep -q '^bootstrap system ' "${REC}/launchctl.log"
}

@test "installer refuses non-root and writes nothing" {
  STUB_UID=501 run "${REPO_ROOT}/thin-timemachine-snapshots-install.sh"
  [ "${status}" -ne 0 ]
  [ ! -e "${DEST_ROOT}" ]
  [ ! -e "${REC}/launchctl.log" ]
}

@test "installer rejects an unknown argument" {
  run "${REPO_ROOT}/thin-timemachine-snapshots-install.sh" --bogus
  [ "${status}" -ne 0 ]
}

@test "uninstall boots the daemon out and removes both files" {
  run "${REPO_ROOT}/thin-timemachine-snapshots-install.sh"
  [ "${status}" -eq 0 ]
  rm -f "${REC:?}"/*
  STUB_LOADED_RC=0 run "${REPO_ROOT}/thin-timemachine-snapshots-install.sh" --uninstall
  [ "${status}" -eq 0 ]
  [ ! -e "${DEST_ROOT}/usr/local/sbin/thin-timemachine-snapshots.sh" ]
  [ ! -e "${DEST_ROOT}/Library/LaunchDaemons/${LABEL}.plist" ]
  grep -qxF "bootout system/${LABEL}" "${REC}/launchctl.log"
}

@test "script and installer call no state-changing command by bare name" {
  pat='(^|[;&|]|[$][(])[[:space:]]*(tmutil|launchctl|cp|mv|rm|chown|chmod|mkdir|install|logger|df|id|sudo)([[:space:]]|$)'
  hits="$(grep -hvE '^[[:space:]]*#' "${REPO_ROOT}/thin-timemachine-snapshots.sh" "${REPO_ROOT}/thin-timemachine-snapshots-install.sh" | grep -E "${pat}" || true)"
  [ -z "${hits}" ]
}

@test "plist keeps the label, runs every 30 minutes and at load" {
  p="${REPO_ROOT}/LaunchDaemons/${LABEL}.plist"
  grep -q "<string>${LABEL}</string>" "${p}"
  grep -q '<key>StartInterval</key>' "${p}"
  grep -q '<integer>1800</integer>' "${p}"
  grep -q '<key>RunAtLoad</key>' "${p}"
  run grep -q 'StartCalendarInterval' "${p}"
  [ "${status}" -ne 0 ]
}
