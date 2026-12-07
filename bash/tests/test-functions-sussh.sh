#!/usr/bin/env bash
#shellcheck shell=bash
# sussh: defined for humans, absent for agents, passes args to a stub ssh.
set -euo pipefail
unset CDPATH

REPO_ROOT="$(CDPATH='' cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
FUNCTIONS="${REPO_ROOT}/bash/functions.sh"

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

if [[ ! -f "${FUNCTIONS}" ]]; then
  echo "FAIL: ${FUNCTIONS} not found" >&2
  exit 1
fi

WORK="$(mktemp -d)"
trap 'rm -rf "${WORK}"' EXIT
mkdir -p "${WORK}/home"
STUB="${WORK}/stub-ssh"
cat >"${STUB}" <<'STUB_EOF'
#!/bin/sh
printf "stub-ssh"
for a in "$@"; do printf " [%s]" "$a"; done
STUB_EOF
chmod +x "${STUB}"

# ${BASH}, not PATH bash: macOS bash 3.2 differs. HOME has no wrappers, so
# functions.sh only warns (stderr is dropped).
sussh_state() { # sussh_state <extra env assignments...>
  env -i PATH="/usr/bin:/bin" HOME="${WORK}/home" SUSSH_REAL_SSH="${STUB}" "$@" \
    "${BASH}" --norc --noprofile -c "
      source '${FUNCTIONS}' >/dev/null 2>&1
      if declare -F sussh >/dev/null; then echo defined; else echo absent; fi
      env | grep -c '^BASH_FUNC_sussh%%' || true
    " 2>/dev/null | tr '\n' ' ' | sed 's/ $//'
}

echo "Case: plain shell defines and exports sussh"
got=$(sussh_state) || true
check "human shell" "defined 1" "${got}"

echo "Case: agent shell (CLAUDECODE=1) has no sussh"
got=$(sussh_state CLAUDECODE=1) || true
check "claude shell" "absent 0" "${got}"

echo "Case: agent shell (CODEX_THREAD_ID set) has no sussh"
got=$(sussh_state CODEX_THREAD_ID=t1) || true
check "codex shell" "absent 0" "${got}"

echo "Case: agent shell drops a sussh exported by the launching terminal"
got=$(sussh_state CLAUDECODE=1 'BASH_FUNC_sussh%%=() {  echo bypass
}') || true
check "inherited export removed" "absent 0" "${got}"

echo "Case: sussh passes arguments through to the ssh binary"
got=$(env -i PATH="/usr/bin:/bin" HOME="${WORK}/home" SUSSH_REAL_SSH="${STUB}" \
  "${BASH}" --norc --noprofile -c "
    source '${FUNCTIONS}' >/dev/null 2>&1
    sussh -p 2222 'user@host name' 'echo hi'
  " 2>/dev/null) || true
check "args reach binary" "stub-ssh [-p] [2222] [user@host name] [echo hi]" "${got}"

echo
if [[ "${fail}" -eq 0 ]]; then
  echo "test-functions-sussh: all cases passed"
else
  echo "test-functions-sussh: FAILURES above"
fi
exit "${fail}"
