#!/usr/bin/env bats
# bats tests for launchagents-sync.sh
#
# Run from repo root:  bats tests/launchagents-sync.bats
#
# Every command that reads or changes system state is a *_BIN variable, and
# setup() points each at a stub. The stub launchctl keeps its "loaded" state in
# files under the per-test temp dir. The ln, rm and mkdir stubs run the real tool
# only when every path argument is inside that temp dir, so no input can reach a
# real file on the host. The plists are tiny fixtures, read without plutil.

setup() {
  REPO_ROOT="$(cd "$(dirname "${BATS_TEST_FILENAME:?must be run via bats}")/.." && pwd)"
  T="${BATS_TEST_TMPDIR:?bats 1.4 or later is required}"
  STUBS="${T}/stubs"
  export REC="${T}/rec"
  export TMPROOT="${T}"
  export REPO_DIR="${T}/repo"
  export DEST_DIR="${T}/dest"
  mkdir -p "${STUBS}" "${REC}/loaded" "${REPO_DIR}/LaunchAgents" "${DEST_DIR}"

  cat >"${STUBS}/launchctl" <<'EOF2'
#!/usr/bin/env bash
echo "launchctl $*" >>"${REC}/calls.log"
case "$1" in
  print)
    f="${REC}/loaded/${2##*/}"
    [[ -f "${f}" ]] || exit 113
    printf '%s = {\n\tactive count = 0\n\tpath = %s\n\ttype = LaunchAgent\n}\n' "$2" "$(cat "${f}")"
    ;;
  bootout)
    unlink "${REC}/loaded/${2##*/}"
    ;;
  bootstrap)
    base="${3##*/}"
    printf '%s' "$3" >"${REC}/loaded/${base%.plist}"
    ;;
esac
EOF2
  cat >"${STUBS}/ln" <<'EOF2'
#!/usr/bin/env bash
echo "ln $*" >>"${REC}/calls.log"
for a in "$@"; do
  [[ "${a}" == -* ]] && continue
  [[ "${a}" == "${TMPROOT:?}"/* && "${a}" != *..* ]] || { echo "ln stub: ${a} is outside the temp dir" >&2; exit 99; }
done
exec /bin/ln "$@"
EOF2
  cat >"${STUBS}/rm" <<'EOF2'
#!/usr/bin/env bash
echo "rm $*" >>"${REC}/calls.log"
for a in "$@"; do
  [[ "${a}" == -* ]] && continue
  [[ "${a}" == "${TMPROOT:?}"/* && "${a}" != *..* ]] || { echo "rm stub: ${a} is outside the temp dir" >&2; exit 99; }
done
exec /bin/rm "$@"
EOF2
  cat >"${STUBS}/mkdir" <<'EOF2'
#!/usr/bin/env bash
echo "mkdir $*" >>"${REC}/calls.log"
for a in "$@"; do
  [[ "${a}" == -* ]] && continue
  [[ "${a}" == "${TMPROOT:?}"/* && "${a}" != *..* ]] || { echo "mkdir stub: ${a} is outside the temp dir" >&2; exit 99; }
done
exec /bin/mkdir "$@"
EOF2
  cat >"${STUBS}/id" <<'EOF2'
#!/usr/bin/env bash
echo "${STUB_UID:-501}"
EOF2
  cat >"${STUBS}/hostname" <<'EOF2'
#!/usr/bin/env bash
echo "${STUB_HOST:-ASiAGO}"
EOF2
  cat >"${STUBS}/sleep" <<'EOF2'
#!/usr/bin/env bash
echo "sleep $*" >>"${REC}/calls.log"
EOF2
  chmod +x "${STUBS}"/*

  export LAUNCHCTL_BIN="${STUBS}/launchctl" LN_BIN="${STUBS}/ln" RM_BIN="${STUBS}/rm"
  export ID_BIN="${STUBS}/id" HOSTNAME_BIN="${STUBS}/hostname" MKDIR_BIN="${STUBS}/mkdir"
  export SLEEP_BIN="${STUBS}/sleep"

  A=com.andrewrich.tm-caffeinate # RunAtLoad true
  B=com.asiago.mount-smb-shares  # RunAtLoad false
  U=com.example.unmapped         # not in the host table
  make_plist "${A}" true
  make_plist "${B}" false
  make_plist "${U}" false
  # The real LABEL_OFF is empty, so the "off" tests run a copy of the script whose tables
  # also hold this made-up label. The copy sits in REPO_DIR, so it finds the fixtures.
  D=com.example.parked # in the host table and tracked as disabled, in the copy only
  make_plist "${D}" true
  REAL_SYNC="${REPO_ROOT}/launchagents-sync.sh"
  SYNC="${REPO_DIR}/launchagents-sync.sh"
  patched_copy "${REAL_SYNC}" "${SYNC}" "${D}"
}

# patched_copy <script> <dest> <label>: copy the script and add <label> as ASIAGO to both tables.
patched_copy() {
  awk -v label="$3" '
    { print }
    /^declare -rA LABEL_(HOSTS|OFF)=\($/ { printf "  [%s]=\"ASIAGO\"\n", label }
  ' "$1" >"$2"
  chmod +x "$2"
}

make_plist() {
  cat >"${REPO_DIR}/LaunchAgents/$1.plist" <<EOF2
<?xml version="1.0" encoding="UTF-8"?>
<plist version="1.0">
<!-- RunAtLoad in a comment must not count -->
<dict>
  <key>Label</key>
  <string>$1</string>
  <key>RunAtLoad</key>
  <$2/>
</dict>
</plist>
EOF2
}

# Put one label fully in sync: link in place and job loaded from the repo file.
sync_label() {
  ln -s "${REPO_DIR}/LaunchAgents/$1.plist" "${DEST_DIR}/$1.plist"
  printf '%s' "${REPO_DIR}/LaunchAgents/$1.plist" >"${REC}/loaded/$1"
}

calls() { cat "${REC}/calls.log" 2>/dev/null || true; }

# Count the logged calls that match a pattern. A bare `! cmd` would not fail a test.
count_calls() { calls | grep -Ec "$1" || true; }

@test "check: all applicable plists in sync exits 0" {
  sync_label "${A}"
  sync_label "${B}"
  run "${SYNC}" --check
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"OK     ${A}"* ]]
  [[ "${output}" == *"OK     ${B}"* ]]
  [[ "${output}" == *"All in sync."* ]]
}

@test "check is the default mode and changes nothing" {
  sync_label "${A}"
  run "${SYNC}"
  [ "${status}" -eq 1 ] # B is not linked
  [ "$(count_calls '^(ln|rm|mkdir) |bootout|bootstrap')" -eq 0 ]
}

@test "check: unmapped plist is skipped and never counts as drift" {
  sync_label "${A}"
  sync_label "${B}"
  run "${SYNC}" --check
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"SKIP   ${U}: no host mapping"* ]]
}

@test "check: missing symlink is drift" {
  sync_label "${A}"
  run "${SYNC}" --check
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"DRIFT  ${B}: not linked"* ]]
}

@test "check: symlink to another path is drift" {
  sync_label "${A}"
  sync_label "${B}"
  unlink "${DEST_DIR}/${B}.plist"
  ln -s "${T}/elsewhere.plist" "${DEST_DIR}/${B}.plist"
  run "${SYNC}" --check
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"DRIFT  ${B}: link points at ${T}/elsewhere.plist"* ]]
}

@test "check: real file at the destination is drift" {
  sync_label "${A}"
  echo real >"${DEST_DIR}/${B}.plist"
  run "${SYNC}" --check
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"${B}: ${DEST_DIR}/${B}.plist is a real file"* ]]
}

@test "check: job loaded from another path is drift" {
  sync_label "${A}"
  sync_label "${B}"
  printf '%s' "${T}/old/${B}.plist" >"${REC}/loaded/${B}"
  run "${SYNC}" --check
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"DRIFT  ${B}: job is loaded from ${T}/old/${B}.plist"* ]]
}

@test "check: linked but not loaded is drift" {
  sync_label "${A}"
  sync_label "${B}"
  unlink "${REC}/loaded/${B}"
  run "${SYNC}" --check
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"DRIFT  ${B}: job is not loaded"* ]]
}

@test "check: a link into the repo with a missing target is reported" {
  sync_label "${A}"
  sync_label "${B}"
  ln -s "${REPO_DIR}/LaunchAgents/com.asiago.gone.plist" "${DEST_DIR}/com.asiago.gone.plist"
  run "${SYNC}" --check
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"DANGLE ${DEST_DIR}/com.asiago.gone.plist -> ${REPO_DIR}/LaunchAgents/com.asiago.gone.plist"* ]]
}

@test "check: a dangling link outside the repo is not ours" {
  sync_label "${A}"
  sync_label "${B}"
  ln -s "${T}/nowhere.plist" "${DEST_DIR}/com.other.thing.plist"
  run "${SYNC}" --check
  [ "${status}" -eq 0 ]
}

@test "wrong host: check skips everything and exits 0" {
  export STUB_HOST=MIMOLETTE
  run "${SYNC}" --check
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"No LaunchAgents apply to host MIMOLETTE."* ]]
  [[ "${output}" == *"SKIP   ${A}: hosts ASIAGO, this host is MIMOLETTE"* ]]
}

@test "wrong host: install without labels changes nothing" {
  export STUB_HOST=MIMOLETTE
  run "${SYNC}" --install
  [ "${status}" -eq 0 ]
  [ "$(count_calls '^(ln|rm) |bootout|bootstrap')" -eq 0 ]
  [ -z "$(ls -A "${DEST_DIR}")" ]
}

@test "wrong host: install of a named label is refused" {
  export STUB_HOST=TILSIT
  run "${SYNC}" --install "${A}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"does not apply to host TILSIT"* ]]
  [ "$(count_calls '^ln ')" -eq 0 ]
}

@test "install: unmapped label is refused" {
  run "${SYNC}" --install "${U}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"has no host mapping"* ]]
}

@test "install: label with a path in it is refused" {
  run "${SYNC}" --install "../evil"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"bad label"* ]]
}

@test "install: boots out, links, then bootstraps, in that order" {
  printf '%s' "${T}/old/${A}.plist" >"${REC}/loaded/${A}"
  ln -s "${T}/old/${A}.plist" "${DEST_DIR}/${A}.plist"
  run "${SYNC}" --install "${A}"
  [ "${status}" -eq 0 ]
  mapfile -t seq < <(calls | grep -E '^(launchctl (bootout|bootstrap)|ln) ' | cut -d' ' -f1-2)
  [ "${#seq[@]}" -eq 3 ]
  [ "${seq[0]}" = "launchctl bootout" ]
  [ "${seq[1]}" = "ln -sfn" ]
  [ "${seq[2]}" = "launchctl bootstrap" ]
  [ "$(readlink "${DEST_DIR}/${A}.plist")" = "${REPO_DIR}/LaunchAgents/${A}.plist" ]
  run "${SYNC}" --check
  [ "${status}" -eq 1 ] # B is still missing, A is in sync
  [[ "${output}" == *"OK     ${A}"* ]]
}

@test "install: a job that is not loaded gets no bootout" {
  run "${SYNC}" --install "${B}"
  [ "${status}" -eq 0 ]
  [ "$(count_calls bootout)" -eq 0 ]
  calls | grep -q "launchctl bootstrap gui/501 ${DEST_DIR}/${B}.plist"
}

@test "install: a plist already in sync is left alone" {
  sync_label "${A}"
  run "${SYNC}" --install "${A}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"already in sync"* ]]
  [ "$(count_calls '^ln |bootout|bootstrap')" -eq 0 ]
}

@test "install: a real file at the destination is refused and kept" {
  echo precious >"${DEST_DIR}/${A}.plist"
  run "${SYNC}" --install "${A}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"REFUSE ${A}"* ]]
  [ "$(cat "${DEST_DIR}/${A}.plist")" = precious ]
  [ ! -L "${DEST_DIR}/${A}.plist" ]
  [ "$(count_calls '^(ln|rm) |bootout|bootstrap')" -eq 0 ]
}

@test "install: one refusal does not stop the other labels" {
  echo precious >"${DEST_DIR}/${A}.plist"
  run "${SYNC}" --install
  [ "${status}" -eq 1 ]
  [ "$(readlink "${DEST_DIR}/${B}.plist")" = "${REPO_DIR}/LaunchAgents/${B}.plist" ]
}

@test "install: warns before reloading a RunAtLoad job, not for others" {
  run "${SYNC}" --install "${A}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"WARN   ${A}: RunAtLoad is true"* ]]
  run "${SYNC}" --install "${B}"
  [ "${status}" -eq 0 ]
  [[ "${output}" != *"WARN   ${B}"* ]]
}

@test "install: fails when the job is not loaded afterwards" {
  cat >"${STUBS}/launchctl" <<'EOF2'
#!/usr/bin/env bash
echo "launchctl $*" >>"${REC}/calls.log"
[[ "$1" == print ]] && exit 113
exit 0
EOF2
  run "${SYNC}" --install "${B}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"FAIL   ${B}: after bootstrap"* ]]
}

@test "install: refuses a REPO_DIR inside a worktree" {
  mkdir -p "${T}/r/.claude/worktrees/w/LaunchAgents"
  REPO_DIR="${T}/r/.claude/worktrees/w" run "${SYNC}" --install
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"is a worktree"* ]]
  [ "$(count_calls '^ln ')" -eq 0 ]
}

@test "install: refuses a REPO_DIR whose .git is a file, as in a linked worktree" {
  mkdir -p "${T}/wt/LaunchAgents"
  echo "gitdir: /elsewhere" >"${T}/wt/.git"
  REPO_DIR="${T}/wt" run "${SYNC}" --install
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"is a worktree"* ]]
  [ "$(count_calls '^ln ')" -eq 0 ]
}

@test "uninstall: boots out a job still loaded from the repo when its link is gone" {
  printf '%s' "${REPO_DIR}/LaunchAgents/${A}.plist" >"${REC}/loaded/${A}"
  run "${SYNC}" --uninstall "${A}"
  [ "${status}" -eq 0 ]
  [ "$(count_calls "launchctl bootout gui/501/${A}")" -eq 1 ]
  [ "$(count_calls '^rm ')" -eq 0 ]
}

@test "uninstall: leaves a job loaded from elsewhere alone when there is no link" {
  printf '%s' "${T}/old/${A}.plist" >"${REC}/loaded/${A}"
  run "${SYNC}" --uninstall "${A}"
  [ "${status}" -eq 0 ]
  [ "$(count_calls bootout)" -eq 0 ]
}

@test "uninstall: requires at least one label" {
  run "${SYNC}" --uninstall
  [ "${status}" -eq 2 ]
  [[ "${output}" == *"needs at least one label"* ]]
  [ "$(count_calls '^rm ')" -eq 0 ]
}

@test "uninstall: boots out, then removes a repo link" {
  sync_label "${A}"
  run "${SYNC}" --uninstall "${A}"
  [ "${status}" -eq 0 ]
  [ ! -e "${DEST_DIR}/${A}.plist" ]
  [ ! -L "${DEST_DIR}/${A}.plist" ]
  mapfile -t seq < <(calls | grep -E '^(launchctl bootout|rm) ' | cut -d' ' -f1-2)
  [ "${seq[0]}" = "launchctl bootout" ]
  [ "${seq[1]}" = "rm -f" ]
  # The plist in the repo is untouched.
  [ -f "${REPO_DIR}/LaunchAgents/${A}.plist" ]
}

@test "uninstall: a link that points outside the repo is refused" {
  ln -s "${T}/elsewhere.plist" "${DEST_DIR}/${A}.plist"
  run "${SYNC}" --uninstall "${A}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"REFUSE ${A}: link points at ${T}/elsewhere.plist"* ]]
  [ -L "${DEST_DIR}/${A}.plist" ]
  [ "$(count_calls '^rm ')" -eq 0 ]
}

@test "uninstall: a real file is refused and never removed" {
  echo precious >"${DEST_DIR}/${A}.plist"
  run "${SYNC}" --uninstall "${A}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"REFUSE ${A}"* ]]
  [ "$(cat "${DEST_DIR}/${A}.plist")" = precious ]
  [ "$(count_calls '^rm |bootout')" -eq 0 ]
}

@test "uninstall: a label with no link is a no-op" {
  run "${SYNC}" --uninstall "${A}"
  [ "${status}" -eq 0 ]
  [ "$(count_calls '^rm |bootout')" -eq 0 ]
}

@test "uninstall: removes a dangling repo link" {
  ln -s "${REPO_DIR}/LaunchAgents/com.asiago.gone.plist" "${DEST_DIR}/com.asiago.gone.plist"
  run "${SYNC}" --uninstall com.asiago.gone
  [ "${status}" -eq 0 ]
  [ ! -L "${DEST_DIR}/com.asiago.gone.plist" ]
}

@test "root is refused in every mode" {
  export STUB_UID=0
  run "${SYNC}" --check
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"refusing to run as root"* ]]
  run "${SYNC}" --install
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"refusing to run as root"* ]]
  run "${SYNC}" --uninstall "${A}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"refusing to run as root"* ]]
  [ ! -s "${REC}/calls.log" ]
}

@test "run through a symlink, it still finds the repo it lives in" {
  mkdir -p "${T}/bin"
  ln -s "${SYNC}" "${T}/bin/launchagents-sync.sh"
  run env -u REPO_DIR "${T}/bin/launchagents-sync.sh" --check
  [[ "${output}" == *"OFF    ${D}: disabled on ASIAGO, not loaded"* ]]
}

@test "unknown option exits 2" {
  run "${SYNC}" --bogus
  [ "${status}" -eq 2 ]
}

@test "check: extra arguments are refused" {
  run "${SYNC}" --check "${A}"
  [ "${status}" -eq 2 ]
}

@test "check: a disabled plist that is not loaded is OFF and not drift" {
  sync_label "${A}"
  sync_label "${B}"
  run "${SYNC}" --check
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"OFF    ${D}: disabled on ASIAGO, not loaded"* ]]
}

@test "check: a disabled plist that is loaded is drift" {
  sync_label "${A}"
  sync_label "${B}"
  sync_label "${D}"
  run "${SYNC}" --check
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"DRIFT  ${D}: tracked as disabled on ASIAGO, but the job is loaded from ${REPO_DIR}/LaunchAgents/${D}.plist"* ]]
}

@test "check: a disabled plist needs no link" {
  sync_label "${A}"
  sync_label "${B}"
  [ ! -e "${DEST_DIR}/${D}.plist" ]
  run "${SYNC}" --check
  [ "${status}" -eq 0 ]
}

@test "check: the OFF state is per host, so another host sees SKIP" {
  export STUB_HOST=MIMOLETTE
  run "${SYNC}" --check
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"SKIP   ${D}: hosts ASIAGO, this host is MIMOLETTE"* ]]
}

@test "install: a disabled plist is skipped and never linked or loaded" {
  run "${SYNC}" --install
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"SKIP   ${D}: disabled on ASIAGO"* ]]
  [ ! -e "${DEST_DIR}/${D}.plist" ]
  [ ! -e "${REC}/loaded/${D}" ]
}

@test "install: naming a disabled label is refused" {
  run "${SYNC}" --install "${D}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"is tracked as disabled on ASIAGO"* ]]
  [ "$(count_calls '^ln |bootstrap')" -eq 0 ]
}

# Prints the labels in LABEL_OFF that have no LABEL_HOSTS entry in the script, one per line.
off_labels_without_host() {
  bash -c 'src=$(cat "$1"); off=$(sed -n "/^declare -rA LABEL_OFF=(/,/^)/p" <<<"$src" | grep -o "com\.[A-Za-z0-9._-]*"); for l in $off; do sed -n "/^declare -rA LABEL_HOSTS=(/,/^)/p" <<<"$src" | grep -q "\[$l\]" || echo "$l"; done' _ "$1"
}

@test "host table: every OFF label in the real script also has a host entry" {
  # Passes with an empty list; the next two tests show the check can fail.
  run off_labels_without_host "${REAL_SYNC}"
  [ "${status}" -eq 0 ]
  [ -z "${output}" ]
}

@test "host table: the checker passes a fixture OFF label that has a host entry" {
  grep -q "^  \[${D}\]=" "${SYNC}"
  run off_labels_without_host "${SYNC}"
  [ -z "${output}" ]
}

@test "host table: the checker flags a fixture OFF label with no host entry" {
  awk -v label="${D}" '/^declare -rA LABEL_OFF=\($/ { print; printf "  [%s]=\"ASIAGO\"\n", label; next } { print }' "${REAL_SYNC}" >"${T}/nohost.sh"
  run off_labels_without_host "${T}/nohost.sh"
  [ "${output}" = "${D}" ]
}

@test "real script: the OFF list is empty and a plain check runs under set -u" {
  [ -z "$(sed -n '/^declare -rA LABEL_OFF=(/,/^)/p' "${REAL_SYNC}" | grep -o 'com\.[A-Za-z0-9._-]*')" ]
  run "${REAL_SYNC}" --check
  [ "${status}" -ne 2 ]
  [[ "${output}" != *"unbound variable"* ]]
}

@test "host table: every tracked plist in the repo has a host entry" {
  local f label
  for f in "${REPO_ROOT}"/LaunchAgents/*.plist; do
    label="$(basename "${f}" .plist)"
    grep -q "^  \[${label}\]=" "${REPO_ROOT}/launchagents-sync.sh" || { echo "no host entry: ${label}"; return 1; }
  done
}

# Stub launchctl for the race: print reports a job as loaded for LINGER more calls
# after bootout (STUB_LINGER=-1 means forever). bootstrap fails while FAILS > 0.
race_stub() {
  cat >"${STUBS}/launchctl" <<'EOF2'
#!/usr/bin/env bash
echo "launchctl $*" >>"${REC}/calls.log"
case "$1" in
  print)
    f="${REC}/loaded/${2##*/}"
    if [[ -f "${f}" ]]; then
      printf '%s = {\n\tpath = %s\n}\n' "$2" "$(cat "${f}")"
      exit 0
    fi
    n="$(cat "${REC}/linger" 2>/dev/null || echo 0)"
    if [[ "${n}" -ne 0 ]]; then
      [[ "${n}" -gt 0 ]] && echo $((n - 1)) >"${REC}/linger"
      printf '%s = {\n\tpath = %s\n}\n' "$2" "${REC}/old"
      exit 0
    fi
    exit 113
    ;;
  bootout)
    unlink "${REC}/loaded/${2##*/}"
    echo "${STUB_LINGER:-0}" >"${REC}/linger"
    ;;
  bootstrap)
    n="$(cat "${REC}/fails" 2>/dev/null || echo 0)"
    if [[ "${n}" -ne 0 ]]; then
      [[ "${n}" -gt 0 ]] && echo $((n - 1)) >"${REC}/fails"
      echo "Bootstrap failed: 5: Input/output error" >&2
      exit 5
    fi
    base="${3##*/}"
    printf '%s' "$3" >"${REC}/loaded/${base%.plist}"
    ;;
esac
EOF2
  chmod +x "${STUBS}/launchctl"
  printf '%s' "${T}/old/${A}.plist" >"${REC}/loaded/${A}"
  ln -s "${T}/old/${A}.plist" "${DEST_DIR}/${A}.plist"
}

@test "install: bootstrap waits until the booted-out job is gone" {
  race_stub
  STUB_LINGER=3 run "${SYNC}" --install "${A}"
  [ "${status}" -eq 0 ]
  [[ "${output}" == *"DONE   ${A}"* ]]
  [ "$(count_calls '^sleep 0.5')" -eq 3 ]
  # After bootout: 3 prints see the job, the 4th sees it gone, and only then bootstrap runs.
  mapfile -t seq < <(calls | sed -n '/^launchctl bootout/,/^launchctl bootstrap/p' | grep -E '^launchctl (print|bootstrap)' | cut -d' ' -f1-2)
  [ "${#seq[@]}" -eq 5 ]
  [ "${seq[4]}" = "launchctl bootstrap" ]
  [ "$(count_calls bootstrap)" -eq 1 ]
}

@test "install: a job that never goes away fails and is never bootstrapped" {
  race_stub
  STUB_LINGER=-1 run "${SYNC}" --install "${A}"
  [ "${status}" -eq 1 ]
  [[ "${output}" == *"FAIL   ${A}: the job is still loaded"* ]]
  [[ "${output}" != *"DONE"* ]]
  [ "$(count_calls bootstrap)" -eq 0 ]
  [ "$(count_calls '^sleep 0.5')" -eq 20 ]
}

@test "install: a bootstrap that fails once is retried and succeeds" {
  race_stub
  echo 1 >"${REC}/fails"
  run "${SYNC}" --install "${A}"
  [ "${status}" -eq 0 ]
  [ "$(count_calls bootstrap)" -eq 2 ]
  [[ "${output}" == *"DONE   ${A}: linked and loaded"* ]]
}

@test "install: a bootstrap that always fails ends in FAIL, never DONE" {
  race_stub
  echo -1 >"${REC}/fails"
  run "${SYNC}" --install "${A}"
  [ "${status}" -eq 1 ]
  [ "$(count_calls bootstrap)" -eq 3 ]
  [[ "${output}" == *"FAIL   ${A}: bootstrap failed 3 times"* ]]
  [[ "${output}" != *"DONE"* ]]
}
