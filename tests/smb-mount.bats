#!/usr/bin/env bats
# bats tests for smb-mount.sh
#
# Run from repo root:  bats tests/smb-mount.bats

bats_require_minimum_version 1.5.0

setup() {
  SCRIPT_DIR="$(cd "$(dirname "${BATS_TEST_FILENAME:?must be run via bats}")/.." && pwd)"
  SCRIPT="${SCRIPT_DIR}/smb-mount.sh"
  TMPDIR_T="$(mktemp -d)"
  # shellcheck source=../smb-mount.sh
  source "${SCRIPT}"
}

teardown() {
  chmod -R u+w "${TMPDIR_T}" 2>/dev/null || true
  rm -rf "${TMPDIR_T}"
}

# ─────────────────────────────────────────────────────────────────────────
# Fake op/security/osascript helpers
# ─────────────────────────────────────────────────────────────────────────

_setup_fake_op() {
  # Creates $TMPDIR_T/bin/op that responds to:
  #   op whoami  → mode-controlled silent exit
  #   op read REF → mode-controlled value or error
  # Env:
  #   OP_WHOAMI_MODE: signed_in (default) | signed_out | vault_scoped
  #   OP_READ_MODE:   success (default)   | failure    | vault_scoped
  #   OP_READ_VALUE:  stdout on success (default "dummy-op-secret")
  # "vault_scoped" fails iff OP_SERVICE_ACCOUNT_TOKEN is set — models the
  # real production failure where a service-account token can't see
  # Personal. Mirrors the mode of the same name in tests/ssh-wrapper.bats.
  mkdir -p "${TMPDIR_T}/bin"
  cat >"${TMPDIR_T}/bin/op" <<'EOF'
#!/usr/bin/env bash
case "${1:-}" in
  whoami)
    case "${OP_WHOAMI_MODE:-signed_in}" in
      signed_in)
        printf 'URL: https://my.1password.com\nEmail: test@example.com\n'
        exit 0
        ;;
      signed_out)
        printf '[ERROR] account is not signed in\n' >&2
        exit 1
        ;;
      vault_scoped)
        if [[ -n "${OP_SERVICE_ACCOUNT_TOKEN:-}" ]]; then
          printf 'URL: https://my.1password.com\nEmail: automation@example.com\n'
          exit 0
        fi
        printf 'URL: https://my.1password.com\nEmail: test@example.com\n'
        exit 0
        ;;
    esac
    ;;
  read)
    case "${OP_READ_MODE:-success}" in
      success)
        printf '%s\n' "${OP_READ_VALUE:-dummy-op-secret}"
        exit 0
        ;;
      failure)
        printf '[ERROR] op read failed for %s\n' "$2" >&2
        exit 1
        ;;
      vault_scoped)
        if [[ -n "${OP_SERVICE_ACCOUNT_TOKEN:-}" ]]; then
          printf "[ERROR] could not read secret '%s': \"Personal\" isn't a vault in this account.\n" "$2" >&2
          exit 1
        fi
        printf '%s\n' "${OP_READ_VALUE:-dummy-op-secret}"
        exit 0
        ;;
    esac
    ;;
esac
EOF
  chmod +x "${TMPDIR_T}/bin/op"
}

_setup_fake_security() {
  # Creates $TMPDIR_T/bin/security that handles:
  #   security find-generic-password -s SVC -w   → mode-controlled pw or miss
  #   security add-generic-password ...          → records args into KC_WRITE_LOG
  # Env:
  #   KC_READ_MODE: hit (default) | miss
  #   KC_READ_VALUE: stdout on hit (default "dummy-kc-secret")
  #   KC_WRITE_LOG: path to append one line per add-generic-password invocation
  mkdir -p "${TMPDIR_T}/bin"
  cat >"${TMPDIR_T}/bin/security" <<'EOF'
#!/usr/bin/env bash
sub="${1:-}"
shift || true
case "${sub}" in
  find-generic-password)
    case "${KC_READ_MODE:-hit}" in
      hit)
        printf '%s\n' "${KC_READ_VALUE:-dummy-kc-secret}"
        exit 0
        ;;
      miss)
        printf '\n' >&2
        exit 44
        ;;
    esac
    ;;
  add-generic-password)
    if [[ -n "${KC_WRITE_LOG:-}" ]]; then
      printf '%s\n' "$*" >>"${KC_WRITE_LOG}"
    fi
    exit 0
    ;;
esac
exit 0
EOF
  chmod +x "${TMPDIR_T}/bin/security"
}

_setup_fake_osascript() {
  # Captures osascript invocations into OSASCRIPT_LOG (one line per call).
  mkdir -p "${TMPDIR_T}/bin"
  cat >"${TMPDIR_T}/bin/osascript" <<'EOF'
#!/usr/bin/env bash
if [[ -n "${OSASCRIPT_LOG:-}" ]]; then
  printf '%s\n' "$*" >>"${OSASCRIPT_LOG}"
fi
exit 0
EOF
  chmod +x "${TMPDIR_T}/bin/osascript"
}

# ─────────────────────────────────────────────────────────────────────────
# _op_whoami_ok
# ─────────────────────────────────────────────────────────────────────────

@test "_op_whoami_ok: returns 0 when signed in" {
  _setup_fake_op
  OP_WHOAMI_MODE=signed_in PATH="${TMPDIR_T}/bin:${PATH}" run _op_whoami_ok
  [[ "${status}" -eq 0 ]]
}

@test "_op_whoami_ok: returns 1 when signed out" {
  _setup_fake_op
  OP_WHOAMI_MODE=signed_out PATH="${TMPDIR_T}/bin:${PATH}" run _op_whoami_ok
  [[ "${status}" -eq 1 ]]
}

@test "_op_whoami_ok: returns 1 when op binary missing" {
  mkdir -p "${TMPDIR_T}/empty"
  PATH="${TMPDIR_T}/empty:/usr/bin:/bin" run _op_whoami_ok
  [[ "${status}" -eq 1 ]]
}

# ─────────────────────────────────────────────────────────────────────────
# fetch_password
# ─────────────────────────────────────────────────────────────────────────

@test "fetch_password: op signed-out + kc hit → returns kc value, no op read" {
  _setup_fake_op
  _setup_fake_security
  OP_WHOAMI_MODE=signed_out \
    KC_READ_MODE=hit KC_READ_VALUE="kc-secret" \
    PATH="${TMPDIR_T}/bin:${PATH}" \
    run --separate-stderr fetch_password "dsadmin" "op://Personal/Synology NAS - dsadmin/password" "smb-synology-dsadmin"
  [[ "${status}" -eq 0 ]]
  [[ "${output}" == "kc-secret" ]]
}

@test "fetch_password: op signed-in + op+kc match → returns op value, no kc write" {
  _setup_fake_op
  _setup_fake_security
  _setup_fake_osascript
  KC_WRITE_LOG="${TMPDIR_T}/kc-writes"
  : >"${KC_WRITE_LOG}"
  OP_WHOAMI_MODE=signed_in \
    OP_READ_MODE=success OP_READ_VALUE="same-secret" \
    KC_READ_MODE=hit KC_READ_VALUE="same-secret" \
    KC_WRITE_LOG="${KC_WRITE_LOG}" \
    PATH="${TMPDIR_T}/bin:${PATH}" \
    run --separate-stderr fetch_password "dsadmin" "op://Personal/Synology NAS - dsadmin/password" "smb-synology-dsadmin"
  [[ "${status}" -eq 0 ]]
  [[ "${output}" == "same-secret" ]]
  [[ ! -s "${KC_WRITE_LOG}" ]]
}

@test "fetch_password: op signed-in + kc differs → returns op value, kc updated" {
  _setup_fake_op
  _setup_fake_security
  _setup_fake_osascript
  KC_WRITE_LOG="${TMPDIR_T}/kc-writes"
  : >"${KC_WRITE_LOG}"
  OP_WHOAMI_MODE=signed_in \
    OP_READ_MODE=success OP_READ_VALUE="new-secret" \
    KC_READ_MODE=hit KC_READ_VALUE="old-secret" \
    KC_WRITE_LOG="${KC_WRITE_LOG}" \
    PATH="${TMPDIR_T}/bin:${PATH}" \
    run --separate-stderr fetch_password "dsadmin" "op://Personal/Synology NAS - dsadmin/password" "smb-synology-dsadmin"
  [[ "${status}" -eq 0 ]]
  [[ "${output}" == "new-secret" ]]
  grep -q "smb-synology-dsadmin" "${KC_WRITE_LOG}"
  grep -q "new-secret" "${KC_WRITE_LOG}"
}

@test "fetch_password: op signed-out + kc miss → fails with notification" {
  _setup_fake_op
  _setup_fake_security
  _setup_fake_osascript
  OSASCRIPT_LOG="${TMPDIR_T}/osascript-log"
  : >"${OSASCRIPT_LOG}"
  # Override notification state paths to tmpdir so this test does not
  # pollute ~/.local/state/ on the real filesystem.
  OP_WHOAMI_MODE=signed_out \
    KC_READ_MODE=miss \
    ALERT_FILE="${TMPDIR_T}/alert.txt" \
    BANNER_COOLDOWN_FILE="${TMPDIR_T}/banner.ts" \
    OSASCRIPT_LOG="${OSASCRIPT_LOG}" \
    PATH="${TMPDIR_T}/bin:${PATH}" \
    run --separate-stderr fetch_password "dsadmin" "op://Personal/Synology NAS - dsadmin/password" "smb-synology-dsadmin"
  [[ "${status}" -ne 0 ]]
  grep -q "SMB password lookup failed" "${OSASCRIPT_LOG}"
}

@test "fetch_password: OP_SERVICE_ACCOUNT_TOKEN set in env → fetch_password still uses personal session" {
  # Regression test: even when the caller's environment has a service-
  # account token (which would normally make `op read` fail for items
  # in Personal), fetch_password must unset the token inside its
  # subshells so whoami and read use the user's personal session.
  _setup_fake_op
  _setup_fake_security
  _setup_fake_osascript
  OP_SERVICE_ACCOUNT_TOKEN="dummy-svc-token" \
    OP_WHOAMI_MODE=vault_scoped \
    OP_READ_MODE=vault_scoped OP_READ_VALUE="personal-pw" \
    KC_READ_MODE=hit KC_READ_VALUE="personal-pw" \
    PATH="${TMPDIR_T}/bin:${PATH}" \
    run --separate-stderr fetch_password "dsadmin" "op://Personal/Synology NAS - dsadmin/password" "smb-synology-dsadmin"
  [[ "${status}" -eq 0 ]]
  [[ "${output}" == "personal-pw" ]]
}

@test "_notify_user: banner rate-limited to once per cooldown" {
  _setup_fake_osascript
  local osalog="${TMPDIR_T}/osa.log"
  local sentinel="${TMPDIR_T}/alert.txt"
  local cooldown="${TMPDIR_T}/banner.ts"

  # First call: no cooldown file exists → banner fires.
  ALERT_FILE="${sentinel}" \
    BANNER_COOLDOWN_FILE="${cooldown}" \
    BANNER_COOLDOWN_SECONDS=1800 \
    OSASCRIPT_LOG="${osalog}" \
    PATH="${TMPDIR_T}/bin:${PATH}" \
    _notify_user "first" "first msg"
  [[ -s "${osalog}" ]]
  [[ -f "${cooldown}" ]]
  [[ -s "${sentinel}" ]]

  # Second call inside cooldown window → banner suppressed.
  : >"${osalog}"
  ALERT_FILE="${sentinel}" \
    BANNER_COOLDOWN_FILE="${cooldown}" \
    BANNER_COOLDOWN_SECONDS=1800 \
    OSASCRIPT_LOG="${osalog}" \
    PATH="${TMPDIR_T}/bin:${PATH}" \
    _notify_user "second" "second msg"
  [[ ! -s "${osalog}" ]]         # banner suppressed
  grep -q "second" "${sentinel}" # sentinel still updated
}

@test "_notify_user: banner fires again after cooldown expires" {
  _setup_fake_osascript
  local osalog="${TMPDIR_T}/osa.log"
  local sentinel="${TMPDIR_T}/alert.txt"
  local cooldown="${TMPDIR_T}/banner.ts"

  # Seed a stale cooldown file (mtime in the past).
  touch -t 202001010000.00 "${cooldown}"

  ALERT_FILE="${sentinel}" \
    BANNER_COOLDOWN_FILE="${cooldown}" \
    BANNER_COOLDOWN_SECONDS=1800 \
    OSASCRIPT_LOG="${osalog}" \
    PATH="${TMPDIR_T}/bin:${PATH}" \
    _notify_user "refire" "refire msg"
  [[ -s "${osalog}" ]] # banner fired because cooldown expired
}

@test "fetch_password: op signed-in but read fails → falls back to kc" {
  _setup_fake_op
  _setup_fake_security
  _setup_fake_osascript
  OP_WHOAMI_MODE=signed_in \
    OP_READ_MODE=failure \
    KC_READ_MODE=hit KC_READ_VALUE="kc-fallback" \
    PATH="${TMPDIR_T}/bin:${PATH}" \
    run --separate-stderr fetch_password "dsadmin" "op://Personal/Synology NAS - dsadmin/password" "smb-synology-dsadmin"
  [[ "${status}" -eq 0 ]]
  [[ "${output}" == "kc-fallback" ]]
}

# ─────────────────────────────────────────────────────────────────────────
# mount_one reachability gate (TCP 445, not ICMP)
# ─────────────────────────────────────────────────────────────────────────

# Replace every state-changing or system-reading command with a recorder, so
# no test in this block can reach a real mount, umount, osascript, rm, ln,
# security or op. Calls land in CALLS_LOG; the probe binary is a stub too.
_stub_everything() {
  CALLS_LOG="${TMPDIR_T}/calls.log"
  : >"${CALLS_LOG}"
  mkdir -p "${TMPDIR_T}/bin"
  cat >"${TMPDIR_T}/bin/nc" <<'EOF2'
#!/usr/bin/env bash
printf 'nc %s\n' "$*" >>"${CALLS_LOG}"
# Optional NC_STUB_SEQ file: one result per call, consumed first line first.
if [[ -n "${NC_STUB_SEQ:-}" && -s "${NC_STUB_SEQ}" ]]; then
  r="$(head -n1 "${NC_STUB_SEQ}")"
  tail -n +2 "${NC_STUB_SEQ}" >"${NC_STUB_SEQ}.tmp" && mv "${NC_STUB_SEQ}.tmp" "${NC_STUB_SEQ}"
  [[ "${r}" -eq 0 ]]
else
  [[ "${NC_STUB_RESULT:-0}" -eq 0 ]]
fi
EOF2
  chmod +x "${TMPDIR_T}/bin/nc"
  # op is a PATH stub, not a function: the script runs it under timeout.
  cat >"${TMPDIR_T}/bin/op" <<'EOF3'
#!/usr/bin/env bash
printf 'op %s\n' "$*" >>"${CALLS_LOG}"
EOF3
  chmod +x "${TMPDIR_T}/bin/op"
  export PATH="${TMPDIR_T}/bin:${PATH}"
  export NC_BIN="${TMPDIR_T}/bin/nc" CALLS_LOG
  # Empty mount table, unless a netfs test has made MOUNTED_FLAG.
  mount() {
    [[ -f "${MOUNTED_FLAG:-}" ]] || return 0
    printf '//user@host/Drop%%20Box on %s (smbfs, nodev, nosuid, mounted by test)\n' "${NETFS_MP}"
  }
  umount() { printf 'umount %s\n' "$*" >>"${CALLS_LOG}"; }
  osascript() { printf 'osascript %s\n' "$*" >>"${CALLS_LOG}"; }
  rm() { printf 'rm %s\n' "$*" >>"${CALLS_LOG}"; }
  ln() { printf 'ln %s\n' "$*" >>"${CALLS_LOG}"; }
  security() { printf 'security %s\n' "$*" >>"${CALLS_LOG}"; }
  mount_one_netauth() { printf 'mount_one_netauth %s\n' "$*" >>"${CALLS_LOG}"; }
  mount_one_cred() { printf 'mount_one_cred %s\n' "$*" >>"${CALLS_LOG}"; }
  export -f mount umount osascript rm ln security mount_one_netauth mount_one_cred
}

@test "mount_one: SMB port closed -> logs unreachable, fails, calls no mount command" {
  _stub_everything
  NC_STUB_RESULT=1 run --separate-stderr mount_one "mimolette.local" "" "extra-vieille/Workspaces" "${TMPDIR_T}/ws" "" ""
  [[ "${status}" -eq 1 ]]
  [[ "${stderr}" == *"unreachable (SMB port 445 closed or timed out): mimolette.local"* ]]
  [[ "${stderr}" != *"ping"* ]]
  grep -qx 'nc -z -G 2 mimolette.local 445' "${CALLS_LOG}"
  ! grep -qv '^nc ' "${CALLS_LOG}"
}

@test "mount_one: SMB port open (ICMP irrelevant) -> proceeds to NetAuth mount" {
  _stub_everything
  NC_STUB_RESULT=0 run --separate-stderr mount_one "mimolette.local" "" "extra-vieille/Workspaces" "${TMPDIR_T}/ws" "" ""
  [[ "${status}" -eq 0 ]]
  [[ "${stderr}" != *"unreachable"* ]]
  grep -qx "mount_one_netauth mimolette.local extra-vieille/Workspaces ${TMPDIR_T}/ws " "${CALLS_LOG}"
  ! grep -q '^mount_one_cred' "${CALLS_LOG}"
}

@test "mount_one: SMB port open -> proceeds to credential mount for op/kc shares" {
  _stub_everything
  NC_STUB_RESULT=0 run --separate-stderr mount_one "romano.local" "dsadmin" "DSMedia/x" "${TMPDIR_T}/mp" "op://v/i/password" "svc"
  [[ "${status}" -eq 0 ]]
  grep -q '^mount_one_cred romano.local dsadmin DSMedia/x ' "${CALLS_LOG}"
  ! grep -q '^mount_one_netauth' "${CALLS_LOG}"
}

# ─────────────────────────────────────────────────────────────────────────
# netfs mode (mount_one_netfs through mount_one)
# ─────────────────────────────────────────────────────────────────────────

# Builds on _stub_everything. The swift helper and umount run under
# `timeout`, so they are executable stubs, not functions. `mount` prints a
# smbfs line for NETFS_MP only while MOUNTED_FLAG exists; the swift stub
# creates it on success (SWIFT_STUB_RESULT=0, the default).
_stub_netfs() {
  _stub_everything
  NETFS_MP="${TMPDIR_T}/Dock/Drop/HOST/Drop Box"
  MOUNTED_FLAG="${TMPDIR_T}/mounted.flag"
  cat >"${TMPDIR_T}/bin/swift" <<'EOF4'
#!/usr/bin/env bash
{
  printf 'swift'
  printf ' [%s]' "$@"
  printf '\n'
} >>"${CALLS_LOG}"
[[ "${SWIFT_STUB_RESULT:-0}" -eq 0 ]] || { echo "rc=-6600" >&2; exit 1; }
[[ -n "${SWIFT_STUB_NO_MOUNT:-}" ]] || touch "${MOUNTED_FLAG}"
EOF4
  cat >"${TMPDIR_T}/bin/umount" <<'EOF5'
#!/usr/bin/env bash
{
  printf 'umount'
  printf ' [%s]' "$@"
  printf '\n'
} >>"${CALLS_LOG}"
[[ "${UMOUNT_STUB_RESULT:-0}" -eq 0 ]]
EOF5
  : >"${TMPDIR_T}/netfs-mount.swift"
  chmod +x "${TMPDIR_T}/bin/swift" "${TMPDIR_T}/bin/umount"
  export SWIFT_BIN="${TMPDIR_T}/bin/swift" UMOUNT_BIN="${TMPDIR_T}/bin/umount"
  export NETFS_HELPER="${TMPDIR_T}/netfs-mount.swift"
  export ALERT_FILE="${TMPDIR_T}/alert.txt" BANNER_COOLDOWN_FILE="${TMPDIR_T}/banner.ts"
  export NETFS_MP MOUNTED_FLAG
  export NETFS_REPROBE_SLEEP=0 NETFS_STATE_DIR="${TMPDIR_T}/state"
  NETFS_STAMP="${NETFS_STATE_DIR}/smb-mount-netfs-fail-$(url_encode "${NETFS_MP}")"
  _notify_user() { printf '_notify_user %s\n' "$*" >>"${CALLS_LOG}"; }
  export -f mount _notify_user
}

DROP_URL_PATH='Andrew%20Rich%E2%80%99s%20Public%20Folder/Drop%20Box'

@test "netfs: Drop Box share path uses the U+2019 apostrophe" {
  local hex
  hex="$(printf '%s' "${DROP_BOX_PATH}" | od -An -tx1 | tr -d ' \n')"
  [[ "${hex}" == *"e28099"* ]]
  [[ "${DROP_BOX_PATH}" != *"'"* ]]
}

@test "netfs: share arrays all have the same length" {
  local n="${#SHARE_SERVERS[@]}"
  [[ "${#SHARE_USERS[@]}" -eq "${n}" ]]
  [[ "${#SHARE_PATHS[@]}" -eq "${n}" ]]
  [[ "${#SHARE_MOUNTS[@]}" -eq "${n}" ]]
  [[ "${#SHARE_OP_REFS[@]}" -eq "${n}" ]]
  [[ "${#SHARE_KC_REFS[@]}" -eq "${n}" ]]
  [[ "${#SHARE_MODES[@]}" -eq "${n}" ]]
}

@test "netfs: the four Drop Box shares are configured in netfs mode" {
  local -a want_servers=(mimolette.local tilsit.local arich-mac.local localhost)
  local -a want_hosts=(MIMOLETTE TILSIT ARICH-MAC ASIAGO)
  local i j
  for ((j = 0; j < 4; j += 1)); do
    i=$((j + 2))
    [[ "${SHARE_SERVERS[i]}" == "${want_servers[j]}" ]]
    [[ "${SHARE_MODES[i]}" == "netfs" ]]
    [[ "${SHARE_PATHS[i]}" == "${DROP_BOX_PATH}" ]]
    [[ "${SHARE_MOUNTS[i]}" == "${HOME}/Dock/Drop/${want_hosts[j]}/Drop Box" ]]
  done
}

@test "netfs: pre-existing shares keep their old modes" {
  _stub_everything
  [[ -z "${SHARE_MODES[0]}" ]]
  [[ -z "${SHARE_MODES[1]}" ]]
  NC_STUB_RESULT=0 run --separate-stderr mount_one "${SHARE_SERVERS[0]}" "${SHARE_USERS[0]}" \
    "${SHARE_PATHS[0]}" "${TMPDIR_T}/mp0" "${SHARE_OP_REFS[0]}" "${SHARE_KC_REFS[0]}" "${SHARE_MODES[0]}"
  [[ "${status}" -eq 0 ]]
  grep -q '^mount_one_cred romano.local dsadmin ' "${CALLS_LOG}"
  : >"${CALLS_LOG}"
  NC_STUB_RESULT=0 run --separate-stderr mount_one "${SHARE_SERVERS[1]}" "${SHARE_USERS[1]}" \
    "${SHARE_PATHS[1]}" "${TMPDIR_T}/mp1" "${SHARE_OP_REFS[1]}" "${SHARE_KC_REFS[1]}" "${SHARE_MODES[1]}"
  [[ "${status}" -eq 0 ]]
  grep -qxF "mount_one_netauth mimolette.local extra-vieille/Workspaces ${TMPDIR_T}/mp1 " "${CALLS_LOG}"
  run ! grep -q '^swift' "${CALLS_LOG}"
}

@test "netfs: mounted + port open -> no helper, no umount, returns 0" {
  _stub_netfs
  mkdir -p "${NETFS_MP}"
  touch "${MOUNTED_FLAG}"
  NC_STUB_RESULT=0 run --separate-stderr mount_one "tilsit.local" "" "${DROP_BOX_PATH}" "${NETFS_MP}" "" "" netfs
  [[ "${status}" -eq 0 ]]
  [[ "${stderr}" == *"already mounted"* ]]
  run ! grep -q '^swift' "${CALLS_LOG}"
  run ! grep -q '^umount' "${CALLS_LOG}"
}

@test "netfs: mounted, first probe fails, second succeeds -> no umount, returns 0" {
  _stub_netfs
  mkdir -p "${NETFS_MP}"
  touch "${MOUNTED_FLAG}"
  printf '1\n0\n' >"${TMPDIR_T}/nc.seq"
  NC_STUB_SEQ="${TMPDIR_T}/nc.seq" run --separate-stderr mount_one "tilsit.local" "" "${DROP_BOX_PATH}" "${NETFS_MP}" "" "" netfs
  [[ "${status}" -eq 0 ]]
  [[ "${stderr}" == *"second probe answered"* ]]
  [[ "$(grep -c '^nc ' "${CALLS_LOG}")" -eq 2 ]]
  run ! grep -q '^umount' "${CALLS_LOG}"
}

@test "netfs: mounted + both probes fail -> umount -f on the mount point, returns 0" {
  _stub_netfs
  mkdir -p "${NETFS_MP}"
  touch "${MOUNTED_FLAG}"
  NC_STUB_RESULT=1 run --separate-stderr mount_one "tilsit.local" "" "${DROP_BOX_PATH}" "${NETFS_MP}" "" "" netfs
  [[ "${status}" -eq 0 ]]
  grep -qxF "umount [-f] [${NETFS_MP}]" "${CALLS_LOG}"
  run ! grep -q '^swift' "${CALLS_LOG}"
}

@test "netfs: mounted + port closed + umount fails -> returns 1 and alerts" {
  _stub_netfs
  mkdir -p "${NETFS_MP}"
  touch "${MOUNTED_FLAG}"
  UMOUNT_STUB_RESULT=1 NC_STUB_RESULT=1 run --separate-stderr mount_one "tilsit.local" "" "${DROP_BOX_PATH}" "${NETFS_MP}" "" "" netfs
  [[ "${status}" -eq 1 ]]
  [[ "${stderr}" == *"ERROR: umount -f failed"* ]]
  grep -q '^_notify_user ' "${CALLS_LOG}"
}

@test "netfs: existing writable empty placeholder is made 555 while offline" {
  _stub_netfs
  mkdir -p "${NETFS_MP}"
  chmod 755 "${NETFS_MP}"
  NC_STUB_RESULT=1 run --separate-stderr mount_one "tilsit.local" "" "${DROP_BOX_PATH}" "${NETFS_MP}" "" "" netfs
  [[ "${status}" -eq 0 ]]
  [[ "$(ls -ld "${NETFS_MP}")" == dr-xr-xr-x* ]]
}

@test "netfs: placeholder with local files is an error while offline too" {
  _stub_netfs
  mkdir -p "${NETFS_MP}"
  chmod 755 "${NETFS_MP}"
  printf 'keep me\n' >"${NETFS_MP}/dropped.txt"
  NC_STUB_RESULT=1 run --separate-stderr mount_one "tilsit.local" "" "${DROP_BOX_PATH}" "${NETFS_MP}" "" "" netfs
  [[ "${status}" -eq 1 ]]
  [[ "${stderr}" == *"local files in placeholder"* ]]
  [[ "$(ls -ld "${NETFS_MP}")" == drwxr-xr-x* ]]
  [[ -f "${NETFS_MP}/dropped.txt" ]]
}

@test "netfs: not mounted + port closed -> 555 placeholder, no helper, returns 0" {
  _stub_netfs
  NC_STUB_RESULT=1 run --separate-stderr mount_one "arich-mac.local" "" "${DROP_BOX_PATH}" "${NETFS_MP}" "" "" netfs
  [[ "${status}" -eq 0 ]]
  [[ "${stderr}" == *"offline, skipping"* ]]
  [[ -d "${NETFS_MP}" && ! -L "${NETFS_MP}" ]]
  [[ "$(ls -ld "${NETFS_MP}")" == dr-xr-xr-x* ]]
  run ! grep -q '^swift' "${CALLS_LOG}"
  run ! grep -q '^umount' "${CALLS_LOG}"
}

@test "netfs: not mounted + port open -> helper gets the encoded URL and mount point" {
  _stub_netfs
  NC_STUB_RESULT=0 run --separate-stderr mount_one "tilsit.local" "" "${DROP_BOX_PATH}" "${NETFS_MP}" "" "" netfs
  [[ "${status}" -eq 0 ]]
  [[ "${stderr}" == *"verified mounted"* ]]
  grep -qxF "swift [${NETFS_HELPER}] [smb://tilsit.local/${DROP_URL_PATH}] [${NETFS_MP}]" "${CALLS_LOG}"
}

@test "netfs: localhost share passes --loopback" {
  _stub_netfs
  NC_STUB_RESULT=0 run --separate-stderr mount_one "localhost" "" "${DROP_BOX_PATH}" "${NETFS_MP}" "" "" netfs
  [[ "${status}" -eq 0 ]]
  grep -qxF "swift [${NETFS_HELPER}] [--loopback] [smb://localhost/${DROP_URL_PATH}] [${NETFS_MP}]" "${CALLS_LOG}"
}

@test "netfs: helper fails -> returns 1 and leaves the back-off stamp" {
  _stub_netfs
  SWIFT_STUB_RESULT=1 NC_STUB_RESULT=0 run --separate-stderr mount_one "tilsit.local" "" "${DROP_BOX_PATH}" "${NETFS_MP}" "" "" netfs
  [[ "${status}" -eq 1 ]]
  [[ "${stderr}" == *"NetFS mount failed: rc=-6600"* ]]
  [[ -e "${NETFS_STAMP}" ]]
  [[ "${NETFS_STAMP}" != */*/smb-mount-netfs-fail-*/* ]]
}

@test "netfs: fresh back-off stamp, host online, not mounted -> helper not called, returns 0" {
  _stub_netfs
  mkdir -p "${NETFS_STATE_DIR}"
  touch "${NETFS_STAMP}"
  NC_STUB_RESULT=0 run --separate-stderr mount_one "tilsit.local" "" "${DROP_BOX_PATH}" "${NETFS_MP}" "" "" netfs
  [[ "${status}" -eq 0 ]]
  [[ "${stderr}" == *"backing off after a failed mount"* ]]
  run ! grep -q '^swift' "${CALLS_LOG}"
}

@test "netfs: back-off stamp older than NETFS_RETRY_SECONDS -> helper called" {
  _stub_netfs
  mkdir -p "${NETFS_STATE_DIR}"
  touch -t 202001010000 "${NETFS_STAMP}"
  NETFS_RETRY_SECONDS=900 NC_STUB_RESULT=0 run --separate-stderr mount_one "tilsit.local" "" "${DROP_BOX_PATH}" "${NETFS_MP}" "" "" netfs
  [[ "${status}" -eq 0 ]]
  grep -q '^swift' "${CALLS_LOG}"
}

@test "netfs: successful mount removes the back-off stamp" {
  _stub_netfs
  NC_STUB_RESULT=0 run --separate-stderr mount_one "tilsit.local" "" "${DROP_BOX_PATH}" "${NETFS_MP}" "" "" netfs
  [[ "${status}" -eq 0 ]]
  grep -qxF "rm -f -- ${NETFS_STAMP}" "${CALLS_LOG}"
}

@test "netfs: helper exits 0 but nothing mounted -> returns 1" {
  _stub_netfs
  SWIFT_STUB_NO_MOUNT=1 NC_STUB_RESULT=0 run --separate-stderr mount_one "tilsit.local" "" "${DROP_BOX_PATH}" "${NETFS_MP}" "" "" netfs
  [[ "${status}" -eq 1 ]]
  [[ "${stderr}" == *"verification failed"* ]]
}

@test "netfs: placeholder is a symlink -> returns 1, symlink untouched" {
  _stub_netfs
  mkdir -p "$(dirname "${NETFS_MP}")" "${TMPDIR_T}/elsewhere"
  command ln -s "${TMPDIR_T}/elsewhere" "${NETFS_MP}"
  NC_STUB_RESULT=0 run --separate-stderr mount_one "tilsit.local" "" "${DROP_BOX_PATH}" "${NETFS_MP}" "" "" netfs
  [[ "${status}" -eq 1 ]]
  [[ "${stderr}" == *"ERROR: mount point is a symlink"* ]]
  [[ -L "${NETFS_MP}" ]]
  [[ "$(readlink "${NETFS_MP}")" == "${TMPDIR_T}/elsewhere" ]]
  run ! grep -q '^swift' "${CALLS_LOG}"
}

@test "netfs: non-empty placeholder, not mounted -> returns 1, no helper, file kept" {
  _stub_netfs
  mkdir -p "${NETFS_MP}"
  printf 'keep me\n' >"${NETFS_MP}/dropped.txt"
  NC_STUB_RESULT=0 run --separate-stderr mount_one "tilsit.local" "" "${DROP_BOX_PATH}" "${NETFS_MP}" "" "" netfs
  [[ "${status}" -eq 1 ]]
  [[ "${stderr}" == *"local files in placeholder"* ]]
  [[ -f "${NETFS_MP}/dropped.txt" ]]
  run ! grep -q '^swift' "${CALLS_LOG}"
  grep -q '^_notify_user ' "${CALLS_LOG}"
}

@test "netfs: helper defaults to netfs-mount.swift beside the real script" {
  local link_dir="${TMPDIR_T}/linkbin"
  mkdir -p "${link_dir}"
  command ln -s "${SCRIPT}" "${link_dir}/smb-mount.sh"
  # Source through the symlink in a subshell, as the LaunchAgent runs it.
  run bash -c 'source "$1"; _script_real_dir' _ "${link_dir}/smb-mount.sh"
  [[ "${status}" -eq 0 ]]
  [[ "${output}" == "$(cd -P "${SCRIPT_DIR}" && pwd)" ]]
  [[ -f "${output}/netfs-mount.swift" ]]
}

@test "netfs: placeholder holding only .DS_Store still mounts" {
  _stub_netfs
  mkdir -p "${NETFS_MP}"
  : >"${NETFS_MP}/.DS_Store"
  NC_STUB_RESULT=0 run --separate-stderr mount_one "tilsit.local" "" "${DROP_BOX_PATH}" "${NETFS_MP}" "" "" netfs
  [[ "${status}" -eq 0 ]]
  grep -q '^swift ' "${CALLS_LOG}"
}

@test "mount_one: unknown mode -> returns 1, mounts nothing" {
  _stub_netfs
  NC_STUB_RESULT=0 run --separate-stderr mount_one "tilsit.local" "" "${DROP_BOX_PATH}" "${NETFS_MP}" "" "" bogus
  [[ "${status}" -eq 1 ]]
  [[ "${stderr}" == *"unknown mode 'bogus'"* ]]
  run ! grep -qE '^(swift|umount|mount_one_)' "${CALLS_LOG}"
}
