#!/usr/bin/env bash
#shellcheck shell=bash
# gh-wrapper.sh: `gh repo create` prints the new-repo note once, in both modes. A stub stands in for the real gh.
set -uo pipefail
unset CDPATH

REPO_ROOT="$(CDPATH='' cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
WRAPPER="${REPO_ROOT}/bash/gh-wrapper.sh"

TMP="$(mktemp -d "${TMPDIR:-/tmp}/gh-new-repo-note-test.XXXXXX")" || exit 1
trap 'rm -rf "${TMP}"' EXIT
# The wrapper symlink first on PATH, as ~/.local/bin/gh is, then the stub, ahead of any real gh.
mkdir -p "${TMP}/wrapbin" "${TMP}/realbin" "${TMP}/home"
ln -s "${WRAPPER}" "${TMP}/wrapbin/gh"
cat >"${TMP}/realbin/gh" <<'STUB'
#!/bin/sh
echo "stub-stdout"
echo "stub-stderr" >&2
printf '%s\n' "$@" >"${STUB_LOG}"
exit "${STUB_RC:-0}"
STUB
chmod +x "${TMP}/realbin/gh"
if [[ ! -x "${TMP}/realbin/gh" ]]; then
  echo "FAIL: no stub gh; refusing to run, a real gh could answer" >&2
  exit 1
fi

LOG="${TMP}/argv"
OUT="${TMP}/out"
ERR="${TMP}/err"
# env -i: agent variables and tokens from the runner must not reach the wrapper.
TEST_ENV=(env -i PATH="${TMP}/wrapbin:${TMP}/realbin:/usr/bin:/bin" HOME="${TMP}/home"
  TMPDIR="${TMP}" GH_APP_ROUTES_FILE=/dev/null GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null
  STUB_LOG="${LOG}")
# Outside any repo: identity routing would act on its remote.
cd "${TMP}" || exit 1

fail=0
mode=""
check() {
  local label="$1" expected="$2" actual="$3"
  if [[ "${expected}" == "${actual}" ]]; then
    echo "  PASS: ${mode}: ${label}"
  else
    echo "  FAIL: ${mode}: ${label} — expected [${expected}], got [${actual}]"
    fail=1
  fi
}

# run <VAR=value, or ""> <gh args...>, in ${mode}. Sets rc and notes (copies printed).
run() {
  local -a cmd=("${TEST_ENV[@]}")
  [[ -n "$1" ]] && cmd+=("$1")
  shift
  if [[ "${mode}" == "function" ]]; then
    # ${BASH}, not PATH bash: bash 3.2 makes the wrapper return early.
    cmd+=(WRAP="${WRAPPER}" "${BASH}" --norc --noprofile -c "source \"\${WRAP}\"; gh \"\$@\"" _)
  else
    cmd+=("${TMP}/wrapbin/gh")
  fi
  rm -f "${LOG}"
  rc=0
  "${cmd[@]}" "$@" >"${OUT}" 2>"${ERR}" || rc=$?
  notes="$(grep -c '^\[new-repo\] Starting a new repo?' "${ERR}" || true)"
}

# expect <notes wanted> <label> <VAR=value, or ""> <gh args...>: note count, and argv reaches the stub unchanged.
expect() {
  local want="$1" label="$2" want_argv got_argv
  shift 2
  run "$@"
  shift
  check "${label}: notes" "${want}" "${notes}"
  want_argv="$(printf '%s\n' "$@")"
  got_argv="$(cat "${LOG}" 2>/dev/null || true)"
  check "${label}: argv" "${want_argv}" "${got_argv}"
}

for mode in standalone function; do
  echo "Case: ${mode} mode"
  expect 1 "repo create" NEW_REPO_NOTE=1 repo create foo
  expected="[new-repo] Starting a new repo? The supported path is new-repo.sh, then clone:
[new-repo]   ~/Developer/github-workflows/new-repo.sh <owner>/<name>
[new-repo] Why: https://github.com/smartwatermelon/dev-env/blob/main/docs/runbooks/new-repo.md
[new-repo] Continuing with gh repo create. Ignore this if you know what you are doing.
stub-stderr"
  actual="$(<"${ERR}")"
  check "note text, before gh's own stderr" "${expected}" "${actual}"
  actual="$(<"${OUT}")"
  check "stdout is gh's own" "stub-stdout" "${actual}"

  expect 1 "repo new (alias)" NEW_REPO_NOTE=1 repo new foo --private
  expect 1 "global flags first" NEW_REPO_NOTE=1 -R o/r --hostname github.com repo create foo
  expect 1 "-h is --homepage" NEW_REPO_NOTE=1 repo create foo -h https://example.com
  expect 1 "another template" NEW_REPO_NOTE=1 repo create foo --template example/other
  expect 1 "template name as a description" NEW_REPO_NOTE=1 repo create foo -d smartwatermelon/repo-template
  expect 1 "argument with a newline" NEW_REPO_NOTE=1 repo create foo -d $'a\nb c'

  expect 0 "--template X" NEW_REPO_NOTE=1 repo create o/n --template smartwatermelon/repo-template --private
  expect 0 "--template=X" NEW_REPO_NOTE=1 repo create o/n --template=smartwatermelon/repo-template
  expect 0 "-p X" NEW_REPO_NOTE=1 repo create o/n -p smartwatermelon/repo-template
  expect 0 "template, mixed case" NEW_REPO_NOTE=1 repo create o/n -p SmartWatermelon/Repo-Template

  expect 0 "repo view" NEW_REPO_NOTE=1 repo view o/n
  expect 0 "pr create" NEW_REPO_NOTE=1 pr create -R smartwatermelon/x --title t
  expect 0 "repo create --help" NEW_REPO_NOTE=1 repo create --help

  expect 0 "NEW_REPO_NOTE=0" NEW_REPO_NOTE=0 repo create foo
  expect 0 "unset, stderr not a terminal" "" repo create foo

  TEST_ENV+=(STUB_RC=7)
  run NEW_REPO_NOTE=1 repo create foo
  check "exit status passes through" "7" "${rc}"
  unset 'TEST_ENV[-1]'
done

echo
if [[ "${fail}" -eq 0 ]]; then
  echo "test-gh-wrapper-new-repo-note: all cases passed"
else
  echo "test-gh-wrapper-new-repo-note: FAILURES above"
fi
exit "${fail}"
