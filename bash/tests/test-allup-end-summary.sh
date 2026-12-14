#!/usr/bin/env bash
# Tests allup's end summary (dotfiles#379). Stub walkers, temp HOME, no git.
set -euo pipefail
unset CDPATH

REPO_ROOT="$(CDPATH='' cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
fail=0

WORKDIR="$(mktemp -d "${TMPDIR:-/tmp}/allup-end-summary-test.XXXXXX")"
trap 'rm -rf "${WORKDIR}"' EXIT

FUNCS=(allup _allup_run _allup_pull_step _allup_note_unrun _allup_print_summary
  _updates_noninteractive _dotfiles_dir)
_fn_src="$(bash --norc --noprofile -c '
  source "$1" >/dev/null 2>&1 || exit 1
  shift
  declare -f "$@"
  declare -p _ALLUP_WALK_SUMMARY_MARKER
' _ "${REPO_ROOT}/bash/functions.sh" "${FUNCS[@]}")"
for fn in "${FUNCS[@]}"; do
  if [[ "${_fn_src}" != *"${fn} ()"* ]]; then
    echo "FAIL: could not extract ${fn} from functions.sh" >&2
    exit 1
  fi
done
eval "${_fn_src}"

# Stubs for allup's other calls.
cat >"${WORKDIR}/stubs.sh" <<'STUBS'
_notif() { echo "notif: $1"; }
_updates_state_entrypoint() { return 1; }
_allup_check_scripts() { return 0; }
_allup_versions() { echo "versions table"; }
updates() { echo "updates $*" >>"${CALLS}"; echo "updates output"; }
STUBS
#shellcheck source=/dev/null
source "${WORKDIR}/stubs.sh"

FAKE_HOME="${WORKDIR}/home"
mkdir -p "${FAKE_HOME}/Developer/dotfiles" "${FAKE_HOME}/Developer/claude-config"
for repo in dotfiles claude-config; do
  cat >"${FAKE_HOME}/Developer/${repo}/install.sh" <<INSTALL
#!/usr/bin/env bash
echo "install ${repo} \$*" >>"\${CALLS}"
INSTALL
  chmod +x "${FAKE_HOME}/Developer/${repo}/install.sh"
done
: >"${FAKE_HOME}/.bash_profile"

# Walker stub. PLAN_<name> lists one outcome per call: ok, fail, dirty, crash
# (exit 2, no summary), nosummary (exit 0, no summary marker).
BIN="${WORKDIR}/bin"
mkdir -p "${BIN}"
cat >"${BIN}/walker-stub" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
name="$(basename "$0")"
echo "${name}" >>"${CALLS}"
n="$(grep -cx "${name}" "${CALLS}")"
plan_var="PLAN_${name//-/_}"
read -r -a plan <<<"${!plan_var:-ok}"
outcome="${plan[n - 1]:-ok}"
C=$'\033[0;36m' G=$'\033[0;32m' Y=$'\033[0;33m' R=$'\033[0;31m' Z=$'\033[0m'
echo ""
echo "${C}━━━ goodrepo ━━━${Z}"
echo "  ${G}✓ up to date${Z}"
case "${outcome}" in
  ok)
    echo ""
    echo "${C}━━━ Summary ━━━${Z}"
    echo "  Total: 2  Pulled: 2  Skipped: 0  Failed: 0"
    ;;
  dirty)
    echo ""
    echo "${C}━━━ Summary ━━━${Z}"
    echo "  Total: 2  Pulled: 1  Skipped: 1  Failed: 0"
    echo ""
    echo "  ${Y}Skipped (dirty):${Z}"
    echo "    - dirtyrepo"
    ;;
  fail)
    echo "${C}━━━ badrepo ━━━${Z}"
    echo "  ${R}✗ pull failed${Z}"
    echo ""
    echo "${C}━━━ Summary ━━━${Z}"
    echo "  Total: 2  Pulled: 1  Skipped: 0  Failed: 1"
    echo ""
    echo "  ${R}Failed:${Z}"
    echo "    - badrepo"
    exit 1
    ;;
  crash)
    echo "Unknown argument: --bogus" >&2
    exit 2
    ;;
  nosummary)
    for i in 1 2 3 4 5 6 7 8 9 10 11 12; do echo "line ${i}"; done
    ;;
  *) exit 99 ;;
esac
STUB
chmod +x "${BIN}/walker-stub"
ln -s "${BIN}/walker-stub" "${BIN}/my-repos"
ln -s "${BIN}/walker-stub" "${BIN}/beacon-repos"

check() {
  if [[ "$2" == "$3" ]]; then
    echo "  PASS: $1"
  else
    echo "  FAIL: $1 — expected [$2], got [$3]"
    fail=1
  fi
}
check_contains() {
  if [[ "$3" == *"$2"* ]]; then
    echo "  PASS: $1"
  else
    echo "  FAIL: $1 — [$2] not in output:"
    sed 's/^/        /' <<<"$3"
    fail=1
  fi
}
check_absent() {
  if [[ "$3" != *"$2"* ]]; then
    echo "  PASS: $1"
  else
    echo "  FAIL: $1 — [$2] found in output"
    fail=1
  fi
}
# The part of the output after the "allup summary" heading.
tail_of() { sed -n '/^allup summary$/,$p' <<<"${out}" || true; }

leftover_before="$(find "${TMPDIR:-/tmp}" -maxdepth 1 -name 'allup.*' 2>/dev/null | wc -l)"
case_no=0
run_allup() {
  local input="$1"
  shift
  case_no=$((case_no + 1))
  CALLS="${WORKDIR}/calls.${case_no}"
  : >"${CALLS}"
  export CALLS
  rc=0
  # An interactive shell has neither errexit nor pipefail; test it that way.
  out="$(
    set +e +o pipefail
    HOME="${FAKE_HOME}" PATH="${BIN}:${PATH}" allup "$@" 2>&1 <<<"${input}"
  )" || rc=$?
}
export UPDATES_NONINTERACTIVE=0 PLAN_my_repos="ok" PLAN_beacon_repos="ok"

echo "Case: all current, summary is the last thing printed"
run_allup ""
check "status" "0" "${rc}"
check_contains "heading" "allup summary" "${out}"
check_contains "my-repos block" "  my-repos:" "${out}"
check_contains "walker summary copied" "Total: 2  Pulled: 2  Skipped: 0  Failed: 0" "$(tail_of)"
check_contains "per-repo lines kept" "goodrepo" "${out}"
check_absent "updates output comes before the summary" "updates output" "$(tail_of)"
leftover="$(find "${TMPDIR:-/tmp}" -maxdepth 1 -name 'allup.*' 2>/dev/null | wc -l)"
check "no allup temp dir left behind" "${leftover_before}" "${leftover}"

echo "Case: a dirty repo is listed"
export PLAN_my_repos="dirty"
run_allup ""
check "status" "0" "${rc}"
check_contains "dirty list" "- dirtyrepo" "$(tail_of)"

echo "Case: pull failed, then q: summary prints, beacon-repos not run"
export PLAN_my_repos="fail"
run_allup "q"
check "status" "1" "${rc}"
check_contains "failed repo" "- badrepo" "$(tail_of)"
check_contains "exit code" "my-repos exited 1" "$(tail_of)"
check_contains "beacon not run" "not run: you chose to quit" "$(tail_of)"

echo "Case: pull failed, s: beacon-repos not run, skipped by choice"
run_allup "s"
check "status" "0" "${rc}"
check_contains "beacon not run" "not run: skipped by choice" "$(tail_of)"
check_contains "failed repo" "- badrepo" "$(tail_of)"

echo "Case: pull failed, Enter retries and succeeds: the retry replaces the block"
export PLAN_my_repos="fail ok"
run_allup $'\n'
check "status" "0" "${rc}"
check_absent "old failure gone" "badrepo" "$(tail_of)"
check_contains "new summary" "Pulled: 2" "$(tail_of)"
check "one my-repos heading" "1" "$(grep -c '^  my-repos:' <<<"${out}")"

echo "Case: walker crashes before any summary"
export PLAN_my_repos="crash"
run_allup "q"
check "status" "2" "${rc}"
check_contains "says no summary" "no summary found for my-repos" "$(tail_of)"
check_contains "exit code" "my-repos exited 2" "$(tail_of)"

echo "Case: walker output has no Summary marker, exit 0"
export PLAN_my_repos="nosummary" PLAN_beacon_repos="ok"
run_allup ""
check "status" "0" "${rc}"
check_contains "says no summary" "no summary found for my-repos" "$(tail_of)"
check_contains "prints the last line" "line 12" "$(tail_of)"
check_contains "prints 10 lines, not 11" "line 3" "$(tail_of)"
check_absent "does not print line 2" "    line 2"$'\n' "$(tail_of)"
check_absent "never says up to date on missing data" "up to date" "$(tail_of)"

echo "Case: non-interactive failure still prints the summary"
export UPDATES_NONINTERACTIVE=1 PLAN_my_repos="fail"
run_allup ""
check "status" "1" "${rc}"
check_contains "failed repo" "- badrepo" "$(tail_of)"
check_contains "beacon not run" "not run: no terminal to ask" "$(tail_of)"
export UPDATES_NONINTERACTIVE=0

echo "Case: bad option prints no summary"
run_allup "" --bogus
check "status" "1" "${rc}"
check_absent "no summary" "allup summary" "${out}"

echo ""
if [[ "${fail}" -eq 0 ]]; then
  echo "ALL CHECKS PASSED"
else
  echo "SOME CHECKS FAILED"
fi
exit "${fail}"
