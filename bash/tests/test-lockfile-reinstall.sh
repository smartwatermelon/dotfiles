#!/usr/bin/env bash
#shellcheck shell=bash
# Tests for lockfile-reinstall.sh. Stubs only: never reach a real npm, pnpm or rm.
set -uo pipefail
unset CDPATH
unset -f git gh 2>/dev/null || true

REPO_ROOT="$(CDPATH='' cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
SRC_HOOKS="${REPO_ROOT}/git/hooks"

WORKDIR="$(mktemp -d "${TMPDIR:-/tmp}/lockfile-reinstall-test.XXXXXX")"
WORKDIR="$(CDPATH='' cd "${WORKDIR}" && pwd -P)"
_cleanup() {
  case "${WORKDIR}" in
    */lockfile-reinstall-test.*) /bin/rm -rf "${WORKDIR}" ;;
    *) ;;
  esac
}
trap _cleanup EXIT

_tests_dir="$(CDPATH='' cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/git-env-isolation.sh
source "${_tests_dir}/lib/git-env-isolation.sh"
isolate_git_env "${WORKDIR}"

REAL_GIT="$(type -P git)"
export HOME="${WORKDIR}/home"
export GIT_CONFIG_GLOBAL="${WORKDIR}/gitconfig"
export GIT_CONFIG_SYSTEM=/dev/null
export GIT_CONFIG_NOSYSTEM=1
unset SKIP_LOCKFILE_REINSTALL
mkdir -p "${HOME}"

fail=0
_pass() { echo "  PASS: $1"; }
_fail() {
  echo "  FAIL: $1" >&2
  fail=1
}

# --- stubs -----------------------------------------------------------------

MARKER="LOCKFILE-REINSTALL-TEST-STUB"
STUBS="${WORKDIR}/stubs"
TRAPS="${WORKDIR}/trapbin"
GITBIN="${WORKDIR}/gitbin"
CTL="${WORKDIR}/ctl"
STUB_LOG="${WORKDIR}/stub.log"
# Never reset: the last case fails the run on any line here.
TRAP_LOG="${WORKDIR}/trap.log"
mkdir -p "${STUBS}" "${TRAPS}" "${GITBIN}" "${CTL}"
: >"${STUB_LOG}"

for _m in npm pnpm; do
  cat >"${STUBS}/${_m}" <<EOF
#!/bin/sh
# ${MARKER}
printf '%s %s|cwd=%s|GIT_DIR=%s\n' "${_m}" "\$*" "\$(pwd -P)" "\${GIT_DIR-<unset>}" >>"${STUB_LOG}"
if [ -f "${CTL}/${_m}-block" ]; then
  : >"${CTL}/${_m}-started"
  i=0
  while [ ! -f "${CTL}/${_m}-release" ] && [ "\$i" -lt 100 ]; do sleep 0.1; i=\$((i + 1)); done
fi
code=0
[ -f "${CTL}/${_m}-exit" ] && code=\$(cat "${CTL}/${_m}-exit")
exit "\$code"
EOF
  cat >"${TRAPS}/${_m}" <<EOF
#!/bin/sh
# ${MARKER}
echo "TRAP ${_m} \$*" >>"${TRAP_LOG}"
exit 99
EOF
done
cat >"${STUBS}/rm" <<EOF
#!/bin/sh
# ${MARKER}
# Records its arguments; deletes only paths inside this test's temp dir.
echo "rm \$*" >>"${STUB_LOG}.rm"
for a in "\$@"; do
  case "\$a" in
    -*) ;;
    "${WORKDIR}"/*) ;;
    *) echo "REFUSED rm \$a" >>"${TRAP_LOG}"; exit 97 ;;
  esac
done
exec /bin/rm "\$@"
EOF
chmod +x "${STUBS}"/* "${TRAPS}"/*
ln -s "${REAL_GIT}" "${GITBIN}/git"

export LOCKFILE_REINSTALL_NPM_BIN="${STUBS}/npm"
export LOCKFILE_REINSTALL_PNPM_BIN="${STUBS}/pnpm"
export LOCKFILE_REINSTALL_RM_BIN="${STUBS}/rm"
export PATH="${TRAPS}:${GITBIN}:/usr/bin:/bin"

# Abort the whole run, before any hook can fire, if a stub is not in place.
_guard() {
  local v val
  for v in LOCKFILE_REINSTALL_NPM_BIN LOCKFILE_REINSTALL_PNPM_BIN LOCKFILE_REINSTALL_RM_BIN; do
    val="${!v:-}"
    if [[ -z "${val}" || "${val}" != "${WORKDIR}/"* ]]; then
      echo "ABORT: ${v}='${val}' is not a stub under ${WORKDIR}" >&2
      exit 2
    fi
    if [[ -e "${val}" ]] && ! grep -q "${MARKER}" "${val}"; then
      echo "ABORT: ${v}='${val}' lacks the stub marker" >&2
      exit 2
    fi
  done
  for v in npm pnpm; do
    if [[ "$(type -P "${v}")" != "${TRAPS}/${v}" ]]; then
      echo "ABORT: ${v} on PATH is not the trap stub" >&2
      exit 2
    fi
  done
}

# --- fake dotfiles: the hooks under test, with a no-op template hook ---------

FAKE="${WORKDIR}/dotfiles"
HOOKS="${FAKE}/git/hooks"
mkdir -p "${HOOKS}" "${FAKE}/git/template/hooks"
: >"${FAKE}/install.sh"
: >"${FAKE}/git/config"
for _h in post-checkout post-merge post-rewrite lockfile-reinstall.sh; do
  cp "${SRC_HOOKS}/${_h}" "${HOOKS}/${_h}"
  chmod +x "${HOOKS}/${_h}"
done
printf '#!/usr/bin/env bash\nexit 0\n' >"${FAKE}/git/template/hooks/post-checkout"
chmod +x "${FAKE}/git/template/hooks/post-checkout"

cat >"${GIT_CONFIG_GLOBAL}" <<EOF
[user]
	name = Test
	email = test@example.invalid
[init]
	defaultBranch = main
[core]
	hooksPath = ${HOOKS}
[advice]
	detachedHead = false
[protocol "file"]
	allow = always
[pull]
	rebase = true
EOF

# --- helpers -----------------------------------------------------------------

OUT="${WORKDIR}/out"
g() {
  _guard
  "${GITBIN}/git" "$@"
}
# Run a git command, keeping its stderr (where the hook writes) in ${OUT}.
gq() {
  _guard
  "${GITBIN}/git" "$@" >/dev/null 2>"${OUT}"
}
commit_all() {
  g -C "$1" add -A >/dev/null 2>&1
  g -C "$1" commit -qm "$2" >/dev/null 2>&1
}
reset_log() {
  : >"${STUB_LOG}"
  : >"${OUT}"
  /bin/rm -f "${CTL:?}"/*
}
calls() { grep -c "^$1 " "${STUB_LOG}" 2>/dev/null || true; }
hook_lines() { grep -c '^\[lockfile-reinstall\]' "${OUT}" 2>/dev/null || true; }
expect_calls() {
  local who="$1" want="$2" label="$3" got
  got="$(calls "${who}")"
  if [[ "${got}" == "${want}" ]]; then _pass "${label}"; else _fail "${label} (${who} calls: ${got}, want ${want})"; fi
}
expect_out() {
  if grep -qF -- "$1" "${OUT}"; then _pass "$2"; else
    _fail "$2 (output lacks: $1)"
    sed 's/^/      /' "${OUT}" >&2
  fi
}
expect_rc() {
  if [[ "$1" -eq 0 ]]; then _pass "$2"; else _fail "$2 (exit $1)"; fi
}
expect_one_line() {
  local n
  n="$(hook_lines)"
  if [[ "${n}" == "1" ]]; then _pass "exactly one hook line"; else _fail "${n} hook lines, want 1"; fi
}
expect_silent() {
  if [[ ! -s "${OUT}" ]]; then _pass "$1"; else
    _fail "$1 (unexpected output)"
    sed 's/^/      /' "${OUT}" >&2
  fi
}

# An upstream with a top-level package-lock.json, and a clone with node_modules.
new_upstream() {
  local up="$1"
  g init -q "${up}"
  printf 'readme\n' >"${up}/README"
  printf '{"v":0}\n' >"${up}/package-lock.json"
  commit_all "${up}" base
}
new_clone() {
  g clone -q "$1" "$2" >/dev/null 2>&1
  mkdir -p "$2/node_modules"
}
bump() {
  printf '{"v":"%s"}\n' "$3" >"$1/$2"
  commit_all "$1" "bump $2 $3"
}

echo "Case: harness guard"
_guard
_pass "stubs are in place and npm/pnpm on PATH are traps"
echo "  INFO: hooks run under $(type -P bash) ($(bash -c 'echo "${BASH_VERSION}"'))"

UP="${WORKDIR}/up"
DOWN="${WORKDIR}/down"
new_upstream "${UP}"
new_clone "${UP}" "${DOWN}"

echo "Case: an unrelated pull is silent"
reset_log
printf 'more\n' >>"${UP}/README"
commit_all "${UP}" readme
gq -C "${DOWN}" pull -q
rc=$?
expect_rc "${rc}" "pull exits 0"
expect_calls npm 0 "no install"
expect_silent "no hook output"

echo "Case: a fast-forward pull that changes package-lock.json"
reset_log
bump "${UP}" package-lock.json 1
gq -C "${DOWN}" pull -q
expect_calls npm 1 "npm runs once"
if grep -q "^npm ci|cwd=${DOWN}|GIT_DIR=<unset>$" "${STUB_LOG}"; then
  _pass "npm ci ran at the top of the work tree, with GIT_DIR unset"
else
  _fail "npm call was: $(cat "${STUB_LOG}")"
fi
expect_out "package-lock.json changed: running npm ci" "announces the install"
expect_out "npm ci finished." "reports the result"

echo "Case: no node_modules means no install and no output"
reset_log
new_clone "${UP}" "${WORKDIR}/fresh"
/bin/rm -rf "${WORKDIR}/fresh/node_modules"
bump "${UP}" package-lock.json 2
gq -C "${WORKDIR}/fresh" pull -q
expect_calls npm 0 "no install without node_modules"
expect_silent "no hook output without node_modules"
gq -C "${DOWN}" pull -q

echo "Case: only the top-level lockfile counts"
reset_log
mkdir -p "${UP}/packages/x" "${UP}/node_modules/foo"
printf '{}\n' >"${UP}/packages/x/package-lock.json"
printf '{}\n' >"${UP}/node_modules/foo/package-lock.json"
printf '{}\n' >"${UP}/packages/x/pnpm-lock.yaml"
g -C "${UP}" add -f node_modules/foo/package-lock.json >/dev/null 2>&1
commit_all "${UP}" nested
gq -C "${DOWN}" pull -q
expect_calls npm 0 "nested lockfiles do not trigger npm"
expect_calls pnpm 0 "nested lockfiles do not trigger pnpm"
expect_silent "nested lockfile change is silent"

echo "Case: a deleted lockfile does not trigger an install"
reset_log
g -C "${UP}" rm -q package-lock.json >/dev/null 2>&1
commit_all "${UP}" "drop lock"
gq -C "${DOWN}" pull -q
expect_calls npm 0 "no install when the lockfile is gone at HEAD"
printf '{"v":3}\n' >"${UP}/package-lock.json"
commit_all "${UP}" "restore lock"
gq -C "${DOWN}" pull -q

echo "Case: branch switches"
reset_log
# HEAD~2 is the "nested" commit: package-lock.json {"v":2}; main has v3.
g -C "${DOWN}" branch older HEAD~2
gq -C "${DOWN}" checkout -q older
expect_calls npm 1 "switching to a branch with another lockfile runs npm ci"
reset_log
gq -C "${DOWN}" checkout -q -b older2
expect_calls npm 0 "checkout -b (same commit) does nothing"
printf 'junk\n' >>"${DOWN}/README"
gq -C "${DOWN}" checkout -- README
expect_calls npm 0 "a file checkout (\$3 == 0) does nothing"
expect_silent "file checkout is silent"

echo "Case: SKIP_LOCKFILE_REINSTALL skips with one line"
reset_log
_guard
SKIP_LOCKFILE_REINSTALL=1 "${GITBIN}/git" -C "${DOWN}" checkout -q main >/dev/null 2>"${OUT}"
expect_calls npm 0 "no install when skipped"
expect_out "SKIP_LOCKFILE_REINSTALL is set" "says it skipped"
expect_one_line

echo "Case: missing package manager"
reset_log
_saved_npm="${LOCKFILE_REINSTALL_NPM_BIN}"
export LOCKFILE_REINSTALL_NPM_BIN="${STUBS}/absent-npm"
gq -C "${DOWN}" checkout -q older
rc=$?
export LOCKFILE_REINSTALL_NPM_BIN="${_saved_npm}"
expect_rc "${rc}" "checkout exits 0"
expect_out "npm is not on this PATH" "names the missing manager"
expect_one_line
expect_calls npm 0 "nothing ran"

echo "Case: install failure is loud and does not fail git"
reset_log
echo 3 >"${CTL}/npm-exit"
gq -C "${DOWN}" checkout -q main
rc=$?
expect_rc "${rc}" "checkout still exits 0"
expect_out "npm ci FAILED (exit 3)" "reports the failure"
expect_out "npm ci deletes node_modules before it installs" "says node_modules may be gone"
expect_out "Re-run it: cd '${DOWN}' && npm ci" "gives the command to re-run"
reset_log
echo 3 >"${CTL}/npm-exit"
bump "${UP}" package-lock.json 4
gq -C "${DOWN}" pull -q
rc=$?
expect_rc "${rc}" "pull still exits 0"
expect_out "FAILED (exit 3)" "post-merge reports the failure"

echo "Case: pull --rebase with local commits installs once, at the end"
reset_log
printf 'local\n' >"${DOWN}/local.txt"
commit_all "${DOWN}" local1
printf 'local2\n' >>"${DOWN}/local.txt"
commit_all "${DOWN}" local2
bump "${UP}" package-lock.json 5
gq -C "${DOWN}" pull -q
expect_calls npm 1 "one npm ci for the whole rebase"

echo "Case: a fast-forward rebase (no post-rewrite) installs once"
reset_log
g -C "${DOWN}" checkout -q -b behind HEAD~3 >/dev/null 2>&1
reset_log
gq -C "${DOWN}" rebase -q main
expect_calls npm 1 "one npm ci"

echo "Case: rebase that stops on a conflict installs once, after --continue"
reset_log
g -C "${DOWN}" checkout -q -b conflict main~3 >/dev/null 2>&1
printf 'mine\n' >"${DOWN}/local.txt"
commit_all "${DOWN}" mine
reset_log
gq -C "${DOWN}" rebase -q main
expect_calls npm 0 "nothing while the rebase is stopped"
printf 'resolved\n' >"${DOWN}/local.txt"
g -C "${DOWN}" add local.txt
_guard
GIT_EDITOR=: "${GITBIN}/git" -C "${DOWN}" rebase --continue >/dev/null 2>"${OUT}"
expect_calls npm 1 "one npm ci after --continue"

echo "Case: rebase --abort"
reset_log
g -C "${DOWN}" checkout -q -b conflict2 main~3 >/dev/null 2>&1
printf 'mine2\n' >"${DOWN}/local.txt"
commit_all "${DOWN}" mine2
reset_log
gq -C "${DOWN}" rebase -q main
gq -C "${DOWN}" rebase --abort
expect_calls npm 0 "an aborted rebase installs nothing"

echo "Case: apply-backend rebase installs once"
reset_log
g -C "${DOWN}" checkout -q -b apply main~3 >/dev/null 2>&1
printf 'a\n' >"${DOWN}/apply.txt"
commit_all "${DOWN}" apply
reset_log
gq -C "${DOWN}" rebase -q --apply main
expect_calls npm 1 "one npm ci"
reset_log
g -C "${DOWN}" checkout -q -b apply-ff main~3 >/dev/null 2>&1
reset_log
gq -C "${DOWN}" rebase -q --apply main
expect_calls npm 1 "a fast-forward apply rebase (no post-rewrite) installs once"

echo "Case: bisect never installs, and says why"
reset_log
g -C "${DOWN}" checkout -q main >/dev/null 2>&1
reset_log
_guard
"${GITBIN}/git" -C "${DOWN}" bisect start main main~6 >/dev/null 2>"${OUT}"
"${GITBIN}/git" -C "${DOWN}" bisect good >/dev/null 2>>"${OUT}"
"${GITBIN}/git" -C "${DOWN}" bisect reset >/dev/null 2>>"${OUT}"
expect_calls npm 0 "no install during bisect"
expect_out "bisect in progress" "prints the bisect notice"

echo "Case: squash merge compares the staged lockfile with HEAD"
reset_log
g -C "${DOWN}" checkout -q -b squash main~3 >/dev/null 2>&1
reset_log
_guard
"${GITBIN}/git" -C "${DOWN}" merge -q --squash main >/dev/null 2>"${OUT}"
expect_calls npm 1 "one npm ci for a squash merge that changes the lockfile"
g -C "${DOWN}" reset -q --hard >/dev/null 2>&1
g -C "${DOWN}" checkout -q main >/dev/null 2>&1

echo "Case: amend is ignored"
reset_log
gq -C "${DOWN}" commit -q --amend --allow-empty -m amended
expect_calls npm 0 "no install"
expect_silent "amend is silent"

echo "Case: missing or stale ORIG_HEAD"
reset_log
g -C "${DOWN}" update-ref -d ORIG_HEAD
_guard
(cd "${DOWN}" && "${HOOKS}/post-merge" 0) >/dev/null 2>"${OUT}"
rc=$?
expect_rc "${rc}" "post-merge exits 0 without ORIG_HEAD"
expect_out "ORIG_HEAD is missing" "says ORIG_HEAD is missing"
expect_calls npm 0 "no install without ORIG_HEAD"
reset_log
_orphan="$(printf 'x\n' | g -C "${DOWN}" commit-tree "$(g -C "${DOWN}" mktree </dev/null)")"
g -C "${DOWN}" update-ref ORIG_HEAD "${_orphan}"
_guard
(cd "${DOWN}" && "${HOOKS}/post-merge" 0) >/dev/null 2>"${OUT}"
expect_out "stale" "refuses a stale ORIG_HEAD"
expect_calls npm 0 "no install against a stale ORIG_HEAD"

echo "Case: pnpm"
reset_log
PUP="${WORKDIR}/pup"
g init -q "${PUP}"
printf 'lockfileVersion: 0\n' >"${PUP}/pnpm-lock.yaml"
commit_all "${PUP}" base
new_clone "${PUP}" "${WORKDIR}/pdown"
bump "${PUP}" pnpm-lock.yaml 1
reset_log
gq -C "${WORKDIR}/pdown" pull -q
expect_calls pnpm 1 "pnpm runs once"
if grep -q "^pnpm install --frozen-lockfile|" "${STUB_LOG}"; then _pass "pnpm install --frozen-lockfile"; else _fail "pnpm call: $(cat "${STUB_LOG}")"; fi
expect_calls npm 0 "npm does not run"
expect_out "pnpm-lock.yaml changed: running pnpm install --frozen-lockfile" "announces pnpm"

echo "Case: both lockfiles"
BUP="${WORKDIR}/bup"
BDOWN="${WORKDIR}/bdown"
g init -q "${BUP}"
printf '{}\n' >"${BUP}/package-lock.json"
printf 'lockfileVersion: 0\n' >"${BUP}/pnpm-lock.yaml"
printf '{\n  "name": "x"\n}\n' >"${BUP}/package.json"
commit_all "${BUP}" base
new_clone "${BUP}" "${BDOWN}"
reset_log
printf '{"a":1}\n' >"${BUP}/package-lock.json"
printf 'lockfileVersion: 1\n' >"${BUP}/pnpm-lock.yaml"
commit_all "${BUP}" both
gq -C "${BDOWN}" pull -q
expect_calls npm 0 "both changed, no packageManager: no npm"
expect_calls pnpm 0 "both changed, no packageManager: no pnpm"
expect_out "both changed" "says why it did nothing"
reset_log
printf '{"a":2}\n' >"${BUP}/package-lock.json"
commit_all "${BUP}" npm-only
gq -C "${BDOWN}" pull -q
expect_calls npm 1 "only package-lock.json changed: npm"
expect_calls pnpm 0 "only package-lock.json changed: no pnpm"
reset_log
printf '{\n  "name": "x",\n  "packageManager": "pnpm@9.0.0"\n}\n' >"${BUP}/package.json"
printf '{"a":3}\n' >"${BUP}/package-lock.json"
printf 'lockfileVersion: 3\n' >"${BUP}/pnpm-lock.yaml"
commit_all "${BUP}" pm-pnpm
gq -C "${BDOWN}" pull -q
expect_calls pnpm 1 "packageManager pnpm: pnpm"
expect_calls npm 0 "packageManager pnpm: no npm"
reset_log
printf '{"a":4}\n' >"${BUP}/package-lock.json"
commit_all "${BUP}" stray-npm
gq -C "${BDOWN}" pull -q
expect_calls npm 0 "packageManager pnpm: a stray package-lock.json change is ignored"
reset_log
printf '{\n  "packageManager": "yarn@4.0.0"\n}\n' >"${BUP}/package.json"
printf '{"a":5}\n' >"${BUP}/package-lock.json"
commit_all "${BUP}" pm-yarn
gq -C "${BDOWN}" pull -q
expect_calls npm 0 "packageManager yarn: not covered, no npm"
expect_silent "packageManager yarn: silent"

echo "Case: linked worktree"
reset_log
gq -C "${DOWN}" worktree add -q "${WORKDIR}/wt" main~3
expect_calls npm 0 "worktree add installs nothing"
expect_silent "worktree add is silent"
mkdir -p "${WORKDIR}/wt/node_modules"
g -C "${WORKDIR}/wt" checkout -q -b wtb >/dev/null 2>&1
reset_log
gq -C "${WORKDIR}/wt" merge -q --ff-only main
expect_calls npm 1 "a merge in the worktree runs npm ci once"
if grep -q "^npm ci|cwd=${WORKDIR}/wt|GIT_DIR=<unset>$" "${STUB_LOG}"; then
  _pass "npm ci ran in the linked worktree, with GIT_DIR unset"
else
  _fail "npm call was: $(cat "${STUB_LOG}")"
fi

echo "Case: submodule"
SUPER="${WORKDIR}/super"
g init -q "${SUPER}"
printf 's\n' >"${SUPER}/s"
commit_all "${SUPER}" base
g -C "${SUPER}" submodule add -q "${UP}" sub >/dev/null 2>&1
commit_all "${SUPER}" sub
mkdir -p "${SUPER}/sub/node_modules"
bump "${UP}" package-lock.json 6
reset_log
gq -C "${SUPER}/sub" pull -q
expect_calls npm 1 "a pull inside the submodule runs npm ci once"
if grep -q "^npm ci|cwd=${SUPER}/sub|" "${STUB_LOG}"; then _pass "npm ci ran at the submodule top"; else _fail "npm call was: $(cat "${STUB_LOG}")"; fi
gq -C "${DOWN}" pull -q

LOCK="$(g -C "${DOWN}" rev-parse --absolute-git-dir)/lockfile-reinstall.lock"

echo "Case: a held lock skips with one line"
reset_log
ln -s "$$" "${LOCK}"
gq -C "${DOWN}" checkout -q older
expect_calls npm 0 "no second install"
expect_out "another reinstall is running" "says why"
if [[ -L "${LOCK}" ]]; then _pass "the other holder's lock is left alone"; else _fail "lock was removed"; fi
/bin/rm -f "${LOCK}"

echo "Case: a lock whose pid is gone is taken over"
reset_log
sleep 0 &
_dead=$!
wait "${_dead}" 2>/dev/null
ln -s "${_dead}" "${LOCK}"
gq -C "${DOWN}" checkout -q main
expect_calls npm 1 "installs after taking the stale lock"
if [[ ! -L "${LOCK}" ]]; then _pass "lock released afterwards"; else _fail "lock left behind"; fi
if grep -q "^rm -f ${LOCK}$" "${STUB_LOG}.rm" && [[ ! -s "${TRAP_LOG}" ]]; then
  _pass "the lock was removed through the rm stub, inside the temp dir"
else
  _fail "rm stub log: $(cat "${STUB_LOG}.rm" 2>/dev/null)"
fi
if [[ ! -e "${LOCK}.takeover" && ! -L "${LOCK}.takeover" ]]; then _pass "takeover guard removed afterwards"; else _fail "takeover guard left behind"; fi

echo "Case: a stale lock with a takeover guard already present is left alone"
reset_log
_guard
ln -s "${_dead}" "${LOCK}"
ln -s "${_dead}" "${LOCK}.takeover"
gq -C "${DOWN}" checkout -q older
expect_calls npm 0 "no install while another hook holds the takeover guard"
expect_out "clearing a stale lock" "says why"
if [[ -L "${LOCK}" && -L "${LOCK}.takeover" ]]; then _pass "stale lock and guard both left in place"; else _fail "lock or guard was removed"; fi
/bin/rm -f "${LOCK}" "${LOCK}.takeover"
gq -C "${DOWN}" checkout -q main

echo "Case: an old lock is taken over even if its pid is alive"
reset_log
ln -s "$$" "${LOCK}"
touch -h -t 202001010000 "${LOCK}"
gq -C "${DOWN}" checkout -q older
expect_calls npm 1 "installs after taking the old lock"

echo "Case: two operations at once run one install"
reset_log
: >"${CTL}/npm-block"
_guard
(cd "${DOWN}" && "${BASH}" "${HOOKS}/lockfile-reinstall.sh" post-checkout \
  "$(g rev-parse older)" "$(g rev-parse main)" 1) >/dev/null 2>"${WORKDIR}/first.out" &
_first=$!
for _i in $(seq 1 100); do
  [[ -f "${CTL}/npm-started" ]] && break
  sleep 0.1
done
(cd "${DOWN}" && "${BASH}" "${HOOKS}/lockfile-reinstall.sh" post-checkout \
  "$(g rev-parse older)" "$(g rev-parse main)" 1) >/dev/null 2>"${OUT}"
: >"${CTL}/npm-release"
wait "${_first}"
expect_calls npm 1 "exactly one install"
expect_out "another reinstall is running" "the second one says why"

echo "Case: nothing reached a real package manager or delete"
if [[ -s "${TRAP_LOG}" ]]; then _fail "a trap fired: $(cat "${TRAP_LOG}")"; else _pass "no trap fired"; fi

if [[ "${fail}" -eq 0 ]]; then
  echo "ALL PASS"
fi
exit "${fail}"
