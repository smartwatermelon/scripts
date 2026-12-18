#!/usr/bin/env bash
# smb-mount.sh - Idempotent SMB auto-mount for ASIAGO workstation.
# Invoked by ~/Library/LaunchAgents/com.asiago.mount-smb-shares.plist.
# Design: docs/plans/2026-04-16-smb-mount-rebuild-design.md
# Keychain fallback addendum: docs/plans/2026-04-24-smb-mount-keychain-fallback.md
#
# Modes: credential (mount_smbfs), NetAuth (osascript + symlink), netfs
# (netfs-mount.swift, direct mount). See README.md.
#
# Credential sources (in priority order):
#   1. 1Password via `op read` — canonical; used when `op whoami` silent-succeeds.
#   2. macOS login keychain via `security find-generic-password` — fallback
#      when op is locked/unavailable (LaunchAgents have no TTY; biometric
#      prompts would stack indefinitely). Login keychain auto-unlocks at
#      user login so non-interactive reads are silent.
# 1Password values are synced into the keychain automatically on every
# successful `op read` (1Password stays canonical).
#
# Reachability gate: a TCP connect to port 445 (not ping, which stealth-mode
# firewalls drop). Override the probe binary with NC_BIN for tests.
#
# Alerts on persistent failure:
#   - macOS notification banner (rate-limited; see _notify_user).
#   - Persistent sentinel file: ~/.local/state/smb-mount-alert.txt
#     Inspect with: cat ~/.local/state/smb-mount-alert.txt

set -uo pipefail

SCRIPT_NAME="$(basename "${BASH_SOURCE[0]}")"
# Path launchd redirects stdout+stderr to (StandardOutPath/StandardErrorPath in
# com.asiago.mount-smb-shares.plist). log() prints to stderr so it does not
# pollute $() captures (fetch_password returns the password on stdout); both
# streams land in the same on-disk log via launchd. We truncate this file at
# the start of each run so it can't grow unbounded.
LOG_FILE="${HOME}/.local/state/com.asiago.mount-smb-shares.log"

# Parallel arrays — each index defines one share.
# Fields: server | user | share_path | mount_point | op_ref | kc_ref
# Seventh field, mode: "netfs" = direct NetFS mount; "" = infer from the refs.
# Credentials:
#   op_ref  = "op://..."  → 1Password CLI reference (canonical source)
#   kc_ref  = "<service>" → login keychain generic-password service name
#                           (fallback when 1Password vault is locked)
#   BOTH set (recommended): op is canonical, keychain mirrors it. Overnight
#     runs use keychain; next interactive run re-syncs from op if needed.
#   op_ref only: identical to prior behavior — only works when vault unlocked.
#   kc_ref only: keychain-only, never consults 1Password.
#   Both empty:  Apple ID SSO / NetAuth mode — mount via osascript
#                'mount volume' (Finder's NetAuth stack), which always
#                mounts to /Volumes/<basename>. We then symlink mount_point
#                → that /Volumes path so consumers still find the configured
#                location.
#
# Drop Box shares mount at ~/Dock/Drop/<HOST>/Drop Box. The apostrophe is
# U+2019, as macOS names the folder.
DROP_BOX_PATH="Andrew Rich’s Public Folder/Drop Box"
SHARE_SERVERS=(
  "romano.local"
  "mimolette.local"
  "mimolette.local"
  "tilsit.local"
  "arich-mac.local"
  "localhost"
)
SHARE_USERS=(
  "dsadmin"
  ""
  ""
  ""
  ""
  ""
)
SHARE_PATHS=(
  "DSMedia/Archives/ASIAGO/archives"
  "extra-vieille/Workspaces"
  "${DROP_BOX_PATH}"
  "${DROP_BOX_PATH}"
  "${DROP_BOX_PATH}"
  "${DROP_BOX_PATH}"
)
SHARE_MOUNTS=(
  "${HOME}/Downloads/archives"
  "${HOME}/workspaces"
  "${HOME}/Dock/Drop/MIMOLETTE/Drop Box"
  "${HOME}/Dock/Drop/TILSIT/Drop Box"
  "${HOME}/Dock/Drop/ARICH-MAC/Drop Box"
  "${HOME}/Dock/Drop/ASIAGO/Drop Box"
)
SHARE_OP_REFS=(
  # 1Password vault "Private", by ID so a rename cannot break it.
  "op://bg5mciyy25cearfepehuh6nwmi/Synology NAS - dsadmin/password"
  ""
  ""
  ""
  ""
  ""
)
SHARE_KC_REFS=(
  "smb-synology-dsadmin"
  ""
  ""
  ""
  ""
  ""
)
SHARE_MODES=(
  ""
  ""
  "netfs"
  "netfs"
  "netfs"
  "netfs"
)

log() {
  local ts
  ts="$(date '+%Y-%m-%d %H:%M:%S')"
  # Write to stderr so log lines don't pollute $() captures of helper
  # output (e.g. fetch_password prints the password to stdout). The
  # LaunchAgent plist redirects stdout and stderr to the same file, so
  # log ordering and content in the on-disk log are unchanged.
  printf '%s [%s] %s\n' "${ts}" "${SCRIPT_NAME}" "$*" >&2
}

# Percent-encode every character that isn't a URL-safe unreserved char.
# Operates byte-by-byte via od so multi-byte UTF-8 characters are handled
# correctly — each byte gets its own %XX escape rather than encoding only
# the first byte as the prior printf "'${c}" approach did.
url_encode() {
  local s="$1"
  local hex
  hex=$(printf '%s' "${s}" | od -An -tx1 | tr -d ' \n')
  local out="" i byte decimal octal char
  for ((i = 0; i < ${#hex}; i += 2)); do
    byte="${hex:i:2}"
    decimal=$((16#${byte}))
    octal=$(printf '%03o' "${decimal}")
    char=$(printf '%b' "\\${octal}")
    case "${char}" in
      [a-zA-Z0-9.~_-]) out+="${char}" ;;
      *) out+="%${byte^^}" ;;
    esac
  done
  printf '%s' "${out}"
}

# ─── Credential helpers ────────────────────────────────────────────────
# Silent probe: is `op` currently signed in (session valid)?
# Verified 2026-04-24: op whoami does NOT trigger TouchID in either state
# (signed out → exit 1 silently; signed in → exit 0 silently). 2s timeout
# guards against network hiccups or XPC hangs.
#
# Runs in a subshell with OP_SERVICE_ACCOUNT_TOKEN unset so we probe the
# user's personal session — which can read Personal-vault items — rather
# than any ambient service-account session (typically scoped to a single
# Automation vault). Parent env is unaffected. Same auth-context issue
# that the `ssh` wrapper addresses in _unlock_remote_keychain.
_op_whoami_ok() {
  command -v op &>/dev/null || return 1
  (
    unset OP_SERVICE_ACCOUNT_TOKEN
    timeout 2 op whoami >/dev/null 2>&1
  )
}

# Read a password from the login keychain by service name. Login keychain is
# auto-unlocked at user login, so this does not prompt when run from a
# LaunchAgent. Stdout is the password (trailing newline stripped); non-zero
# exit means the item is missing or ACL-denied.
_kc_read() {
  local svc="$1"
  local pw
  pw="$(security find-generic-password -s "${svc}" -w 2>/dev/null)" || return 1
  printf '%s' "${pw%$'\n'}"
}

# Create or update a login-keychain generic password.
#
# If the item already exists, we UPDATE it WITHOUT -T so the existing ACL
# is preserved. Adding -T flags on an existing item triggers a macOS auth
# dialog to authorize the ACL change — which would fire every time
# 1Password and the keychain drift apart. Not what we want for a silent
# background sync.
#
# If the item does not exist (unusual — Task 7's manual seed is supposed
# to create it), we CREATE it with -T so LaunchAgent runs can read it
# silently via the pre-authorized binaries.
_kc_write() {
  local svc="$1" acct="$2" pw="$3"
  if security find-generic-password -s "${svc}" -a "${acct}" >/dev/null 2>&1; then
    security add-generic-password \
      -s "${svc}" -a "${acct}" -w "${pw}" -U 2>/dev/null
  else
    security add-generic-password \
      -s "${svc}" -a "${acct}" -w "${pw}" \
      -T /usr/bin/security \
      -T /sbin/mount_smbfs \
      -T "${HOME}/.local/bin/smb-mount.sh" 2>/dev/null
  fi
}

# Surface a user-visible alert. Dual-channel because macOS frequently
# suppresses script-origin notifications silently (Focus mode, missing
# Automation permission for the invoking terminal, etc.):
#   1. osascript banner — rate-limited to once per BANNER_COOLDOWN_SECONDS
#      (default 30 min) so a persistent failure doesn't spam Notification
#      Center. A successful run (see main) clears the cooldown so the next
#      failure alerts immediately.
#   2. Persistent sentinel file — overwritten on EVERY call; survives
#      banner suppression. Inspect with:
#          cat ~/.local/state/smb-mount-alert.txt
# Paths and cooldown are env-overridable for tests.
# Modification time of a file, in epoch seconds; 0 if unavailable.
#
# `stat` is not portable: BSD/macOS spells this `-f '%m'`, GNU/Linux spells
# it `-c '%Y'`, and GNU's `-f` means *filesystem* info, so it prints a
# "File: ..." block rather than failing in a way a bare `||` would catch.
# Try BSD first (this script's home platform), then GNU, and validate that
# what came back is actually a number before trusting it.
_file_mtime() {
  local f="$1" ts=""
  ts=$(stat -f '%m' "${f}" 2>/dev/null) || ts=""
  [[ "${ts}" =~ ^[0-9]+$ ]] || ts=$(stat -c '%Y' "${f}" 2>/dev/null) || ts=""
  [[ "${ts}" =~ ^[0-9]+$ ]] || ts=0
  printf '%s' "${ts}"
}

_notify_user() {
  local title="$1" msg="$2"
  local alert_file="${ALERT_FILE:-${HOME}/.local/state/smb-mount-alert.txt}"
  local cooldown_file="${BANNER_COOLDOWN_FILE:-${HOME}/.local/state/smb-mount-banner.ts}"
  local cooldown_sec="${BANNER_COOLDOWN_SECONDS:-1800}"

  printf '[%s] %s: %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "${title}" "${msg}" \
    >"${alert_file}" 2>/dev/null || true

  local now banner_ts age
  now=$(date +%s)
  if [[ -f "${cooldown_file}" ]]; then
    banner_ts=$(_file_mtime "${cooldown_file}")
    age=$((now - banner_ts))
  else
    age=$((cooldown_sec + 1))
  fi

  if ((age > cooldown_sec)); then
    osascript -e "display notification \"${msg}\" with title \"${title}\"" \
      >/dev/null 2>&1 || true
    touch "${cooldown_file}" 2>/dev/null || true
  fi
}

# Fetch the password for a share. 1Password is canonical; keychain is a
# mirror usable when the vault is locked. Flow:
#   1. If op_ref set AND `op whoami` silent-succeeds:
#        → op read with 5s timeout
#        → on success, compare to kc (if kc_ref set) and update kc on diff
#        → return op value
#   2. If kc_ref set: return kc value
#   3. Otherwise: notify + return 1
# Called only when a share needs (re)mounting, so the per-run cost is
# bounded and does not fire while shares are already mounted.
fetch_password() {
  local user="$1" op_ref="$2" kc_ref="$3"
  local pw=""

  if [[ -n "${op_ref}" ]] && _op_whoami_ok; then
    # Same auth-context subshell as _op_whoami_ok — use the user's
    # personal session to read the Personal-vault item.
    if pw="$( (
      unset OP_SERVICE_ACCOUNT_TOKEN
      timeout 5 op read "${op_ref}" 2>/dev/null
    ))" && [[ -n "${pw}" ]]; then
      pw="${pw%$'\n'}"
      log "  op read succeeded (${op_ref})"
      if [[ -n "${kc_ref}" ]]; then
        local kc_pw
        kc_pw="$(_kc_read "${kc_ref}")" || kc_pw=""
        if [[ "${kc_pw}" != "${pw}" ]]; then
          if _kc_write "${kc_ref}" "${user}" "${pw}"; then
            log "  keychain updated from 1Password (${kc_ref})"
          else
            log "  WARNING: keychain write failed for ${kc_ref}"
          fi
        fi
      fi
      printf '%s' "${pw}"
      return 0
    fi
    log "  op unavailable or read failed; falling back to keychain"
  fi

  if [[ -n "${kc_ref}" ]]; then
    if pw="$(_kc_read "${kc_ref}")" && [[ -n "${pw}" ]]; then
      log "  keychain read succeeded (${kc_ref})"
      printf '%s' "${pw}"
      return 0
    fi
    log "  keychain read failed for ${kc_ref}"
    _notify_user "SMB password lookup failed" \
      "Missing or unreadable keychain entry: ${kc_ref}"
    return 1
  fi

  log "  no credential source available for ${user}"
  return 1
}

# True if $1 is currently a mount point for any smbfs mount.
# Uses grep -F for a literal mount-point match so paths with regex
# metacharacters (., +, [, etc.) don't broaden the match.
is_mounted() {
  local mp="$1"
  local out
  out="$(mount)"
  grep -qF " on ${mp} (smbfs" <<<"${out}"
}

# True if anything at all (any fstype) is currently mounted at $1.
any_mount_at() {
  local mp="$1"
  local out
  out="$(mount)"
  grep -qF " on ${mp} (" <<<"${out}"
}

# Find any smbfs mount whose source URL (after normalization) equals $1
# (e.g. "mimolette.local/extra-vieille/Workspaces"). Prints the mount path
# (/Volumes/...) on stdout, returns 1 with no output if no match.
#
# Normalization strips the leading "//" and any "user@" prefix that appears
# before the first path separator, leaving "server/path". Exact-match (rather
# than a suffix glob) eliminates the collision class where two shares share
# a path tail (e.g. "A.local/foo" vs "B.local/bar/foo").
find_existing_smbfs_mount() {
  local key="$1"
  local mount_out line src mp tail line_no_opts
  mount_out="$(mount)"
  while IFS= read -r line; do
    # Strip the options block " (fstype, ...)" first so the remaining string is
    # purely "<source> on <mountpoint>". This avoids mis-parses when " on "
    # appears inside the source URL (e.g. //server/share on ice/path).
    line_no_opts="${line% (*}"
    mp="${line_no_opts##* on }" # mount point: after the last " on "
    src="${line_no_opts% on *}" # source: before the last " on "
    tail="${src#//}"
    # Strip user@ only when @ appears before the first /, so a legitimate @ in
    # the path (e.g. //server/foo@bar) is not mistaken for auth credentials.
    if [[ "${tail}" == *"@"* && "${tail%%@*}" != *"/"* ]]; then
      tail="${tail#*@}"
    fi
    if [[ "${tail}" == "${key}" && "${line}" == *"(smbfs"* ]]; then
      printf '%s\n' "${mp}"
      return 0
    fi
  done <<<"${mount_out}"
  return 1
}

# Make sure the mount point is a directory ready to receive mount_smbfs.
prepare_mount_point() {
  local mp="$1"
  if any_mount_at "${mp}"; then
    log "Detaching stale mount at ${mp}"
    local umount_err
    if ! umount_err="$(umount "${mp}" 2>&1)"; then
      log "  warning: umount failed (${umount_err}); mount_smbfs may report Device busy"
    fi
  fi
  if [[ -L "${mp}" ]]; then
    log "Removing stale symlink at mount point: ${mp}"
    rm -f "${mp}"
  fi
  if [[ -e "${mp}" && ! -d "${mp}" ]]; then
    log "Removing non-directory at mount point: ${mp}"
    rm -f "${mp}"
  fi
  if [[ ! -e "${mp}" ]]; then
    log "Creating mount point: ${mp}"
    mkdir -p "${mp}"
  fi
}

# Ensure $link is a symlink pointing at $target, replacing other state if safe.
# Refuses to clobber a non-empty directory (returns 1 after logging).
ensure_symlink() {
  local link="$1" target="$2"
  if [[ -L "${link}" ]]; then
    local current
    current="$(readlink "${link}")"
    if [[ "${current}" == "${target}" ]]; then
      return 0
    fi
    log "  replacing symlink ${link} (was -> ${current})"
    rm -f "${link}"
  elif [[ -d "${link}" ]]; then
    if ! rmdir "${link}" 2>/dev/null; then
      log "  ERROR: ${link} is a non-empty directory, refusing to replace with symlink"
      return 1
    fi
  elif [[ -e "${link}" ]]; then
    rm -f "${link}"
  fi
  ln -sfn "${target}" "${link}"
}

# Mount via mount_smbfs with URL-embedded credentials sourced from either
# 1Password (canonical) or the login keychain (fallback). Credential
# resolution is delegated to fetch_password, which handles the op-whoami
# safety gate and keychain fallback.
mount_one_cred() {
  local server="$1"
  local user="$2"
  local share_path="$3"
  local mp="$4"
  local op_ref="$5"
  local kc_ref="$6"

  prepare_mount_point "${mp}"

  local pw
  if ! pw="$(fetch_password "${user}" "${op_ref}" "${kc_ref}")"; then
    return 1
  fi

  local enc_user enc_pw
  enc_user="$(url_encode "${user}")"
  enc_pw="$(url_encode "${pw}")"
  local url="//${enc_user}:${enc_pw}@${server}/${share_path}"

  local mount_err
  if mount_err="$(mount_smbfs -N "${url}" "${mp}" 2>&1)"; then
    log "  mount_smbfs succeeded"
  else
    [[ -n "${enc_pw}" ]] && mount_err="${mount_err//${enc_pw}/REDACTED}"
    mount_err="$(sed 's|:[^@]*@|:REDACTED@|g' <<<"${mount_err}")"
    log "  mount_smbfs failed: ${mount_err}"
    if grep -qiE "authentication|permission denied|session setup failed" <<<"${mount_err}"; then
      _notify_user "SMB mount auth error" \
        "Failed to mount //${server}/${share_path} — check keychain: ${kc_ref:-(none)}"
    fi
    return 1
  fi

  if ! is_mounted "${mp}"; then
    log "  verification failed: ${mp} not in mount table"
    return 1
  fi
  log "  verified mounted"
  return 0
}

# Mount via NetAuth (AppleScript), which uses the Apple-ID SSO / IdMS stack
# Finder uses. Cannot specify a destination path — macOS always picks
# /Volumes/<basename>. We then ensure mount_point is a symlink to that path.
# 4th arg (required): pre-computed find_existing_smbfs_mount result from the
# caller's already-ok check — passed through to avoid a redundant subshell.
# May be empty string (share not yet mounted); that is distinct from absent.
mount_one_netauth() {
  local server="$1"
  local share_path="$2"
  local mp="$3"
  [[ $# -ge 4 ]] || {
    log "BUG: mount_one_netauth requires 4 args (existing pre-computed by caller)"
    return 1
  }
  local existing="$4"

  local server_share="${server}/${share_path}"
  local url="smb://${server_share}"

  if [[ -z "${existing}" ]]; then
    log "  mounting via NetAuth: ${url}"
    # URL passed via argv (not shell-interpolated into AppleScript source), so any
    # backslash / double-quote / space in a future share path round-trips safely.
    local osa_err
    if ! osa_err="$(
      osascript - "${url}" 2>&1 <<'APPLESCRIPT'
on run argv
  mount volume (item 1 of argv)
end run
APPLESCRIPT
    )"; then
      log "  osascript mount volume failed: ${osa_err}"
      return 1
    fi
    existing="$(find_existing_smbfs_mount "${server_share}")"
    if [[ -z "${existing}" ]]; then
      log "  ERROR: osascript reported success but share not found in mount table"
      return 1
    fi
    log "  mounted at ${existing}"
  fi

  if ! ensure_symlink "${mp}" "${existing}"; then
    return 1
  fi
  log "  symlink ${mp} -> ${existing} verified"
  return 0
}

# Return 0 if SSO-mode share is already fully satisfied: symlink exists and
# points to a live smbfs mount of the expected share.
# Optional 3rd arg: pre-computed find_existing_smbfs_mount result to avoid a
# redundant subshell when the caller already has the value.
sso_already_ok() {
  local mp="$1" server_share="$2" existing="${3:-}"
  [[ -L "${mp}" ]] || return 1
  local current
  current="$(readlink "${mp}")"
  is_mounted "${current}" || return 1
  if [[ -z "${existing}" ]]; then
    existing="$(find_existing_smbfs_mount "${server_share}")"
  fi
  [[ "${existing}" == "${current}" ]]
}

# True if TCP 445 on $1 connects within 2 s (-G, macOS nc). Not ICMP:
# stealth mode drops ping. NC_BIN lets tests stub it.
smb_port_open() {
  local server="$1"
  "${NC_BIN:-/usr/bin/nc}" -z -G 2 "${server}" 445 >/dev/null 2>&1
}

# Directory that really holds this script; the LaunchAgent runs it through
# a symlink. A readlink loop: older readlink lacks -f.
_script_real_dir() {
  local src="${BASH_SOURCE[0]}" dir target
  while [[ -L "${src}" ]]; do
    dir="$(cd -P "$(dirname "${src}")" && pwd)"
    target="$(readlink "${src}")"
    [[ "${target}" == /* ]] || target="${dir}/${target}"
    src="${target}"
  done
  cd -P "$(dirname "${src}")" && pwd
}

# Build smb://<server>/<path> with each path component percent-encoded and
# the "/" separators kept.
netfs_url() {
  local server="$1" share_path="$2"
  local url="smb://${server}" part
  local -a parts
  IFS='/' read -r -a parts <<<"${share_path}"
  for part in "${parts[@]}"; do
    [[ -n "${part}" ]] || continue
    url+="/$(url_encode "${part}")"
  done
  printf '%s' "${url}"
}

# True if directory $1 holds anything except .DS_Store.
_dir_has_files() {
  local entry
  for entry in "$1"/* "$1"/.[!.]* "$1"/..?*; do
    [[ -e "${entry}" || -L "${entry}" ]] || continue
    [[ "$(basename "${entry}")" == ".DS_Store" ]] && continue
    return 0
  done
  return 1
}

# Record a failed mount so the next runs back off; a failed touch only warns.
_netfs_stamp_fail() {
  if ! { mkdir -p "$(dirname "$1")" && touch "$1"; }; then
    log "  WARNING: cannot write back-off stamp $1"
  fi
}

# netfs mode: mount at $mp via netfs-mount.swift. Deletes only its own
# back-off stamp. An offline host returns 0, so launchd does not alert.
mount_one_netfs() {
  local server="$1" share_path="$2" mp="$3"
  local swift_bin="${SWIFT_BIN:-/usr/bin/swift}"
  local umount_bin="${UMOUNT_BIN:-/sbin/umount}"
  local helper="${NETFS_HELPER:-}"
  local fail_stamp
  fail_stamp="${NETFS_STATE_DIR:-${HOME}/.local/state}/smb-mount-netfs-fail-$(url_encode "${mp}")"

  # 1. Mounted: keep while the host answers, else force off. Runs first:
  #    a stat of a dead mount's root can stall.
  if is_mounted "${mp}"; then
    if smb_port_open "${server}"; then
      log "  already mounted, skipping"
      return 0
    fi
    # One missed probe on a busy host must not cut a share mid-copy.
    sleep "${NETFS_REPROBE_SLEEP:-5}"
    if smb_port_open "${server}"; then
      log "  second probe answered; already mounted, skipping"
      return 0
    fi
    log "  host gone (SMB port 445 closed twice); force-unmounting ${mp}"
    local umount_err
    if umount_err="$(timeout 10 "${umount_bin}" -f "${mp}" 2>&1)"; then
      log "  unmounted"
      return 0
    fi
    log "  ERROR: umount -f failed, dead mount remains: ${umount_err}"
    _notify_user "SMB dead mount" "Could not unmount ${mp}; ${server} is offline"
    return 1
  fi

  # 2. Placeholder: a read-only (555) directory, so nothing is dropped
  #    into the local folder while the host is offline.
  if [[ -L "${mp}" ]]; then
    log "  ERROR: mount point is a symlink, not a directory: ${mp}"
    return 1
  fi
  if [[ -e "${mp}" && ! -d "${mp}" ]]; then
    log "  ERROR: mount point exists and is not a directory: ${mp}"
    return 1
  fi
  if [[ ! -e "${mp}" ]]; then
    log "  creating read-only placeholder: ${mp}"
    if ! mkdir -p "${mp}"; then
      log "  ERROR: could not create placeholder ${mp}"
      return 1
    fi
  fi
  # Local files are an error, online or not; they stay in place and movable.
  if _dir_has_files "${mp}"; then
    log "  ERROR: local files in placeholder; refusing to mount over them: ${mp}"
    _notify_user "SMB mount blocked" "Local files in ${mp}; move them, then it will mount"
    return 1
  fi
  if ! chmod 555 "${mp}"; then
    log "  ERROR: could not make placeholder read-only: ${mp}"
    return 1
  fi

  # 3. Not mounted, host offline: skip quietly (see the header comment).
  if ! smb_port_open "${server}"; then
    log "  offline, skipping: ${server}"
    return 0
  fi

  # 4. Not mounted, host online: mount, unless a recent failure stamp says wait.
  if [[ -e "${fail_stamp}" ]]; then
    local age=$(($(date +%s) - $(_file_mtime "${fail_stamp}")))
    local retry="${NETFS_RETRY_SECONDS:-900}"
    if ((age < retry)); then
      log "  backing off after a failed mount; $((retry - age))s left"
      return 0
    fi
  fi
  if [[ -z "${helper}" ]]; then
    local dir
    if ! dir="$(_script_real_dir)"; then
      log "  ERROR: cannot find the directory of ${SCRIPT_NAME}"
      return 1
    fi
    helper="${dir}/netfs-mount.swift"
  fi
  if [[ ! -f "${helper}" ]]; then
    log "  ERROR: NetFS helper not found: ${helper}"
    return 1
  fi

  local url
  url="$(netfs_url "${server}" "${share_path}")"
  local -a helper_args=()
  [[ "${server}" == "localhost" ]] && helper_args+=("--loopback")
  helper_args+=("${url}" "${mp}")

  log "  mounting via NetFS: ${url}"
  local helper_err
  if ! helper_err="$(timeout 60 "${swift_bin}" "${helper}" "${helper_args[@]}" 2>&1)"; then
    log "  NetFS mount failed: ${helper_err}"
    _netfs_stamp_fail "${fail_stamp}"
    return 1
  fi
  if ! is_mounted "${mp}"; then
    log "  verification failed: ${mp} not in mount table"
    _netfs_stamp_fail "${fail_stamp}"
    return 1
  fi
  rm -f -- "${fail_stamp}"
  log "  verified mounted"
  return 0
}

mount_one() {
  local server="$1"
  local user="$2"
  local share_path="$3"
  local mp="$4"
  local op_ref="$5"
  local kc_ref="$6"
  local mode="${7:-}"

  if [[ "${mode}" == "netfs" ]]; then
    log "Processing (NetFS) //${server}/${share_path} -> ${mp}"
    mount_one_netfs "${server}" "${share_path}" "${mp}"
    return
  elif [[ -n "${mode}" ]]; then
    log "ERROR: unknown mode '${mode}' for //${server}/${share_path}"
    return 1
  fi

  local auth_label
  if [[ -n "${op_ref}" && -n "${kc_ref}" ]]; then
    auth_label="${user}@ (op+kc)"
  elif [[ -n "${op_ref}" ]]; then
    auth_label="${user}@ (op)"
  elif [[ -n "${kc_ref}" ]]; then
    auth_label="${user}@ (kc)"
  else
    auth_label="(NetAuth/SSO)"
  fi
  log "Processing ${auth_label} //${server}/${share_path} -> ${mp}"

  local existing=""
  if [[ -n "${op_ref}" || -n "${kc_ref}" ]]; then
    if is_mounted "${mp}"; then
      log "  already mounted, skipping"
      return 0
    fi
  else
    existing="$(find_existing_smbfs_mount "${server}/${share_path}")" || true
    if sso_already_ok "${mp}" "${server}/${share_path}" "${existing}"; then
      log "  already mounted via symlink, skipping"
      return 0
    fi
  fi

  if ! smb_port_open "${server}"; then
    log "  unreachable (SMB port 445 closed or timed out): ${server}"
    return 1
  fi

  if [[ -n "${op_ref}" || -n "${kc_ref}" ]]; then
    mount_one_cred "${server}" "${user}" "${share_path}" "${mp}" "${op_ref}" "${kc_ref}"
  else
    mount_one_netauth "${server}" "${share_path}" "${mp}" "${existing}"
  fi
}

main() {
  # Reset per-run log so it can't grow unbounded. Launchd holds this file in
  # append mode, so writes after truncate correctly resume at position 0.
  : >"${LOG_FILE}" 2>/dev/null || true

  log "Starting SMB mount pass (${#SHARE_SERVERS[@]} shares configured)"

  local failures=0
  local i
  for ((i = 0; i < ${#SHARE_SERVERS[@]}; i += 1)); do
    if ! mount_one \
      "${SHARE_SERVERS[i]}" \
      "${SHARE_USERS[i]}" \
      "${SHARE_PATHS[i]}" \
      "${SHARE_MOUNTS[i]}" \
      "${SHARE_OP_REFS[i]}" \
      "${SHARE_KC_REFS[i]}" \
      "${SHARE_MODES[i]}"; then
      failures=$((failures + 1))
    fi
  done

  if ((failures > 0)); then
    log "Finished with ${failures} failure(s)"
    return 1
  fi
  # netfs shares of offline hosts count as success, so say "no failures",
  # not "all mounted".
  log "Finished, no failures"
  # Clear any stale sentinel + banner cooldown from a prior alert — all
  # shares are healthy now. Next failure (if any) fires a banner
  # immediately rather than waiting out the leftover cooldown.
  rm -f \
    "${ALERT_FILE:-${HOME}/.local/state/smb-mount-alert.txt}" \
    "${BANNER_COOLDOWN_FILE:-${HOME}/.local/state/smb-mount-banner.ts}" \
    2>/dev/null || true
  return 0
}

# Skip main when sourced (e.g., by bats tests loading function defs).
# Mirrors the guard in the `ssh` wrapper in this repo.
if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
  main "$@"
fi
