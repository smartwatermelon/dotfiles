#!/usr/bin/env bash
#shellcheck shell=bash
# git-wrapper.sh: a successful `git init` of a new repo prints the new-repo note on stderr, and changes nothing else.
set -uo pipefail
unset CDPATH

TESTS_DIR="$(CDPATH='' cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WORKDIR="$(mktemp -d "${TMPDIR:-/tmp}/git-new-repo-note-test.XXXXXX")" || exit 1
trap 'rm -rf "${WORKDIR}"' EXIT

# shellcheck source=lib/git-env-isolation.sh
source "${TESTS_DIR}/lib/git-env-isolation.sh"
isolate_git_env "${WORKDIR}"
# No global config: its template and hooks would run in every fixture.
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null
unset CLAUDECODE CODEX_THREAD_ID CODEX_SESSION_ID NEW_REPO_NOTE _GIT_WRAPPER_ACTIVE

# shellcheck source=/dev/null
source "${TESTS_DIR}/../git-wrapper.sh"

fail=0
OUT="${WORKDIR}/out"
ERR="${WORKDIR}/err"

check() {
  local label="$1" expected="$2" actual="$3"
  if [[ "${expected}" == "${actual}" ]]; then
    echo "  PASS: ${label}"
  else
    echo "  FAIL: ${label} — expected [${expected}], got [${actual}]"
    fail=1
  fi
}

# run <NEW_REPO_NOTE value, or "unset"> <git args...>: wrapped git in WORKDIR. Sets rc and notes (copies printed).
run() {
  local value="$1"
  shift
  rc=0
  (
    cd "${WORKDIR}" || exit 99
    if [[ "${value}" == "unset" ]]; then
      git "$@"
    else
      NEW_REPO_NOTE="${value}" git "$@"
    fi
  ) >"${OUT}" 2>"${ERR}" || rc=$?
  notes="$(grep -c '^\[new-repo\] Starting a new repo?' "${ERR}" || true)"
}

echo "Case: a new repo gets the whole note, on stderr only"
run 1 init -b main new1
check "exit status" "0" "${rc}"
check "note printed once" "1" "${notes}"
expected="[new-repo] Starting a new repo? The supported path is new-repo.sh, then clone:
[new-repo]   ~/Developer/github-workflows/new-repo.sh <owner>/<name>
[new-repo] Why: https://github.com/smartwatermelon/dev-env/blob/main/docs/runbooks/new-repo.md
[new-repo] git init ran as asked. Ignore this if you know what you are doing."
actual="$(<"${ERR}")"
check "note text" "${expected}" "${actual}"
physical="$(cd "${WORKDIR}" && pwd -P)"
actual="$(<"${OUT}")"
check "stdout is git's own" "Initialized empty Git repository in ${physical}/new1/.git/" "${actual}"

echo "Case: git -C <dir> init"
mkdir "${WORKDIR}/new2"
run 1 -C new2 init -q
check "note printed once" "1" "${notes}"

echo "Case: gating"
run 0 init -q new3
check "NEW_REPO_NOTE=0 hides it" "0" "${notes}"
run unset init -q new4
check "stderr not a terminal, variable unset" "0" "${notes}"

echo "Case: re-init of a repo that is not new"
command git init -q -b main "${WORKDIR}/has-commit"
command git -C "${WORKDIR}/has-commit" -c user.name=t -c user.email=t@example.com commit -q --allow-empty -m x
run 1 init -q has-commit
check "has a commit: exit status" "0" "${rc}"
check "has a commit: no note" "0" "${notes}"
command git -C "${WORKDIR}/has-commit" symbolic-ref HEAD refs/heads/unborn
run 1 init -q has-commit
check "has a commit, HEAD unborn: no note" "0" "${notes}"
command git init -q "${WORKDIR}/has-origin"
command git -C "${WORKDIR}/has-origin" remote add origin git@github.com:example/example.git
run 1 init -q has-origin
check "has an origin: no note" "0" "${notes}"

echo "Case: other subcommands and a failed init"
run 1 clone -q new1 cloned
check "clone: exit status" "0" "${rc}"
check "clone: no note" "0" "${notes}"
run 1 -C new1 status
check "status: no note" "0" "${notes}"
: >"${WORKDIR}/a-file"
want_rc=0
(cd "${WORKDIR}" && command git init -q a-file) >/dev/null 2>&1 || want_rc=$?
run 1 init -q a-file
check "failed init: git's exit status" "${want_rc}" "${rc}"
check "failed init: no note" "0" "${notes}"

echo "Case: init succeeds but the wrapper cannot cd there"
rc=0
(
  # Shadow the builtin so only the wrapper's cd into new5 fails.
  cd() {
    [[ "${1:-}" == "new5" ]] && return 1
    builtin cd "$@" || return
  }
  cd "${WORKDIR}" || exit 99
  NEW_REPO_NOTE=1 git init -q new5
) >"${OUT}" 2>"${ERR}" || rc=$?
check "exit status" "0" "${rc}"
notes="$(grep -c '^\[new-repo\]' "${ERR}" || true)"
check "no note" "0" "${notes}"

echo "Case: a set -eu caller keeps going"
# A child shell: errexit is ignored in a subshell on the left of ||.
child="set -eu; cd \"\$1\"; git init -q new6; echo reached"
NEW_REPO_NOTE=1 "${BASH}" --norc --noprofile -c "${child}" _ "${WORKDIR}" >"${OUT}" 2>"${ERR}"
check "exit status" "0" "$?"
actual="$(<"${OUT}")"
check "caller reached its next line" "reached" "${actual}"

echo
if [[ "${fail}" -eq 0 ]]; then
  echo "test-git-wrapper-new-repo-note: all cases passed"
else
  echo "test-git-wrapper-new-repo-note: FAILURES above"
fi
exit "${fail}"
