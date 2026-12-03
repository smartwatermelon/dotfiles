#!/usr/bin/env bash
#shellcheck shell=bash
# Standalone verification for bash/gh-wrapper.sh's approval gate.
# Run directly: bash bash/tests/test-gh-wrapper-approval-gate.sh
#
# The gate refuses to write a PR or issue body unless those exact bytes are in
# gate-review's approved/ directory. It is the manual-`gh` half of a pair whose
# other half is ~/.claude/scripts/hook-block-personify.sh; the two enforce the
# same rule so the human learns one rule and not two.
#
# These cases drive the REAL gate-review.sh against a sandboxed GATE_REVIEW_DIR
# rather than a stub. A stub would encode what this test's author believed
# `check` does; claude-config's own history has three separate incidents of a
# green suite over broken code from exactly that substitution.
set -euo pipefail

unset CDPATH

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
_tests_dir="$(CDPATH='' cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/git-env-isolation.sh
source "${_tests_dir}/lib/git-env-isolation.sh"
isolate_git_env

export BASH_CONFIG_DIR="${REPO_ROOT}/bash"

#shellcheck source=/dev/null
source "${BASH_CONFIG_DIR}/gh-wrapper.sh"

fail=0

# Sandbox HOME so the gate resolves gate-review.sh and the approvals directory
# inside the fixture, never against the real one. Approving bytes for a test
# must not create an approval the live gate would honour.
SANDBOX="$(mktemp -d)"
trap 'rm -rf "${SANDBOX}"' EXIT
# GATE_REVIEW_SH points the suite at a gate-review.sh other than the installed
# one, e.g. a claude-config worktree carrying a change not yet installed.
REAL_GATE="${GATE_REVIEW_SH:-${HOME}/.claude/scripts/gate-review.sh}"
export HOME="${SANDBOX}"
mkdir -p "${SANDBOX}/.claude/scripts"

if [[ -x "${REAL_GATE}" ]]; then
  cp "${REAL_GATE}" "${SANDBOX}/.claude/scripts/gate-review.sh"
  # gate-review.sh finds its router next to itself (claude-config#628).
  REAL_ROUTE="$(dirname "${REAL_GATE}")/gate-route.sh"
  if [[ -x "${REAL_ROUTE}" ]]; then
    cp "${REAL_ROUTE}" "${SANDBOX}/.claude/scripts/gate-route.sh"
  fi
  HAVE_GATE=1
else
  # claude-config is not installed on this machine. The gate-absent case is
  # still exercised below; the approval cases are skipped rather than faked.
  HAVE_GATE=0
fi

GATE="${SANDBOX}/.claude/scripts/gate-review.sh"
export GATE_REVIEW_DIR="${SANDBOX}/.claude/gate-review"
# The wrapper passes every body's destination to check, so a gate-review.sh
# with routing reads a rules file, resolves the author through this wrapper,
# and looks for check records. All three stay inside the sandbox. The rules
# are the shipped ones (claude-config gate-rules.conf); cases outside the
# routing block run from a twistedmelonman checkout or no repo at all, both
# rule 3, review.
export GATE_RULES_FILE="${SANDBOX}/gate-rules.conf"
printf '%s\n' 'repo=andrewmrich/beacon-workspace review' 'author=andrewmrich review' '* review' >"${GATE_RULES_FILE}"
export GH_WRAPPER_LIB="${BASH_CONFIG_DIR}/gh-wrapper.sh"
export XDG_CONFIG_HOME="${SANDBOX}/.config"
unset GH_REPO
mkdir -p "${GATE_REVIEW_DIR}/pending" "${GATE_REVIEW_DIR}/approved"

# check --kind measures the body with personify's length_check.py, found through
# installed_plugins.json under CLAUDE_CONFIG_DIR. The fixture is a stub that logs
# its arguments and judges by a marker in the text, so the suite neither needs
# personify installed nor reads the live ~/.claude.
export CLAUDE_CONFIG_DIR="${SANDBOX}/.claude"
PERSONIFY_FIX="${SANDBOX}/personify-fixture"
KIND_LOG="${SANDBOX}/length-check-args.log"
mkdir -p "${PERSONIFY_FIX}/scripts" "${CLAUDE_CONFIG_DIR}/plugins"
cat >"${PERSONIFY_FIX}/scripts/length_check.py" <<'STUB'
import os
import sys

with open(os.environ["KIND_LOG"], "a") as log:
    log.write(" ".join(sys.argv[1:]) + "\n")
text = sys.stdin.read()
if "CHECKERR" in text:
    sys.stderr.write("stub checker failure\n")
    sys.exit(5)
if "OVERCAP" in text:
    print("body:1 over by 9")
    sys.exit(1)
STUB
export KIND_LOG
printf '{"plugins":{"personify@personify":[{"installPath":"%s"}]}}\n' "${PERSONIFY_FIX}" \
  >"${CLAUDE_CONFIG_DIR}/plugins/installed_plugins.json"

BODY="${SANDBOX}/body.md"
printf 'A body that was approved.\n' >"${BODY}"

UNAPPROVED="${SANDBOX}/unapproved.md"
printf 'A body nobody ever read.\n' >"${UNAPPROVED}"

# Approve BODY's bytes by placing them in approved/, which is what a human
# typing APPROVED in the editor ultimately produces.
if [[ "${HAVE_GATE}" == "1" ]]; then
  cp "${BODY}" "${GATE_REVIEW_DIR}/approved/somelabel"
fi

# expected: 0 = call is allowed through, 1 = call is blocked
assert_gate() {
  local label="$1" expected="$2"
  shift 2
  local rc=0
  _gh_wrapper_approval_gate "$@" >/dev/null 2>&1 || rc=1

  if [[ "${rc}" == "${expected}" ]]; then
    echo "PASS: ${label}"
  else
    echo "FAIL: ${label} — expected rc=${expected}, got rc=${rc}"
    fail=1
  fi
}

# --- surfaces that carry no body: always allowed ------------------------------
# Titles are one line by nature and stay ungated, per the locked decision.
assert_gate "pr create with title only" 0 pr create --title "a title"
assert_gate "pr edit --add-label (no body)" 0 pr edit 5 --add-label bug
assert_gate "pr review --approve (no body)" 0 pr review 5 --approve
assert_gate "pr merge (not a text surface)" 0 pr merge 5 --squash
assert_gate "issue list (not a text surface)" 0 issue list
assert_gate "pr view (not a text surface)" 0 pr view 5
assert_gate "pr review --request-changes (no body)" 0 pr review 5 --request-changes
# --fill body is already-gated commit text: ungated by design (#355).
assert_gate "pr create --fill (commit text, by design)" 0 pr create --fill
assert_gate "pr create -f (commit text, by design)" 0 pr create -f
assert_gate "pr create --fill-first (commit text, by design)" 0 pr create --fill-first
assert_gate "pr create --fill --body inline still blocked" 1 pr create --fill --body "inline"
assert_gate "api GET, no fields" 0 api repos/o/r/pulls/5
assert_gate "api non-body field" 0 api repos/o/r/issues/5 -X PATCH -f state=closed
assert_gate "api title field (titles stay ungated)" 0 api repos/o/r/issues -f title=t
assert_gate "api field whose name only ends in body" 0 api repos/o/r/x -f nobody=1
assert_gate "api --jq .body reads, does not write" 0 api repos/o/r/issues/5 --jq .body
assert_gate "api graphql read-only query" 0 api graphql -f query='{ viewer { login } }'
assert_gate "api graphql query reading comment bodies" 0 \
  api graphql -f query='{ repository(owner:"o",name:"r") { issue(number:5) { comments(first:5) { nodes { body } } } } }'
# A --jq or -H value that happens to read like a body field is a value, not a
# field, and must not be mistaken for one.
assert_gate "api --jq value that looks like a field" 0 api repos/o/r/issues/5 --jq 'body=x'

# --- pr review and gh api carry prose too (claude-config#548) ------------------
assert_gate "pr review --comment --body inline" 1 pr review 5 --comment --body "inline"
assert_gate "pr review -b inline" 1 pr review 5 -b "inline"
assert_gate "api -f body= inline" 1 api repos/o/r/issues/5/comments -f body=hi
assert_gate "api --field body= inline" 1 api repos/o/r/issues/5/comments --field body=hi
assert_gate "api --raw-field body= inline" 1 api repos/o/r/issues/5/comments --raw-field body=hi
assert_gate "api -F body= typed but inline" 1 api repos/o/r/issues/5/comments -F body=hi
assert_gate "api attached -fbody= inline" 1 api repos/o/r/issues/5/comments -fbody=hi
assert_gate "api --field=body= inline" 1 api repos/o/r/issues/5/comments --field=body=hi
assert_gate "api -F body=@relative" 1 api repos/o/r/issues/5/comments -F body=@body.md
assert_gate "api -F body=@- (stdin)" 1 api repos/o/r/issues/5/comments -F body=@-
assert_gate "api --hostname before api, inline body" 1 \
  --hostname github.com api repos/o/r/issues/5/comments -f body=hi
assert_gate "api graphql addComment mutation with inline body" 1 \
  api graphql -f query='mutation { addComment(input: {subjectId: "X", body: "hi"}) { clientMutationId } }'
# The usual layout puts the query across lines. One argv string still holds
# all of it, so the match must cross the newlines.
assert_gate "api graphql mutation spread across lines" 1 \
  api graphql -f query='
mutation {
  addComment(input: {
    subjectId: "X"
    body: "hi"
  }) { clientMutationId }
}'

# --- inline body: unverifiable, always blocked --------------------------------
# There is nothing on disk to hash, so no approval can exist for it.
assert_gate "pr create --body inline" 1 pr create --title t --body "inline text"
assert_gate "pr create -b inline" 1 pr create --title t -b "inline text"
assert_gate "pr comment --body inline" 1 pr comment 5 --body "inline text"
assert_gate "issue create --body inline" 1 issue create --title t --body "inline"
assert_gate "issue comment --body inline" 1 issue comment 5 --body "inline"
assert_gate "pr edit --body inline" 1 pr edit 5 --body "inline"
assert_gate "issue edit --body inline" 1 issue edit 5 --body "inline"

# --- relative and unexpanded paths: blocked -----------------------------------
# gh resolves these against its own cwd and the gate against this process's;
# the two can disagree silently, so neither is trusted.
#
# These cases run from a cwd where the relative name RESOLVES to a file whose
# bytes are approved. Without that, a relative path blocks because no such file
# exists, the assertion passes, and the absolute-path rule itself is never
# exercised -- measured 2026-09-18: deleting that rule left this whole group
# green. Making the file real and approved leaves the path rule as the only
# thing that can block, so the case fails if it is removed.
pushd "${SANDBOX}" >/dev/null
assert_gate "relative --body-file" 1 pr create --title t --body-file body.md
assert_gate "dot-relative --body-file" 1 pr create --title t --body-file ./body.md
popd >/dev/null
# Both paths below are deliberately UNEXPANDED: a tilde and a dollar-var that
# reached the gate as literal text, which is what happens when gh is handed a
# quoted path. They are assembled from pieces so the literal bytes exist without
# writing a tilde or a `$VAR` inside quotes, which shellcheck reads as a mistake
# (SC2088/SC2016) and which no `disable` directive is permitted to silence.
#
# As above, these run from a cwd where the literal name resolves to an approved
# file, so the path rule is the only thing left that can block them.
tilde_path="$(printf '%s/body.md' '~')"
dollar_path="$(printf '%sHOME/body.md' '$')"
mkdir -p "${SANDBOX}/~" "${SANDBOX}/\$HOME"
cp "${BODY}" "${SANDBOX}/${tilde_path}"
cp "${BODY}" "${SANDBOX}/${dollar_path}"
pushd "${SANDBOX}" >/dev/null
assert_gate "tilde path --body-file" 1 pr create --title t --body-file "${tilde_path}"
assert_gate "unexpanded var --body-file" 1 pr create --title t --body-file "${dollar_path}"
popd >/dev/null

# A stdin body has no path to resolve and no bytes on disk to hash, so it is
# blocked by the same absolute-path rule rather than a case of its own.
assert_gate "stdin --body-file -" 1 pr create --title t --body-file -

# --- absolute path that does not exist ----------------------------------------
assert_gate "absolute path, missing file" 1 pr create --title t --body-file "${SANDBOX}/nope.md"

if [[ "${HAVE_GATE}" == "1" ]]; then
  # --- unapproved bytes: blocked ----------------------------------------------
  assert_gate "absolute path, unapproved bytes" 1 pr create --title t --body-file "${UNAPPROVED}"

  # --- approved bytes: allowed, in each flag spelling -------------------------
  assert_gate "--body-file approved" 0 pr create --title t --body-file "${BODY}"
  assert_gate "--body-file= approved" 0 pr create --title t "--body-file=${BODY}"
  assert_gate "-F approved" 0 pr create --title t -F "${BODY}"
  assert_gate "-F<path> attached, approved" 0 pr create --title t "-F${BODY}"
  assert_gate "pr comment approved" 0 pr comment 5 --body-file "${BODY}"
  assert_gate "issue create approved" 0 issue create --title t --body-file "${BODY}"
  assert_gate "issue comment approved" 0 issue comment 5 --body-file "${BODY}"
  assert_gate "pr edit approved" 0 pr edit 5 --body-file "${BODY}"
  assert_gate "issue edit approved" 0 issue edit 5 --body-file "${BODY}"

  # A -R value that happens to look like a subcommand must not be read as one.
  assert_gate "--repo value not mistaken for subcommand" 0 \
    pr create -R someorg/pr --title t --body-file "${BODY}"

  # Editing the approved file after approval invalidates it: the gate binds to
  # bytes, not to the filename.
  printf 'Edited after approval.\n' >"${SANDBOX}/tampered.md"
  assert_gate "bytes changed after approval" 1 pr create --title t --body-file "${SANDBOX}/tampered.md"

  # An approval made under one label satisfies a body used anywhere: `check`
  # matches on content and takes no name.
  assert_gate "approval is label-independent" 0 issue comment 9 --body-file "${BODY}"

  # --- pr review and gh api file forms (claude-config#548) --------------------
  assert_gate "pr review --body-file approved" 0 pr review 5 --request-changes --body-file "${BODY}"
  assert_gate "pr review -F approved" 0 pr review 5 --comment -F "${BODY}"
  assert_gate "pr review --body-file unapproved" 1 pr review 5 --comment --body-file "${UNAPPROVED}"
  assert_gate "api -F body=@abs approved" 0 api repos/o/r/issues/5/comments -F "body=@${BODY}"
  assert_gate "api --field body=@abs approved" 0 api repos/o/r/issues/5/comments --field "body=@${BODY}"
  assert_gate "api --field=body=@abs approved" 0 api repos/o/r/issues/5/comments "--field=body=@${BODY}"
  assert_gate "api attached -Fbody=@abs approved" 0 api repos/o/r/issues/5/comments "-Fbody=@${BODY}"
  assert_gate "api -F body=@abs unapproved" 1 api repos/o/r/issues/5/comments -F "body=@${UNAPPROVED}"
  # -f/--raw-field never expands @: this posts the literal path string.
  assert_gate "api -f body=@abs is raw, inline" 1 api repos/o/r/issues/5/comments -f "body=@${BODY}"
  assert_gate "api approved body plus a second inline body" 1 \
    api repos/o/r/issues/5/comments -F "body=@${BODY}" -f body=x
else
  echo "SKIP: approval cases — gate-review.sh not installed at ${REAL_GATE}"
fi

# --- length cap kind per subcommand ---------------------------------------------
# Each gated subcommand hands check the kind hook-block-personify.sh derives for
# the same command, including the gh api rows. The kind is read back from the
# stub checker's argument log.
if [[ "${HAVE_GATE}" == "1" ]] && grep -q -- '--kind' "${GATE}"; then
  assert_kind() {
    local label="$1" expected="$2" got
    shift 2
    : >"${KIND_LOG}"
    _gh_wrapper_approval_gate "$@" >/dev/null 2>&1 || true
    got="$(tail -n 1 "${KIND_LOG}")"
    if [[ "${got}" == "--kind ${expected}" ]]; then
      echo "PASS: ${label}"
    else
      echo "FAIL: ${label} — expected '--kind ${expected}', checker saw '${got}'"
      fail=1
    fi
  }
  assert_kind "kind: pr create" pr pr create --title t --body-file "${BODY}"
  assert_kind "kind: pr edit" pr pr edit 5 --body-file "${BODY}"
  assert_kind "kind: issue create" issue issue create --title t --body-file "${BODY}"
  assert_kind "kind: issue edit" issue issue edit 5 --body-file "${BODY}"
  assert_kind "kind: pr comment" pr-comment pr comment 5 --body-file "${BODY}"
  assert_kind "kind: pr review" pr-comment pr review 5 --comment --body-file "${BODY}"
  assert_kind "kind: issue comment" pr-comment issue comment 5 --body-file "${BODY}"
  assert_kind "kind: api issue comments" pr-comment \
    api repos/o/r/issues/5/comments -F "body=@${BODY}"
  assert_kind "kind: api pulls/N/comments is a line comment" line-comment \
    api repos/o/r/pulls/5/comments -F "body=@${BODY}"
  assert_kind "kind: api /repos/ full URL pulls/N/comments" line-comment \
    api https://api.github.com/repos/o/r/pulls/5/comments -F "body=@${BODY}"
  assert_kind "kind: api pulls/N/reviews is not a line comment" pr-comment \
    api repos/o/r/pulls/5/reviews -F "body=@${BODY}"
  # The body file's name cannot select the looser cap: only the endpoint counts.
  cp "${BODY}" "${SANDBOX}/repos-o-r-pulls-5-comments.md"
  assert_kind "kind: api body path naming pulls/N/comments" pr-comment \
    api repos/o/r/issues/5/comments -F "body=@${SANDBOX}/repos-o-r-pulls-5-comments.md"
  mkdir -p "${SANDBOX}/repos/o/r/pulls/5"
  cp "${BODY}" "${SANDBOX}/repos/o/r/pulls/5/comments"
  assert_kind "kind: api body path is a repos/.../pulls/N/comments file" pr-comment \
    api repos/o/r/issues/5/comments -F "body=@${SANDBOX}/repos/o/r/pulls/5/comments"
  assert_kind "kind: api graphql has no repos endpoint" pr-comment \
    api graphql -F "body=@${BODY}"
  # A flag value before the endpoint is not the endpoint (#434): `-X POST`
  # once made POST the endpoint.
  assert_kind "kind: api -X POST before pulls/N/comments" line-comment \
    api -X POST repos/o/r/pulls/5/comments -F "body=@${BODY}"
  assert_kind "kind: api --method=POST before pulls/N/comments" line-comment \
    api --method=POST repos/o/r/pulls/5/comments -F "body=@${BODY}"
  assert_kind "kind: api -H value before pulls/N/comments" line-comment \
    api -H 'Accept: x' repos/o/r/pulls/5/comments -F "body=@${BODY}"
  assert_kind "kind: api -f field before pulls/N/comments" line-comment \
    api -f commit_id=abc repos/o/r/pulls/5/comments -F "body=@${BODY}"

  # Over the cap blocks even though the bytes are approved; the reason is shown.
  OVER="${SANDBOX}/over.md"
  printf 'OVERCAP but approved.\n' >"${OVER}"
  cp "${OVER}" "${GATE_REVIEW_DIR}/approved/overlabel"
  assert_gate "over the cap: approved bytes still blocked" 1 pr create --title t --body-file "${OVER}"
  msg="$(_gh_wrapper_approval_gate pr create --title t --body-file "${OVER}" 2>&1 || true)"
  if [[ "${msg}" == *"over length"* ]]; then
    echo "PASS: over the cap: block message names the length"
  else
    echo "FAIL: over the cap: block message names the length — got: ${msg}"
    fail=1
  fi
  # A checker error is not a verdict on the text, and also blocks.
  ERR="${SANDBOX}/err.md"
  printf 'CHECKERR but approved.\n' >"${ERR}"
  cp "${ERR}" "${GATE_REVIEW_DIR}/approved/errlabel"
  assert_gate "checker error: blocked" 1 pr create --title t --body-file "${ERR}"
  if [[ "${msg}" == *"over its length cap"* && "${msg}" != *"not been visually approved"* ]]; then
    echo "PASS: over the cap: headline says over its length cap"
  else
    echo "FAIL: over the cap: headline says over its length cap — got: ${msg}"
    fail=1
  fi
  msg="$(_gh_wrapper_approval_gate pr create --title t --body-file "${ERR}" 2>&1 || true)"
  if [[ "${msg}" == *"length checker failed"* && "${msg}" == *"not a verdict on the text"* && "${msg}" != *"not been visually approved"* ]]; then
    echo "PASS: checker error: headline says the checker failed"
  else
    echo "FAIL: checker error: headline says the checker failed — got: ${msg}"
    fail=1
  fi
  # Fail closed when personify is not installed.
  mv "${CLAUDE_CONFIG_DIR}/plugins/installed_plugins.json" "${CLAUDE_CONFIG_DIR}/plugins/installed_plugins.json.hidden"
  assert_gate "personify not installed: blocked" 1 pr create --title t --body-file "${BODY}"
  mv "${CLAUDE_CONFIG_DIR}/plugins/installed_plugins.json.hidden" "${CLAUDE_CONFIG_DIR}/plugins/installed_plugins.json"
  assert_gate "personify restored: allowed" 0 pr create --title t --body-file "${BODY}"
else
  echo "SKIP: length cap kind cases — ${REAL_GATE} predates check --kind"
fi

# --- time-boxed suspension ----------------------------------------------------
# SUSPENDED holds the last local day the gate is off. gate-review.sh does the
# parsing (its own suite covers the malformed inputs); these cases prove the
# wrapper honours the answer in both directions.
SUSP="${GATE_REVIEW_DIR}/SUSPENDED"
_day() {
  date -v"$1"d +%F 2>/dev/null || date -d "$1 days" +%F
}
if [[ "${HAVE_GATE}" == "1" ]] && grep -q '_cmd_suspended' "${GATE}"; then
  printf '%s\n' "$(_day +1)" >"${SUSP}"
  assert_gate "suspended through tomorrow: unapproved body allowed" 0 \
    pr create --title t --body-file "${UNAPPROVED}"
  assert_gate "suspended through tomorrow: inline body allowed" 0 \
    pr create --title t --body "inline text"
  assert_gate "suspended through tomorrow: inline review body allowed" 0 \
    pr review 5 --comment --body "inline text"
  assert_gate "suspended through tomorrow: inline api body allowed" 0 \
    api repos/o/r/issues/5/comments -f body=hi
  notice="$(_gh_wrapper_approval_gate pr create --title t --body-file "${UNAPPROVED}" 2>&1 >/dev/null)" || true
  if [[ "${notice}" == *"[personify-gate] SUSPENDED until"* ]]; then
    echo "PASS: suspension prints its notice"
  else
    echo "FAIL: suspension prints its notice — got: ${notice}"
    fail=1
  fi
  printf '%s\n' "$(date +%F)" >"${SUSP}"
  assert_gate "suspended through today: unapproved body allowed" 0 \
    pr create --title t --body-file "${UNAPPROVED}"
  printf '%s\n' "$(_day -1)" >"${SUSP}"
  assert_gate "expired yesterday: unapproved body blocked" 1 \
    pr create --title t --body-file "${UNAPPROVED}"
  assert_gate "expired yesterday: inline body blocked" 1 \
    pr create --title t --body "inline text"
  printf '2099-02-31\n' >"${SUSP}"
  assert_gate "impossible date: unapproved body blocked" 1 \
    pr create --title t --body-file "${UNAPPROVED}"
  # Known-bad control: with the file gone the gate is armed again.
  rm -f "${SUSP}"
  assert_gate "no SUSPENDED file: unapproved body blocked (control)" 1 \
    pr create --title t --body-file "${UNAPPROVED}"
  assert_gate "no SUSPENDED file: inline review body blocked (control)" 1 \
    pr review 5 --comment --body "inline text"
  assert_gate "no SUSPENDED file: inline api body blocked (control)" 1 \
    api repos/o/r/issues/5/comments -f body=hi
else
  echo "SKIP: suspension cases — ${REAL_GATE} has no 'suspended' subcommand"
fi

# --- per-repo approvals (claude-config#623) -----------------------------------
# gate-review keeps approvals in approved/<repo>-<branch>/. The block message
# must point there, not at the old flat approved/<label>.
hint="$(_gh_wrapper_approval_gate pr create --title t --body-file "${UNAPPROVED}" 2>&1 || true)"
if [[ "${hint}" == *"gate-review/approved/<repo>-<branch>/<label>"* ]]; then
  echo "PASS: block message names the per-repo approved/ path"
else
  echo "FAIL: block message names the per-repo approved/ path — got: ${hint}"
  fail=1
fi

if [[ "${HAVE_GATE}" == "1" ]] && grep -q '<repo>-<branch>' "${GATE}"; then
  KEYED="${SANDBOX}/keyed.md"
  printf 'A body approved under a per-repo key.\n' >"${KEYED}"
  mkdir -p "${GATE_REVIEW_DIR}/approved/dotfiles-main"
  cp "${KEYED}" "${GATE_REVIEW_DIR}/approved/dotfiles-main/commit-1"
  assert_gate "body approved under approved/<repo>-<branch>/ is allowed" 0 \
    pr create --title t --body-file "${KEYED}"
else
  echo "SKIP: keyed approval case — installed gate-review.sh predates per-repo keys"
fi

# --- routing by destination (claude-config#628) -------------------------------
# Employer (beacon-biosignals/x) is review, personal (twistedmelonman/y) is
# exempt; unapproved bytes tell them apart in each destination form.
if [[ "${HAVE_GATE}" == "1" && -x "${SANDBOX}/.claude/scripts/gate-route.sh" ]]; then
  # assert_gate with GH_REPO set for that one call.
  assert_gate_gh_repo() {
    local label="$1" expected="$2" gh_repo="$3"
    shift 3
    GH_REPO="${gh_repo}" assert_gate "${label}" "${expected}" "$@"
  }

  EMP="${SANDBOX}/emp"
  PERS="${SANDBOX}/pers"
  for r in "${EMP}" "${PERS}"; do
    git init -q "${r}"
  done
  git -C "${EMP}" remote add origin git@github.com:beacon-biosignals/x.git
  git -C "${PERS}" remote add origin git@github.com:twistedmelonman/y.git

  ROUTE_SHARED_RULES="$(cat "${GATE_RULES_FILE}")"
  printf '%s\n' 'author=andrewmrich review' 'owner=twistedmelonman exempt' '* review' >"${GATE_RULES_FILE}"
  EMP_URL="https://github.com/beacon-biosignals/x/pull/5"
  PERS_URL="https://github.com/twistedmelonman/y/pull/5"

  pushd "${PERS}" >/dev/null
  assert_gate "route: -R employer, unapproved" 1 pr create --title t --body-file "${UNAPPROVED}" -R beacon-biosignals/x
  assert_gate "route: --repo= employer, unapproved" 1 pr create --title t --body-file "${UNAPPROVED}" --repo=beacon-biosignals/x
  assert_gate "route: attached -R employer, unapproved" 1 pr create --title t --body-file "${UNAPPROVED}" -Rbeacon-biosignals/x
  assert_gate "route: -R https URL spelling, unapproved" 1 pr create --title t --body-file "${UNAPPROVED}" -R https://github.com/beacon-biosignals/x
  assert_gate "route: -R github.com/ mixed case, unapproved" 1 pr create --title t --body-file "${UNAPPROVED}" -R github.com/Beacon-Biosignals/X
  assert_gate_gh_repo "route: GH_REPO employer, unapproved" 1 beacon-biosignals/x pr create --title t --body-file "${UNAPPROVED}"
  assert_gate "route: URL argument employer, unapproved" 1 pr comment "${EMP_URL}" --body-file "${UNAPPROVED}"
  assert_gate "route: api repos/ employer, unapproved" 1 api repos/beacon-biosignals/x/issues/1/comments -F "body=@${UNAPPROVED}"
  assert_gate "route: api /repos/ employer, unapproved" 1 api /repos/beacon-biosignals/x/issues/1/comments -F "body=@${UNAPPROVED}"
  assert_gate "route: api full URL employer, unapproved" 1 api https://api.github.com/repos/beacon-biosignals/x/issues/1/comments -F "body=@${UNAPPROVED}"
  # The endpoint after a value-taking flag still names the destination (#434).
  assert_gate "route: api -X POST repos/ employer, unapproved" 1 \
    api -X POST repos/beacon-biosignals/x/issues/1/comments -F "body=@${UNAPPROVED}"
  assert_gate "route: -R employer, approved" 0 pr create --title t --body-file "${BODY}" -R beacon-biosignals/x
  assert_gate "route: api repos/ employer, approved" 0 api repos/beacon-biosignals/x/issues/1/comments -F "body=@${BODY}"
  assert_gate "route: -R personal, unapproved" 0 pr create --title t --body-file "${UNAPPROVED}" -R twistedmelonman/y
  assert_gate "route: personal checkout, no -R, unapproved" 0 pr create --title t --body-file "${UNAPPROVED}"
  assert_gate "route: URL argument personal, unapproved" 0 pr comment "${PERS_URL}" --body-file "${UNAPPROVED}"
  assert_gate "route: api repos/ personal, unapproved" 0 api repos/twistedmelonman/y/issues/1/comments -F "body=@${UNAPPROVED}"
  assert_gate "route: api {owner}/{repo} in personal checkout" 0 api 'repos/{owner}/{repo}/issues/1/comments' -F "body=@${UNAPPROVED}"
  popd >/dev/null

  pushd "${EMP}" >/dev/null
  assert_gate "route: employer checkout, no -R, unapproved" 1 pr create --title t --body-file "${UNAPPROVED}"
  assert_gate "route: api {owner}/{repo} in employer checkout" 1 api 'repos/{owner}/{repo}/issues/1/comments' -F "body=@${UNAPPROVED}"
  # A URL with no -R may be a flag value, so the checkout must pass as well.
  assert_gate "route: personal URL from employer checkout" 1 pr comment "${PERS_URL}" --body-file "${UNAPPROVED}"
  # -R is the destination outright; the checkout does not matter.
  assert_gate "route: -R personal from employer checkout" 0 pr create --title t --body-file "${UNAPPROVED}" -R twistedmelonman/y
  popd >/dev/null

  # Disagreeing or unreadable destinations block even with approved bytes on
  # an all-review rule set: the gate does not pick one.
  printf '%s\n' "${ROUTE_SHARED_RULES}" >"${GATE_RULES_FILE}"
  pushd "${PERS}" >/dev/null
  assert_gate "route: -R and URL disagree" 1 pr comment "${PERS_URL}" -R twistedmelonman/z --body-file "${BODY}"
  assert_gate_gh_repo "route: -R and GH_REPO disagree" 1 twistedmelonman/z pr create --title t --body-file "${BODY}" -R twistedmelonman/y
  assert_gate_gh_repo "route: api endpoint and GH_REPO disagree" 1 twistedmelonman/z api repos/twistedmelonman/y/issues/1/comments -F "body=@${BODY}"
  assert_gate "route: -R on another host" 1 pr create --title t --body-file "${BODY}" -R gitlab.example.com/o/n
  assert_gate "route: api repositories/<id>" 1 api repositories/123/issues/1/comments -F "body=@${BODY}"
  popd >/dev/null
else
  echo "SKIP: routing cases — ${REAL_GATE} has no gate-route.sh beside it"
fi

# --- route first: exempt text passes in any form (#411) -----------------------
# Local rules: the shared set has no exempt rule.
if [[ "${HAVE_GATE}" == "1" && -x "${SANDBOX}/.claude/scripts/gate-route.sh" ]] \
  && grep -q '_cmd_route' "${GATE}"; then
  SHARED_RULES="$(cat "${GATE_RULES_FILE}")"
  printf '%s\n' 'owner=smartwatermelon exempt' 'owner=nightowlstudiollc review' '* review' >"${GATE_RULES_FILE}"
  SWM="${SANDBOX}/swm"
  NOS="${SANDBOX}/nos"
  for r in "${SWM}" "${NOS}"; do
    git init -q "${r}"
  done
  git -C "${SWM}" remote add origin git@github.com:smartwatermelon/z.git
  git -C "${NOS}" remote add origin git@github.com:nightowlstudiollc/y.git

  pushd "${NOS}" >/dev/null
  assert_gate "route first: inline --body -R exempt repo passes" 0 \
    pr create --title t --body "inline" -R smartwatermelon/x
  assert_gate "route first: inline issue comment -R exempt repo passes" 0 \
    issue comment 5 --body "inline" -R smartwatermelon/x
  assert_gate "route first: api repos/ exempt, inline -f body passes" 0 \
    api repos/smartwatermelon/x/issues/5/comments -f body=inline
  assert_gate "route first: unapproved file to exempt repo passes" 0 \
    pr create --title t --body-file "${UNAPPROVED}" -R smartwatermelon/x
  assert_gate "route first: inline --body -R gated repo still blocked" 1 \
    pr create --title t --body "inline" -R nightowlstudiollc/x
  assert_gate "route first: inline in gated checkout, no -R, still blocked" 1 \
    pr comment 5 --body "inline"
  # A URL with no -R may be a flag value, so the gated checkout must pass too.
  assert_gate "route first: exempt URL from gated checkout still blocked" 1 \
    pr comment https://github.com/smartwatermelon/x/pull/5 --body "inline"
  # The endpoint after -X names the exempt repo; the gated checkout does not
  # decide (#434).
  assert_gate "route first: api -X POST repos/ exempt from gated checkout passes" 0 \
    api -X POST repos/smartwatermelon/x/pulls/5/comments -f body=inline
  popd >/dev/null

  pushd "${SWM}" >/dev/null
  assert_gate "route first: inline in exempt checkout, no -R, passes" 0 \
    pr comment 5 --body "inline"
  assert_gate "route first: inline -R gated repo from exempt checkout still blocked" 1 \
    pr create --title t --body "inline" -R nightowlstudiollc/x
  # GraphQL names its target by node id: no route, never exempt.
  assert_gate "route first: graphql mutation body in exempt checkout still blocked" 1 \
    api graphql -f query='mutation { addComment(input: {subjectId: "X", body: "hi"}) { clientMutationId } }'
  # gh api from an exempt checkout to a gated repo, with value-taking flags
  # before the endpoint: the endpoint routes, not the checkout (#434).
  assert_gate "route first: api -X POST repos/ gated from exempt checkout blocked" 1 \
    api -X POST repos/nightowlstudiollc/x/pulls/5/comments -f body=inline
  assert_gate "route first: api --method=POST repos/ gated from exempt checkout blocked" 1 \
    api --method=POST repos/nightowlstudiollc/x/pulls/5/comments -f body=inline
  assert_gate "route first: api -H value then repos/ gated from exempt checkout blocked" 1 \
    api -H 'Accept: x' repos/nightowlstudiollc/x/issues/1/comments -f body=inline
  # Fail closed when the endpoint cannot be found: an unknown flag's value
  # leaves two positionals, and none leaves no endpoint at all.
  assert_gate "route first: api unknown flag value plus endpoint blocked" 1 \
    api --some-unknown val repos/nightowlstudiollc/x/issues/1/comments -f body=inline
  assert_gate "route first: api with no endpoint blocked" 1 \
    api -X POST -f body=inline
  # {owner}/{repo} is filled from the checkout, so the exempt checkout routes it.
  assert_gate "route first: api {owner}/{repo} in exempt checkout passes" 0 \
    api 'repos/{owner}/{repo}/issues/1/comments' -f body=inline
  # An unreadable destination blocks before any route is asked.
  assert_gate "route first: -R and URL disagree still blocked" 1 \
    pr comment https://github.com/smartwatermelon/x/pull/5 -R smartwatermelon/z --body "inline"
  # A broken rules file is a route failure, not an exemption. Also the known-bad control.
  printf 'not-a-rule\n' >"${GATE_RULES_FILE}"
  assert_gate "route first: route failure, inline to exempt repo blocked" 1 \
    pr create --title t --body "inline" -R smartwatermelon/x
  assert_gate "route first: route failure, inline in exempt checkout blocked" 1 \
    pr comment 5 --body "inline"
  popd >/dev/null
  printf '%s\n' "${SHARED_RULES}" >"${GATE_RULES_FILE}"
else
  echo "SKIP: route-first cases — ${REAL_GATE} has no 'route' subcommand"
fi

# --- GraphQL body: one allowed form, always review (2026-12-03) ---------------
if [[ "${HAVE_GATE}" == "1" && -x "${SANDBOX}/.claude/scripts/gate-route.sh" ]] \
  && grep -q '_cmd_route' "${GATE}"; then
  SHARED_RULES="$(cat "${GATE_RULES_FILE}")"
  printf '%s\n' 'owner=smartwatermelon exempt' 'owner=nightowlstudiollc review' '* review' >"${GATE_RULES_FILE}"
  # '$' assembled, so no `$name` sits inside single quotes (SC2016).
  D='$'
  Q_UPD="mutation(${D}id:ID!,${D}body:String!){updateDiscussion(input:{discussionId:${D}id,body:${D}body}){discussion{updatedAt}}}"
  Q_ADD="mutation(${D}id:ID!,${D}b:String!){addComment(input:{subjectId:${D}id,body:${D}b}){clientMutationId}}"
  Q_NAMED="mutation Edit(${D}id:ID!, ${D}b: String!) { addDiscussionComment(input: {discussionId: ${D}id, body : ${D}b}) { comment { id } } }"
  Q_LIT="mutation(${D}id:ID!){addComment(input:{subjectId:${D}id,body:\"hi\"}){clientMutationId}}"
  Q_BLOCK="mutation(${D}id:ID!){addComment(input:{subjectId:${D}id,body:\"\"\"hi\"\"\"}){clientMutationId}}"
  Q_OBJ="mutation(${D}id:ID!){addComment(input:{subjectId:${D}id,body:{x:1}}){clientMutationId}}"
  Q_DEFAULT="mutation(${D}id:ID!,${D}b:String = \"x\"){addComment(input:{subjectId:${D}id,body:${D}b}){clientMutationId}}"
  Q_MULTI="mutation(${D}id:ID!,${D}b:String!){
  addComment(input:{subjectId:${D}id,body:${D}b}){clientMutationId}
}"
  Q_REVIEW="mutation(${D}id:ID!,${D}b:String!){submitPullRequestReview(input:{pullRequestReviewId:${D}id,event:COMMENT,body:${D}b}){clientMutationId}}"
  Q_READY="mutation(${D}id:ID!,${D}b:String!){addComment(input:{subjectId:${D}id,body:${D}b}){clientMutationId} markPullRequestReadyForReview(input:{pullRequestId:${D}id}){clientMutationId}}"
  GQL_FILE="${SANDBOX}/add.graphql"
  printf '%s\n' "${Q_ADD}" >"${GQL_FILE}"

  # Same calls from a review checkout and an exempt one.
  for gql_dir in "${NOS}" "${SWM}"; do
    pushd "${gql_dir}" >/dev/null
    where="${gql_dir##*/} checkout"
    assert_gate "graphql (${where}): updateDiscussion -F body=@approved passes" 0 \
      api graphql -f "query=${Q_UPD}" -f id=D_x -F "body=@${BODY}"
    assert_gate "graphql (${where}): addComment variable b, -F b=@approved passes" 0 \
      api graphql -f "query=${Q_ADD}" -f id=X -F "b=@${BODY}"
    assert_gate "graphql (${where}): unapproved file blocked" 1 \
      api graphql -f "query=${Q_ADD}" -f id=X -F "b=@${UNAPPROVED}"
    popd >/dev/null
  done

  pushd "${SWM}" >/dev/null
  # Flag spellings the field parser already reads.
  assert_gate "graphql: --field b=@approved passes" 0 \
    api graphql -f "query=${Q_ADD}" -f id=X --field "b=@${BODY}"
  assert_gate "graphql: --field=b=@approved passes" 0 \
    api graphql -f "query=${Q_ADD}" -f id=X "--field=b=@${BODY}"
  assert_gate "graphql: attached -Fb=@approved passes" 0 \
    api graphql -f "query=${Q_ADD}" -f id=X "-Fb=@${BODY}"
  assert_gate "graphql: --raw-field query, named operation, spaces, passes" 0 \
    api graphql --raw-field "query=${Q_NAMED}" -f id=X -F "b=@${BODY}"
  # The endpoint spelled as /graphql or a full URL routes as review too.
  assert_gate "graphql: /graphql endpoint, unapproved, exempt checkout blocked" 1 \
    api -X POST /graphql -f "query=${Q_ADD}" -f id=X -F "b=@${UNAPPROVED}"
  assert_gate "graphql: full URL endpoint, unapproved, exempt checkout blocked" 1 \
    api https://api.github.com/graphql -f "query=${Q_ADD}" -f id=X -F "b=@${UNAPPROVED}"
  # Never-exempt control: this checkout is review offline (fork unknown), but -R to check would exempt.
  assert_gate "graphql: -R exempt repo does not exempt it" 1 \
    -R smartwatermelon/x api graphql -f "query=${Q_ADD}" -f id=X -F "b=@${UNAPPROVED}"
  # Denies.
  assert_gate "graphql: -f body=@approved is raw, blocked" 1 \
    api graphql -f "query=${Q_UPD}" -f id=D_x -f "body=@${BODY}"
  assert_gate "graphql: body:\"literal\" blocked" 1 \
    api graphql -f "query=${Q_LIT}" -f id=X -F "b=@${BODY}"
  assert_gate "graphql: body:\"\"\"block string\"\"\" blocked" 1 \
    api graphql -f "query=${Q_BLOCK}" -f id=X
  assert_gate "graphql: body:{object} blocked" 1 \
    api graphql -f "query=${Q_OBJ}" -f id=X
  assert_gate "graphql: body:\$b with -f b='text' blocked" 1 \
    api graphql -f "query=${Q_ADD}" -f id=X -f b=text
  assert_gate "graphql: \$b with a default value blocked" 1 \
    api graphql -f "query=${Q_DEFAULT}" -f id=X -F "b=@${BODY}"
  assert_gate "graphql: \$b not supplied blocked" 1 \
    api graphql -f "query=${Q_ADD}" -f id=X
  assert_gate "graphql: \$b given twice blocked" 1 \
    api graphql -f "query=${Q_ADD}" -f id=X -F "b=@${BODY}" -F "b=@${BODY}"
  assert_gate "graphql: missing file blocked" 1 \
    api graphql -f "query=${Q_ADD}" -f id=X -F "b=@${SANDBOX}/nope.md"
  assert_gate "graphql: stdin -F b=@- blocked" 1 \
    api graphql -f "query=${Q_ADD}" -f id=X -F b=@-
  assert_gate "graphql: query spread across lines blocked" 1 \
    api graphql -f "query=${Q_MULTI}" -f id=X -F "b=@${BODY}"
  assert_gate "graphql: two query fields blocked" 1 \
    api graphql -f "query=${Q_ADD}" -f "query=${Q_UPD}" -f id=X -F "b=@${BODY}" -F "body=@${BODY}"
  assert_gate "graphql: body mutation from -F query=@file blocked" 1 \
    api graphql -F "query=@${GQL_FILE}" -f id=X -F "b=@${BODY}"
  assert_gate "graphql: review submission with approved body blocked" 1 \
    api graphql -f "query=${Q_REVIEW}" -f id=X -F "b=@${BODY}"
  # An operation named like the review call must not hide that call.
  Q_REV_NAMED="mutation addPullRequestReview(${D}id:ID!,${D}b:String!){addPullRequestReview(input:{pullRequestId:${D}id,body:${D}b}){clientMutationId}}"
  Q_REV_NOVARS="mutation submitPullRequestReview{submitPullRequestReview(input:{pullRequestReviewId:\"X\",event:COMMENT,body:${D}b}){clientMutationId}}"
  assert_gate "graphql: operation named addPullRequestReview, same call, blocked" 1 \
    api graphql -f "query=${Q_REV_NAMED}" -f id=X -F "b=@${BODY}"
  assert_gate "graphql: operation named submitPullRequestReview, no vars, blocked" 1 \
    api graphql -f "query=${Q_REV_NOVARS}" -F "b=@${BODY}"
  assert_gate "graphql: stray inline body field next to an approved b blocked" 1 \
    api graphql -f "query=${Q_ADD}" -f id=X -F "b=@${BODY}" -f body=hi
  # Every body: argument is held to the form, not only the first or last.
  Q_VAR_LIT="mutation(${D}id:ID!,${D}b:String!){a:addComment(input:{subjectId:${D}id,body:${D}b}){clientMutationId} c:addComment(input:{subjectId:${D}id,body:\"x\"}){clientMutationId}}"
  Q_LIT_VAR="mutation(${D}id:ID!,${D}b:String!){a:addComment(input:{subjectId:${D}id,body:\"x\"}){clientMutationId} c:addComment(input:{subjectId:${D}id,body:${D}b}){clientMutationId}}"
  Q_TWO_VARS="mutation(${D}id:ID!,${D}a:String!,${D}b:String!){x:addComment(input:{subjectId:${D}id,body:${D}a}){clientMutationId} y:addComment(input:{subjectId:${D}id,body:${D}b}){clientMutationId}}"
  assert_gate "graphql: body:\$b then body:\"x\" blocked" 1 \
    api graphql -f "query=${Q_VAR_LIT}" -f id=X -F "b=@${BODY}"
  assert_gate "graphql: body:\"x\" then body:\$b blocked" 1 \
    api graphql -f "query=${Q_LIT_VAR}" -f id=X -F "b=@${BODY}"
  assert_gate "graphql: two variables, both approved, passes" 0 \
    api graphql -f "query=${Q_TWO_VARS}" -f id=X -F "a=@${BODY}" -F "b=@${BODY}"
  assert_gate "graphql: two variables, one supplied, blocked" 1 \
    api graphql -f "query=${Q_TWO_VARS}" -f id=X -F "a=@${BODY}"
  assert_gate "graphql: two variables, one file unapproved, blocked" 1 \
    api graphql -f "query=${Q_TWO_VARS}" -f id=X -F "a=@${BODY}" -F "b=@${UNAPPROVED}"
  # Real approvals live under approved/<repo>-<branch>/; check gets no --dir.
  if [[ -n "${KEYED:-}" && -f "${KEYED}" ]]; then
    assert_gate "graphql: body approved under approved/<repo>-<branch>/ passes" 0 \
      api graphql -f "query=${Q_ADD}" -f id=X -F "b=@${KEYED}"
  fi
  assert_gate "graphql: read-only query{...} still passes" 0 \
    api graphql -f 'query=query{viewer{login}}'
  popd >/dev/null
  # Relative path: run where it resolves to an approved file, so the path rule
  # is the only thing that can block.
  pushd "${SANDBOX}" >/dev/null
  assert_gate "graphql: -F b=@relative blocked" 1 \
    api graphql -f "query=${Q_ADD}" -f id=X -F b=@body.md
  popd >/dev/null

  # The other wrapper guard still refuses mark-ready, even when the approval
  # gate passes the approved body beside it.
  assert_gate "graphql: approved body beside markPullRequestReadyForReview passes the approval gate" 0 \
    api graphql -f "query=${Q_READY}" -f id=X -F "b=@${BODY}"
  if _gh_wrapper_block_bypass api graphql -f "query=${Q_READY}" -f id=X -F "b=@${BODY}" >/dev/null 2>&1; then
    echo "FAIL: graphql: markPullRequestReadyForReview still refused by the bypass guard"
    fail=1
  else
    echo "PASS: graphql: markPullRequestReadyForReview still refused by the bypass guard"
  fi

  # The length cap kind comes from the mutation name; the strictest one wins.
  if declare -F assert_kind >/dev/null; then
    Q_THREAD="mutation(${D}id:ID!,${D}b:String!){addPullRequestReviewThreadReply(input:{pullRequestReviewThreadId:${D}id,body:${D}b}){comment{id}}}"
    Q_PR="mutation(${D}id:ID!,${D}b:String!){updatePullRequest(input:{pullRequestId:${D}id,body:${D}b}){pullRequest{id}}}"
    Q_TWO="mutation(${D}id:ID!,${D}b:String!){updateIssue(input:{id:${D}id,body:${D}b}){issue{id}} addComment(input:{subjectId:${D}id,body:${D}b}){clientMutationId}}"
    assert_kind "kind: graphql updateDiscussion" issue api graphql -f "query=${Q_UPD}" -f id=D_x -F "body=@${BODY}"
    assert_kind "kind: graphql addComment" pr-comment api graphql -f "query=${Q_ADD}" -f id=X -F "b=@${BODY}"
    assert_kind "kind: graphql named operation is not the mutation" pr-comment \
      api graphql -f "query=${Q_NAMED}" -f id=X -F "b=@${BODY}"
    assert_kind "kind: graphql review thread reply" line-comment api graphql -f "query=${Q_THREAD}" -f id=X -F "b=@${BODY}"
    assert_kind "kind: graphql updatePullRequest" pr api graphql -f "query=${Q_PR}" -f id=X -F "b=@${BODY}"
    assert_kind "kind: graphql two mutations, strictest wins" pr-comment api graphql -f "query=${Q_TWO}" -f id=X -F "b=@${BODY}"
    # A parenthesis inside a string value is not a call.
    Q_PAREN="mutation(${D}r:ID!,${D}c:ID!,${D}b:String!){createDiscussion(input:{repositoryId:${D}r,categoryId:${D}c,title:\"Notes (draft) \\\"x(\\\"\",body:${D}b}){discussion{id}}}"
    assert_kind "kind: graphql parenthesis in a title string" issue \
      api graphql -f "query=${Q_PAREN}" -f r=R -f c=C -F "b=@${BODY}"
  else
    echo "FAIL: graphql kind cases did not run: assert_kind is not defined"
    fail=1
  fi

  # The fix-it names the allowed GraphQL form, not a bare -F body=@ it refuses.
  hint="$(_gh_wrapper_approval_gate api graphql -f "query=${Q_ADD}" -f id=X -F "b=@${UNAPPROVED}" 2>&1 || true)"
  if [[ "${hint}" == *"body:${D}b"* && "${hint}" == *"-F b=@"* && "${hint}" == *"on one line"* ]]; then
    echo "PASS: graphql: block message describes the allowed form"
  else
    echo "FAIL: graphql: block message describes the allowed form — got: ${hint}"
    fail=1
  fi
  hint="$(_gh_wrapper_approval_gate api graphql -f "query=${Q_ADD}" -f id=X -f b=text 2>&1 || true)"
  if [[ "${hint}" == *"pass -F b=@<approved absolute path>"* ]]; then
    echo "PASS: graphql: inline variable block names the -F fix"
  else
    echo "FAIL: graphql: inline variable block names the -F fix — got: ${hint}"
    fail=1
  fi
  printf '%s\n' "${SHARED_RULES}" >"${GATE_RULES_FILE}"
else
  echo "SKIP: graphql body cases — ${REAL_GATE} has no 'route' subcommand"
fi

# --- drafts and gh pr ready on review routes ----------------------------------

# A draft body needs clean gate-lint, not approval. gh pr ready is Andrew's, in the UI.

# gate-lint is a stub: the real one finds vale's config by its own path, which a copy breaks.
if [[ "${HAVE_GATE}" == "1" && -x "${SANDBOX}/.claude/scripts/gate-route.sh" ]] \
  && grep -q '_cmd_route' "${GATE}"; then
  SHARED_RULES="$(cat "${GATE_RULES_FILE}")"
  printf '%s\n' 'owner=smartwatermelon exempt' 'owner=nightowlstudiollc review' '* review' >"${GATE_RULES_FILE}"
  LINT="${SANDBOX}/.claude/scripts/gate-lint.sh"
  LINT_LOG="${SANDBOX}/gate-lint-args.log"
  cat >"${LINT}" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$*" >>"${LINT_LOG}"
grep -q LINTERR "\${!#}" && { echo 'gate-lint: vale missing' >&2; exit 2; }
grep -q LINTBAD "\${!#}" && { echo 'gate-lint: error Dashes line 1: no em dashes'; exit 1; }
exit 0
STUB
  chmod +x "${LINT}"
  LINTBAD_BODY="${SANDBOX}/lintbad.md"
  printf 'A draft body LINTBAD.\n' >"${LINTBAD_BODY}"
  LINTERR_BODY="${SANDBOX}/linterr.md"
  printf 'A draft body LINTERR.\n' >"${LINTERR_BODY}"

  pushd "${NOS}" >/dev/null
  # Known-bad control first: the same unapproved body without --draft blocks.
  assert_gate "draft: non-draft unapproved body on review route blocked" 1 \
    pr create --title t --body-file "${UNAPPROVED}"
  assert_gate "draft: --draft unapproved, clean lint passes" 0 \
    pr create --title t --body-file "${UNAPPROVED}" --draft
  assert_gate "draft: -d unapproved, clean lint passes" 0 \
    pr create -d --title t --body-file "${UNAPPROVED}"
  assert_gate "draft: --draft=true unapproved, clean lint passes" 0 \
    pr create --title t --body-file "${UNAPPROVED}" --draft=true
  if grep -q -- '--mode block pr ' "${LINT_LOG}" 2>/dev/null; then
    echo "PASS: draft: gate-lint ran in block mode as kind pr"
  else
    echo "FAIL: draft: gate-lint was not called as --mode block pr — log: $(cat "${LINT_LOG}" 2>/dev/null)"
    fail=1
  fi
  assert_gate "draft: lint findings block" 1 \
    pr create --title t --body-file "${LINTBAD_BODY}" --draft
  assert_gate "draft: gate-lint error blocks" 1 \
    pr create --title t --body-file "${LINTERR_BODY}" --draft
  # `-t -d` titles the PR "-d"; it is not a draft flag.
  assert_gate "draft: -d as the --title value is not a draft" 1 \
    pr create -t -d --body-file "${UNAPPROVED}"
  assert_gate "draft: inline body still blocked" 1 \
    pr create --title t --body "inline" --draft
  assert_gate "draft: relative path still blocked" 1 \
    pr create --title t --body-file unapproved.md --draft
  # Only pr create has a draft form; an edit body still needs approval.
  assert_gate "draft: --draft on pr edit is not a draft" 1 \
    pr edit 5 --body-file "${UNAPPROVED}" --draft
  assert_gate "ready: gh pr ready on review route blocked" 1 pr ready 5
  assert_gate "ready: gh pr ready --undo passes" 0 pr ready 5 --undo
  assert_gate "ready: gh pr ready -R exempt repo passes" 0 pr ready 5 -R smartwatermelon/x
  # Exempt routes are unchanged: no lint, so findings do not block.
  assert_gate "draft: exempt repo skips lint" 0 \
    pr create --title t --body-file "${LINTBAD_BODY}" --draft -R smartwatermelon/x
  mv "${LINT}" "${LINT}.hidden"
  assert_gate "draft: gate-lint absent fails closed" 1 \
    pr create --title t --body-file "${UNAPPROVED}" --draft
  mv "${LINT}.hidden" "${LINT}"
  popd >/dev/null

  pushd "${SWM}" >/dev/null
  assert_gate "ready: gh pr ready in exempt checkout passes" 0 pr ready 5
  popd >/dev/null
  printf '%s\n' "${SHARED_RULES}" >"${GATE_RULES_FILE}"
else
  echo "SKIP: draft and ready cases — ${REAL_GATE} has no 'route' subcommand"
fi

# --- gate-review.sh absent: fails CLOSED --------------------------------------
# A redundant pair whose halves disagree about the unverifiable case is not
# redundant. Removing the gate must not turn the check into a pass.
mv "${GATE}" "${GATE}.hidden" 2>/dev/null || true
assert_gate "gate-review.sh absent fails closed" 1 pr create --title t --body-file "${BODY}"
# With no gate-review.sh there is no route, so nothing is exempt.
assert_gate "gate absent, inline body to an exempt-looking repo fails closed" 1 \
  pr create --title t --body "inline" -R smartwatermelon/x
# ...but a call with no body is still unaffected by the gate's absence.
assert_gate "gate absent, no body, still allowed" 0 pr create --title "a title"
# A SUSPENDED file cannot be read without gate-review.sh, so it must not
# suspend anything on its own.
printf '%s\n' "$(_day +1)" >"${SUSP}"
assert_gate "gate absent, SUSPENDED present, still fails closed" 1 \
  pr create --title t --body-file "${BODY}"
rm -f "${SUSP}"
mv "${GATE}.hidden" "${GATE}" 2>/dev/null || true

if [[ "${fail}" == "0" ]]; then
  echo "All approval-gate checks passed."
else
  echo "Approval-gate checks FAILED."
fi
exit "${fail}"
