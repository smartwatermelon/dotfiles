#!/usr/bin/env bash
# Reinstall node_modules when a pull, merge, rebase or branch switch changes the top lockfile. Details: git/README.md (#520).
set -uo pipefail

NPM_BIN="${LOCKFILE_REINSTALL_NPM_BIN:-npm}"
PNPM_BIN="${LOCKFILE_REINSTALL_PNPM_BIN:-pnpm}"
RM_BIN="${LOCKFILE_REINSTALL_RM_BIN:-rm}"

# A lock older than this is stale whatever its pid says (minutes).
LOCK_MAX_AGE_MIN=60

NPM_LOCK="package-lock.json"
PNPM_LOCK="pnpm-lock.yaml"
NULL_SHA_RE='^0+$'

_say() {
  printf '[lockfile-reinstall] %s\n' "$*" >&2
}

mode="${1:-}"
shift || true

TOP=""
GIT_DIR_ABS=""
LOCK_PATH=""
LOCK_OWNED=0
TAKEOVER_PATH=""
TAKEOVER_OWNED=0

# --- fast path -----------------------------------------------------------

# True when this work tree has node_modules and a lockfile. Resolve TOP via git: $PWD/.git is wrong in worktrees.
_has_node_project() {
  TOP="$(git rev-parse --show-toplevel 2>/dev/null)" || return 1
  [[ -n "${TOP}" && -d "${TOP}/node_modules" ]] || return 1
  [[ -f "${TOP}/${NPM_LOCK}" || -f "${TOP}/${PNPM_LOCK}" ]] || return 1
  GIT_DIR_ABS="$(git rev-parse --absolute-git-dir 2>/dev/null)" || return 1
  return 0
}

# --- what changed --------------------------------------------------------

# True when <file> differs between <a> and <b>; the pathspec is top-anchored and literal, so nested copies never match.
_changed_between() {
  local a="$1" b="$2" file="$3" rc=0
  git -C "${TOP}" diff --quiet "${a}" "${b}" -- ":(top,literal)${file}" >/dev/null 2>&1 || rc=$?
  [[ "${rc}" -eq 1 ]]
}

# Exit 0 when the staged <file> differs from HEAD (a squash merge stages the
# result and leaves HEAD alone).
_changed_staged() {
  local file="$1" rc=0
  git -C "${TOP}" diff --cached --quiet HEAD -- ":(top,literal)${file}" >/dev/null 2>&1 || rc=$?
  [[ "${rc}" -eq 1 ]]
}

# Print the manager named by package.json "packageManager" (npm, pnpm,
# yarn, ...), or nothing. Read with sed: node may not be on PATH.
_declared_manager() {
  [[ -f "${TOP}/package.json" ]] || return 0
  sed -n 's/.*"packageManager"[[:space:]]*:[[:space:]]*"\([A-Za-z0-9_-]*\)@.*/\1/p' \
    "${TOP}/package.json" 2>/dev/null | head -n 1
}

# Pick "npm" or "pnpm": packageManager wins; else the changed lockfile; if both changed with none declared, skip.
_pick_manager() {
  local npm_changed="$1" pnpm_changed="$2" declared
  [[ -f "${TOP}/${NPM_LOCK}" ]] || npm_changed=0
  [[ -f "${TOP}/${PNPM_LOCK}" ]] || pnpm_changed=0
  declared="$(_declared_manager)"
  case "${declared}" in
    npm)
      [[ "${npm_changed}" -eq 1 ]] && echo npm
      return 0
      ;;
    pnpm)
      [[ "${pnpm_changed}" -eq 1 ]] && echo pnpm
      return 0
      ;;
    "") ;;
    *) return 0 ;;
  esac
  if [[ "${npm_changed}" -eq 1 && "${pnpm_changed}" -eq 1 ]]; then
    _say "${NPM_LOCK} and ${PNPM_LOCK} both changed and package.json names no packageManager; not reinstalling."
    _say "Run the right one yourself: npm ci, or pnpm install --frozen-lockfile."
    return 0
  fi
  [[ "${npm_changed}" -eq 1 ]] && echo npm
  [[ "${pnpm_changed}" -eq 1 ]] && echo pnpm
  return 0
}

# Print the manager to run for a change between commits <a> and <b>.
_manager_for_range() {
  local a="$1" b="$2" n=0 p=0
  _changed_between "${a}" "${b}" "${NPM_LOCK}" && n=1
  _changed_between "${a}" "${b}" "${PNPM_LOCK}" && p=1
  [[ "${n}" -eq 0 && "${p}" -eq 0 ]] && return 0
  _pick_manager "${n}" "${p}"
}

_manager_for_staged() {
  local n=0 p=0
  _changed_staged "${NPM_LOCK}" && n=1
  _changed_staged "${PNPM_LOCK}" && p=1
  [[ "${n}" -eq 0 && "${p}" -eq 0 ]] && return 0
  _pick_manager "${n}" "${p}"
}

_lockfile_of() {
  if [[ "$1" == pnpm ]]; then echo "${PNPM_LOCK}"; else echo "${NPM_LOCK}"; fi
}

_command_of() {
  if [[ "$1" == pnpm ]]; then echo "pnpm install --frozen-lockfile"; else echo "npm ci"; fi
}

# --- lock ----------------------------------------------------------------

# Lock: a symlink to the owner pid (atomic ln -s). Held means skip, never wait. Stale: pid gone, or older than LOCK_MAX_AGE_MIN.
_lock_is_stale() {
  local pid err old
  pid="$(readlink "${LOCK_PATH}" 2>/dev/null)" || return 1
  old="$(find "${LOCK_PATH}" -maxdepth 0 -mmin "+${LOCK_MAX_AGE_MIN}" 2>/dev/null)" || old=""
  [[ -n "${old}" ]] && return 0
  [[ "${pid}" =~ ^[0-9]+$ ]] || return 0
  err="$(LC_ALL=C kill -0 "${pid}" 2>&1)" && return 1
  [[ "${err}" == *"No such process"* ]]
}

_release_lock() {
  local holder
  _release_takeover
  [[ "${LOCK_OWNED}" -eq 1 ]] || return 0
  holder="$(readlink "${LOCK_PATH}" 2>/dev/null)" || holder=""
  if [[ "${holder}" == "$$" ]]; then
    "${RM_BIN}" -f "${LOCK_PATH}" 2>/dev/null || true
  fi
  LOCK_OWNED=0
}

_release_takeover() {
  local holder
  [[ "${TAKEOVER_OWNED}" -eq 1 ]] || return 0
  holder="$(readlink "${TAKEOVER_PATH}" 2>/dev/null)" || holder=""
  if [[ "${holder}" == "$$" ]]; then
    "${RM_BIN}" -f "${TAKEOVER_PATH}" 2>/dev/null || true
  fi
  TAKEOVER_OWNED=0
}

_take_lock() {
  LOCK_PATH="${GIT_DIR_ABS}/lockfile-reinstall.lock"
  if ln -s "$$" "${LOCK_PATH}" 2>/dev/null; then
    LOCK_OWNED=1
    return 0
  fi
  if [[ ! -L "${LOCK_PATH}" ]]; then
    _say "cannot create ${LOCK_PATH}; not reinstalling."
    return 1
  fi
  if _lock_is_stale; then
    # Only one process may remove a stale lock, or it could delete a fresh lock that another hook just took.
    TAKEOVER_PATH="${LOCK_PATH}.takeover"
    if ! ln -s "$$" "${TAKEOVER_PATH}" 2>/dev/null; then
      _say "another hook is clearing a stale lock (${TAKEOVER_PATH}); not reinstalling. If this repeats, remove that file and rerun."
      return 1
    fi
    TAKEOVER_OWNED=1
    if _lock_is_stale; then
      "${RM_BIN}" -f "${LOCK_PATH}" 2>/dev/null || true
      if ln -s "$$" "${LOCK_PATH}" 2>/dev/null; then
        LOCK_OWNED=1
      fi
    fi
    _release_takeover
    [[ "${LOCK_OWNED}" -eq 1 ]] && return 0
  fi
  local holder
  holder="$(readlink "${LOCK_PATH}" 2>/dev/null)" || holder="?"
  _say "another reinstall is running in this work tree (lock ${LOCK_PATH}, pid ${holder}); not starting a second."
  return 1
}

trap '_release_lock' EXIT

# --- install -------------------------------------------------------------

_run_install() {
  local manager="$1" bin cmd lockfile rc=0
  lockfile="$(_lockfile_of "${manager}")"
  cmd="$(_command_of "${manager}")"
  if [[ "${manager}" == pnpm ]]; then bin="${PNPM_BIN}"; else bin="${NPM_BIN}"; fi

  if [[ -n "${SKIP_LOCKFILE_REINSTALL:-}" && "${SKIP_LOCKFILE_REINSTALL}" != "0" ]]; then
    _say "SKIP_LOCKFILE_REINSTALL is set: ${lockfile} changed, node_modules not reinstalled. Run '${cmd}' when ready."
    return 0
  fi

  if ! command -v "${bin}" >/dev/null 2>&1; then
    _say "${lockfile} changed, but ${manager} is not on this PATH; node_modules not reinstalled. Run '${cmd}' in ${TOP}."
    return 0
  fi

  _take_lock || return 0

  _say "${lockfile} changed: running ${cmd}"
  # Unset git's exported env so a git dependency or prepare script cannot act on this repo. Stdout goes to stderr.
  (
    # Word splitting is wanted: one variable name per line.
    for v in $(git rev-parse --local-env-vars 2>/dev/null) GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE; do
      unset "${v}"
    done
    cd "${TOP}" || exit 1
    if [[ "${manager}" == pnpm ]]; then
      "${bin}" install --frozen-lockfile </dev/null 1>&2
    else
      "${bin}" ci </dev/null 1>&2
    fi
  ) || rc=$?

  if [[ "${rc}" -eq 0 ]]; then
    _say "${cmd} finished."
  else
    _say "!!! ${cmd} FAILED (exit ${rc}) in ${TOP}"
    if [[ "${manager}" == npm ]]; then
      _say "!!! npm ci deletes node_modules before it installs, so node_modules is now missing or incomplete."
    else
      _say "!!! node_modules may be incomplete."
    fi
    _say "!!! Re-run it: cd '${TOP}' && ${cmd}"
  fi
  _release_lock
  return 0
}

# --- per-hook entry points -----------------------------------------------

_rebase_has_replay() {
  local todo="${GIT_DIR_ABS}/rebase-merge/git-rebase-todo"
  [[ -f "${todo}" ]] || return 1
  grep -Eq '^[[:space:]]*(pick|p|reword|r|edit|e|squash|s|fixup|f|merge|m)[[:space:]]' "${todo}"
}

_apply_rebase_start() {
  local subject
  subject="$(git reflog -1 --format=%gs HEAD 2>/dev/null)" || return 1
  [[ "${subject}" == *" (start): checkout "* ]]
}

_on_post_checkout() {
  local prev="${1:-}" new="${2:-}" flag="${3:-}" manager lockfile cmd
  [[ "${flag}" == "1" ]] || return 0
  [[ -n "${prev}" && -n "${new}" && "${prev}" != "${new}" ]] || return 0
  # Null prev: clone, init or `git worktree add`. Nothing was installed for
  # the old state, so there is nothing to bring up to date.
  [[ "${prev}" =~ ${NULL_SHA_RE} ]] && return 0
  _has_node_project || return 0

  if [[ -f "${GIT_DIR_ABS}/BISECT_LOG" || -f "${GIT_DIR_ABS}/BISECT_START" ]]; then
    manager="$(_manager_for_range "${prev}" "${new}")"
    if [[ -n "${manager}" ]]; then
      lockfile="$(_lockfile_of "${manager}")"
      cmd="$(_command_of "${manager}")"
      _say "bisect in progress: ${lockfile} differs between these commits; node_modules not reinstalled. Run '${cmd}' if this step needs it."
    fi
    return 0
  fi
  if [[ -d "${GIT_DIR_ABS}/rebase-apply" ]]; then
    return 0
  fi
  if [[ -d "${GIT_DIR_ABS}/rebase-merge" ]] && _rebase_has_replay; then
    # post-rewrite installs once the rebase finishes.
    return 0
  fi
  # The apply backend fires before any state dir; only the reflog "(start)" entry tells it from a switch. It replays unless fast-forward.
  if _apply_rebase_start && ! git merge-base --is-ancestor "${prev}" "${new}" >/dev/null 2>&1; then
    return 0
  fi

  manager="$(_manager_for_range "${prev}" "${new}")"
  [[ -n "${manager}" ]] || return 0
  _run_install "${manager}"
}

_on_post_merge() {
  local squash="${1:-0}" orig head manager
  _has_node_project || return 0
  # A merge inside a rebase (rebase --rebase-merges) is covered by post-rewrite.
  [[ -d "${GIT_DIR_ABS}/rebase-merge" || -d "${GIT_DIR_ABS}/rebase-apply" ]] && return 0

  if [[ "${squash}" == "1" ]]; then
    # The squashed result is staged and HEAD has not moved, so compare the
    # index with HEAD: the work tree now holds the merged lockfile.
    manager="$(_manager_for_staged)"
    [[ -n "${manager}" ]] || return 0
    _run_install "${manager}"
    return 0
  fi

  head="$(git rev-parse -q --verify 'HEAD^{commit}' 2>/dev/null)" || return 0
  if ! orig="$(git rev-parse -q --verify 'ORIG_HEAD^{commit}' 2>/dev/null)"; then
    _say "ORIG_HEAD is missing, so it is unknown whether the lockfile changed. If it did, reinstall node_modules yourself."
    return 0
  fi
  # git merge sets ORIG_HEAD to the pre-merge tip, which is always an
  # ancestor of the result. Anything else is stale: do not compare.
  [[ "${orig}" == "${head}" ]] && return 0
  if ! git merge-base --is-ancestor "${orig}" "${head}" >/dev/null 2>&1; then
    _say "ORIG_HEAD is not an ancestor of HEAD (stale), so it is unknown whether the lockfile changed. If it did, reinstall node_modules yourself."
    return 0
  fi
  manager="$(_manager_for_range "${orig}" "${head}")"
  [[ -n "${manager}" ]] || return 0
  _run_install "${manager}"
}

_on_post_rewrite() {
  local kind="${1:-}" orig="" tip manager
  [[ "${kind}" == "rebase" ]] || return 0
  _has_node_project || return 0
  tip="$(git rev-parse -q --verify 'HEAD^{commit}' 2>/dev/null)" || return 0

  # Merge backend keeps the pre-rebase tip in rebase-merge/orig-head; the apply backend only sets ORIG_HEAD.
  if [[ -f "${GIT_DIR_ABS}/rebase-merge/orig-head" ]]; then
    local recorded=""
    read -r recorded <"${GIT_DIR_ABS}/rebase-merge/orig-head" || true
    orig="$(git rev-parse -q --verify "${recorded}^{commit}" 2>/dev/null)" || orig=""
  elif [[ -d "${GIT_DIR_ABS}/rebase-apply" ]]; then
    orig="$(git rev-parse -q --verify 'ORIG_HEAD^{commit}' 2>/dev/null)" || orig=""
  fi
  if [[ -z "${orig}" ]]; then
    _say "cannot find the pre-rebase commit, so it is unknown whether the lockfile changed. If it did, reinstall node_modules yourself."
    return 0
  fi
  [[ "${orig}" == "${tip}" ]] && return 0
  manager="$(_manager_for_range "${orig}" "${tip}")"
  [[ -n "${manager}" ]] || return 0
  _run_install "${manager}"
}

case "${mode}" in
  post-checkout) _on_post_checkout "$@" ;;
  post-merge) _on_post_merge "$@" ;;
  post-rewrite) _on_post_rewrite "$@" ;;
  *) ;;
esac
exit 0
