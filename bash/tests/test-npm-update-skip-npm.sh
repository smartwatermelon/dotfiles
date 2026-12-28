#!/usr/bin/env bash
#shellcheck shell=bash
# _npm_update names the packages it updates and never names npm,
# which Homebrew owns. npm is stubbed.
set -euo pipefail
shopt -s inherit_errexit
unset CDPATH

REPO_ROOT="$(CDPATH='' cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"

fail=0

check() {
  local label="$1" expected="$2" actual="$3"
  if [[ "${expected}" == "${actual}" ]]; then
    echo "  PASS: ${label}"
  else
    echo "  FAIL: ${label} — expected [${expected}], got [${actual}]"
    fail=1
  fi
}

_fn_src="$(bash --norc --noprofile -c '
  source "$1" >/dev/null 2>&1 || exit 1
  declare -f _npm_update
' _ "${REPO_ROOT}/bash/functions.sh")"
if [[ -z "${_fn_src}" ]]; then
  echo "FAIL: could not extract _npm_update from functions.sh" >&2
  exit 1
fi

HOME="$(mktemp -d "${TMPDIR:-/tmp}/npm-update-test-home.XXXXXX")"
export HOME
trap 'rm -rf "${HOME}"' EXIT

# Runs _npm_update with a stubbed npm in a separate bash process.
# The stub answers `npm ls` from LS_OUT/LS_RC and records every other call.
driver="${HOME}/driver.sh"
cat >"${driver}" <<'EOF'
_notif() { echo "notif: $*" >>"${NOTIFS}"; }
_update_log() { cat >/dev/null; }
npm() {
  if [[ "$1" == "ls" ]]; then
    [[ -n "${LS_OUT}" ]] && printf '%s\n' "${LS_OUT}"
    return "${LS_RC}"
  fi
  echo "$*" >>"${CALLS}"
  return "${UPDATE_RC}"
}
eval "${FN_SRC}"
rc=0
_npm_update || rc=$?
cat "${CALLS}"
cat "${NOTIFS}"
echo "rc=${rc}"
EOF

# $1: `npm ls` output; $2: its exit code; $3: `npm update` exit code.
# Prints the npm calls, the notifications, then "rc=<exit>".
run_case() {
  local calls="${HOME}/npm-calls" notifs="${HOME}/notifs"
  : >"${calls}"
  : >"${notifs}"
  LS_OUT="$1" LS_RC="$2" UPDATE_RC="${3:-0}" CALLS="${calls}" \
    NOTIFS="${notifs}" FN_SRC="${_fn_src}" \
    "${BASH}" --norc --noprofile "${driver}"
}

root="/opt/homebrew/lib"

echo "Case: npm in the global tree is left out"
out="$(run_case "${root}
${root}/node_modules/eas-cli
${root}/node_modules/npm
${root}/node_modules/wrangler" 0)"
check "update names every package except npm" \
  "update -g --verbose eas-cli wrangler" "$(grep '^update ' <<<"${out}" || true)"
check "exit 0" "rc=0" "${out##*$'\n'}"

echo "Case: no npm in the global tree"
out="$(run_case "${root}
${root}/node_modules/eas-cli" 0)"
check "update names the package" \
  "update -g --verbose eas-cli" "$(grep '^update ' <<<"${out}" || true)"

echo "Case: a scoped package keeps its scope; a name that starts with npm is kept"
out="$(run_case "${root}
${root}/node_modules/@scope/tool
${root}/node_modules/npm-check-updates" 0)"
check "scoped name and npm-check-updates are both named" \
  "update -g --verbose @scope/tool npm-check-updates" \
  "$(grep '^update ' <<<"${out}" || true)"

echo "Case: only npm is global"
out="$(run_case "${root}
${root}/node_modules/npm" 0)"
check "no update call (a bare npm update -g means every package)" \
  "" "$(grep '^update ' <<<"${out}" || true)"
check "exit 0" "rc=0" "${out##*$'\n'}"

echo "Case: no global packages"
out="$(run_case "${root}" 0)"
check "no update call" "" "$(grep '^update ' <<<"${out}" || true)"
check "exit 0" "rc=0" "${out##*$'\n'}"

echo "Case: npm ls reports a problem tree but still lists it"
out="$(run_case "npm error code ELSPROBLEMS
npm error missing: peer@1, required by /x/node_modules/y
${root}
${root}/node_modules/eas-cli" 1)"
check "update still runs, with only the listed package" \
  "update -g --verbose eas-cli" "$(grep '^update ' <<<"${out}" || true)"
check "exit 0" "rc=0" "${out##*$'\n'}"

echo "Case: the listing fails"
out="$(run_case "npm error something" 7)"
check "no update call" "" "$(grep '^update ' <<<"${out}" || true)"
check "failure propagated" "rc=7" "${out##*$'\n'}"

echo "Case: the update fails"
out="$(run_case "${root}
${root}/node_modules/eas-cli" 0 4)"
check "failure propagated" "rc=4" "${out##*$'\n'}"

echo
if [[ "${fail}" -eq 0 ]]; then
  echo "test-npm-update-skip-npm: all cases passed"
else
  echo "test-npm-update-skip-npm: FAILURES above"
fi
exit "${fail}"
