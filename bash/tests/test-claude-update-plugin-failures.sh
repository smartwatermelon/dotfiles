#!/usr/bin/env bash
#shellcheck shell=bash
# _claude_update skips "@builtin" plugins and returns 1 naming any
# plugin-phase failure.
set -euo pipefail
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

if ! command -v jq &>/dev/null; then
  echo "FAIL: jq is required (the function under test needs it)" >&2
  exit 1
fi

_fn_src="$(bash --norc --noprofile -c '
  source "$1" >/dev/null 2>&1 || exit 1
  declare -f _claude_update
' _ "${REPO_ROOT}/bash/functions.sh")"
if [[ -z "${_fn_src}" ]]; then
  echo "FAIL: could not extract _claude_update from functions.sh" >&2
  echo "      (the function may have been renamed or removed)" >&2
  exit 1
fi

tmp="$(mktemp -d)"
trap 'rm -rf "${tmp}"' EXIT

# make_home <name> <failing-id>: fake HOME with a stub claude that records
# `plugin update` ids and fails <failing-id>.
make_home() {
  local name="$1" failing="$2"
  local home="${tmp}/${name}"
  mkdir -p "${home}/.local/bin"
  : >"${tmp}/${name}.calls"
  cat >"${home}/.local/bin/claude" <<EOF
#!/usr/bin/env bash
if [[ "\$1 \$2" == "plugin list" ]]; then
  cat <<'JSON'
[
  {"id": "local-plugin@some-marketplace", "scope": "user", "enabled": true, "installPath": "/x"},
  {"id": "cc-plugin-privacy@builtin", "scope": "user", "enabled": true, "version": "1.0.0"}
]
JSON
elif [[ "\$1 \$2" == "plugin update" ]]; then
  printf '%s\n' "\$3" >>"${tmp}/${name}.calls"
  if [[ "\$3" == "${failing}" ]]; then
    echo "✘ Failed to update plugin \"\$3\""
    exit 1
  fi
fi
exit 0
EOF
  chmod +x "${home}/.local/bin/claude"
  printf '%s\n' "${home}"
}

# run_update <home>: run _claude_update; returns its exit code.
run_update() {
  HOME="$1" bash --norc --noprofile -c '
    _notif() { printf "%s\n" "$*"; }
    _update_log() { cat >/dev/null; }
    eval "$1"
    _claude_update
  ' _ "${_fn_src}" 2>&1
}

echo "Case: built-in plugins are skipped"
ok_home="$(make_home ok "")"
ok_rc=0
ok_output="$(run_update "${ok_home}")" || ok_rc=$?
if grep -qx 'cc-plugin-privacy@builtin' "${tmp}/ok.calls"; then
  check "built-in plugin does not reach plugin update" "yes" "no"
else
  check "built-in plugin does not reach plugin update" "yes" "yes"
fi
if grep -qx 'local-plugin@some-marketplace' "${tmp}/ok.calls"; then
  check "marketplace plugin still reaches plugin update" "yes" "yes"
else
  check "marketplace plugin still reaches plugin update" "yes" "no"
fi
if grep -q 'cc-plugin-privacy@builtin.*skipped' <<<"${ok_output}"; then
  check "skipped built-in plugin is named in the output" "yes" "yes"
else
  check "skipped built-in plugin is named in the output" "yes" "no"
fi

echo "Case: an all-success run returns 0"
check "return code with no failures" "0" "${ok_rc}"

echo "Case: a plugin update failure surfaces"
bad_home="$(make_home bad "local-plugin@some-marketplace")"
bad_rc=0
bad_output="$(run_update "${bad_home}")" || bad_rc=$?
if [[ "${bad_rc}" -ne 0 ]]; then
  check "return code is non-zero after a plugin failure" "yes" "yes"
else
  check "return code is non-zero after a plugin failure" "yes" "no"
fi
# Match the summary line: the per-plugin "failed" line predates the fix.
if grep -q 'claude update finished with failures:.*local-plugin@some-marketplace' <<<"${bad_output}"; then
  check "summary line names the failed plugin" "yes" "yes"
else
  check "summary line names the failed plugin" "yes" "no"
fi

echo "Case: unparseable plugin list surfaces"
junk_home="$(make_home junk "")"
sed -i '' 's/^\[$/not json [/' "${junk_home}/.local/bin/claude"
junk_rc=0
junk_output="$(run_update "${junk_home}")" || junk_rc=$?
if [[ "${junk_rc}" -ne 0 ]] && grep -q 'finished with failures:.*plugin list' <<<"${junk_output}"; then
  check "malformed plugin list JSON returns non-zero" "yes" "yes"
else
  check "malformed plugin list JSON returns non-zero" "yes" "no"
fi

echo
if [[ "${fail}" -eq 0 ]]; then
  echo "test-claude-update-plugin-failures: all cases passed"
else
  echo "test-claude-update-plugin-failures: FAILURES above"
  printf '%s\n' "--- ok output ---" "${ok_output}" "--- bad output ---" "${bad_output}"
fi
exit "${fail}"
