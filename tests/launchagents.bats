#!/usr/bin/env bats
# Every tracked LaunchAgent plist parses and carries a Label equal to its
# file name. Uses python3 plistlib, not plutil, so it runs on the Linux CI.

REPO_ROOT="$(cd "${BATS_TEST_DIRNAME}/.." && pwd)"

@test "every LaunchAgents plist parses and its Label matches its file name" {
  local plist label expected count=0
  for plist in "${REPO_ROOT}"/LaunchAgents/*.plist; do
    [ -e "${plist}" ]
    expected="$(basename "${plist}" .plist)"
    label="$(python3 -I -c '
import plistlib, sys
with open(sys.argv[1], "rb") as fh:
    print(plistlib.load(fh)["Label"])
' "${plist}")"
    [ "${label}" = "${expected}" ] || {
      echo "${plist}: Label '${label}' != '${expected}'"
      return 1
    }
    count=$((count + 1))
  done
  [ "${count}" -gt 0 ]
}
