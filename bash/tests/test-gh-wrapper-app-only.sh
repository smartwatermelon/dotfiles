#!/usr/bin/env bash
# gh-wrapper app-only rule (2026-11-09): an agent acts on GitHub only as a GitHub App.

# Agent (CLAUDECODE or CODEX_*), not arich-mac: no App route, a bad route or a failed mint exits before gh runs.

# Without the signal, every call acts as Andrew, routed or not. A `hostname` stub on PATH picks the host.

# KNOWN-BAD on origin/main: 16 agent cases fail (PAT used, or no rule line).
set -uo pipefail
unset CDPATH

TESTS_DIR="$(CDPATH='' cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WRAPPER="${TESTS_DIR}/../gh-wrapper.sh"

WORKDIR="$(mktemp -d "${TMPDIR:-/tmp}/gh-app-only-test.XXXXXX")"
trap 'rm -rf "${WORKDIR}"' EXIT

unset GH_TOKEN GITHUB_TOKEN GH_HOST GH_REPO CLAUDE_GH_TOKEN_LOGIN CLAUDE_GH_TOKEN_ROUTER
unset GH_TOKEN_SWM GH_TOKEN_NOS GH_TOKEN_TWM _GH_REVIEW_DONE _gh_wrapper_review_script
unset CLAUDECODE CODEX_THREAD_ID CODEX_SESSION_ID

GIT=/usr/bin/git
fail=0
_pass() { echo "  PASS: $1"; }
_fail() {
  echo "  FAIL: $1" >&2
  fail=1
}

export HOME="${WORKDIR}/home"
export XDG_CACHE_HOME="${WORKDIR}/cache"
mkdir -p "${HOME}/.config/gh" "${HOME}/neutral-cwd"
cat >"${HOME}/.config/gh/hosts.yml" <<'YAML'
github.com:
    user: twistedmelonman
    oauth_token: fake
YAML
export TMPDIR="${WORKDIR}/tmp"
mkdir -p "${TMPDIR}"

ITEM='op://Automation/test app'
ROUTES="${WORKDIR}/routes.conf"
printf 'smartwatermelon/claude-wrapper\t%s\nsmartwatermelon/broken no-tab\n' "${ITEM}" >"${ROUTES}"
CACHE_KEY="$(printf '%s' "${ITEM}" | openssl dgst -sha256 -r)"
CACHE_FILE="${XDG_CACHE_HOME}/gh-app-tokens/${CACHE_KEY%% *}"
_seed_cache() {
  mkdir -p "${CACHE_FILE%/*}"
  chmod 700 "${CACHE_FILE%/*}"
  local now
  now="$(date +%s)"
  printf '%s\nghs_app.tok-1\n' "$((now + 3000))" >"${CACHE_FILE}"
  chmod 600 "${CACHE_FILE}"
}

for repo in claude-wrapper example broken; do
  "${GIT}" init -q "${WORKDIR}/${repo}"
  "${GIT}" -C "${WORKDIR}/${repo}" remote add origin "git@github.com:smartwatermelon/${repo}.git"
done

LOG="${WORKDIR}/gh.log"
HOST_LOG="${WORKDIR}/hostname.log"
STUB_DIR="${WORKDIR}/stub-bin"
mkdir -p "${STUB_DIR}"
cat >"${STUB_DIR}/gh" <<STUB_EOF
#!/usr/bin/env bash
[[ "\$1 \$2" == "auth token" ]] && { printf 'kr-%s\n' "\${*: -1}"; exit 0; }
printf 'token=%s|%s\n' "\${GH_TOKEN:-<unset>}" "\$*" >>"${LOG}"
exit 0
STUB_EOF
# STUB_HOST names the host; STUB_HOST=fail makes hostname itself fail.
cat >"${STUB_DIR}/hostname" <<STUB_EOF
#!/usr/bin/env bash
echo ran >>"${HOST_LOG}"
[[ "\${STUB_HOST:-ASIAGO}" == fail ]] && exit 1
printf '%s\n' "\${STUB_HOST:-ASIAGO}"
STUB_EOF
# Every mint fails: only the seeded cache can supply a token.
printf '#!/usr/bin/env bash\nexit 1\n' >"${STUB_DIR}/op"
printf '#!/usr/bin/env bash\nexit 22\n' >"${STUB_DIR}/curl"
# The minter falls back to the macOS Keychain when op fails; keep it off the real one.
printf '#!/usr/bin/env bash\nexit 44\n' >"${STUB_DIR}/security"
chmod +x "${STUB_DIR}/gh" "${STUB_DIR}/hostname" "${STUB_DIR}/op" "${STUB_DIR}/curl" "${STUB_DIR}/security"

WRAP_DIR="${WORKDIR}/wrap-bin"
mkdir -p "${WRAP_DIR}"
ln -s "${WRAPPER}" "${WRAP_DIR}/gh"

FN_DRIVER="${WORKDIR}/fn-driver.sh"
{
  printf 'source %q\n' "${WRAPPER}"
  cat <<'DRIVER_EOF'
gh "$@"
DRIVER_EOF
} >"${FN_DRIVER}"

# _run MODE CWD [VAR=VALUE ...] -- ARGS: sets rc, err, calls (stub log lines), logged (token on the last call).
_run() {
  local mode="$1" cwd="$2"
  shift 2
  local -a assigns=()
  while [[ "$1" != "--" ]]; do
    assigns+=("$1")
    shift
  done
  shift
  : >"${LOG}"
  : >"${HOST_LOG}"
  local -a common=(GH_APP_ROUTES_FILE="${ROUTES}" GH_TOKEN=launch-stub GH_TOKEN_SWM=swm-stub
    GH_TOKEN_TWM=twm-stub GH_TOKEN_NOS=nos-stub ${assigns[@]+"${assigns[@]}"})
  if [[ "${mode}" == "standalone" ]]; then
    (cd "${cwd}" && env "${common[@]}" PATH="${STUB_DIR}:${PATH}" bash "${WRAPPER}" "$@") >/dev/null 2>"${WORKDIR}/err"
  else
    (cd "${cwd}" && env "${common[@]}" PATH="${WRAP_DIR}:${STUB_DIR}:${PATH}" bash "${FN_DRIVER}" "$@") \
      >/dev/null 2>"${WORKDIR}/err"
  fi
  rc=$?
  err="$(cat "${WORKDIR}/err")"
  # Count stub runs, not lines: an argument can hold a newline (a GraphQL comment).
  calls="$(grep -c '^token=' "${LOG}")"
  logged="$(grep '^token=' "${LOG}" | tail -1 | sed -E 's/^token=([^|]*)\|.*/\1/')"
}

_expect() {
  local want="$1" label="$2"
  if [[ "${rc}" -eq 0 && "${calls}" == 1 && "${logged}" == "${want}" ]]; then
    _pass "${label}"
  else
    _fail "${label}: rc=${rc} calls=${calls} token=${logged} err=${err}"
  fi
}

RULE="agents act on GitHub only as a GitHub App; this call has no App route"
_expect_refused() {
  local label="$1"
  if [[ "${rc}" -ne 0 && "${calls}" == 0 && "${err}" == *"[gh] ERROR: ${RULE}"* ]]; then
    _pass "${label}"
  else
    _fail "${label}: rc=${rc} calls=${calls} token=${logged} err=${err}"
  fi
}

CW="${WORKDIR}/claude-wrapper"
EX="${WORKDIR}/example"
BR="${WORKDIR}/broken"
NEUTRAL="${HOME}/neutral-cwd"

for mode in standalone function; do
  echo "--- ${mode} mode"
  _seed_cache

  # Andrew's shell (no agent signal): exactly the old behavior, and hostname never runs.
  _run "${mode}" "${EX}" -- pr list
  _expect swm-stub "${mode}: no agent: unrouted repo keeps GH_TOKEN_SWM"
  [[ -s "${HOST_LOG}" ]] && _fail "${mode}: no agent: hostname ran"
  _run "${mode}" "${NEUTRAL}" -- api user
  _expect launch-stub "${mode}: no agent: owner-less call keeps the launch token"
  _run "${mode}" "${NEUTRAL}" -- pr list -R twistedmelonman/example
  _expect twm-stub "${mode}: no agent: twistedmelonman keeps GH_TOKEN_TWM"
  _run "${mode}" "${CW}" -- pr list
  _expect swm-stub "${mode}: no agent: routed repo acts as Andrew, not the App"
  [[ -s "${HOST_LOG}" ]] && _fail "${mode}: no agent: hostname ran on a routed call"

  # Agent on a personal Mac: only App-routed calls run.
  _run "${mode}" "${CW}" CLAUDECODE=1 -- pr list
  _expect ghs_app.tok-1 "${mode}: agent: routed repo uses the app token"
  _run "${mode}" "${EX}" CLAUDECODE=1 -- pr list
  _expect_refused "${mode}: agent: unrouted repo is refused"
  _run "${mode}" "${NEUTRAL}" CLAUDECODE=1 -- pr list -R twistedmelonman/example
  _expect_refused "${mode}: agent: twistedmelonman (no App) is refused"
  _run "${mode}" "${NEUTRAL}" CLAUDECODE=1 -- api user
  _expect_refused "${mode}: agent: owner-less api user is refused"
  _run "${mode}" "${NEUTRAL}" CLAUDECODE=1 GH_TOKEN= -- search issues foo
  _expect_refused "${mode}: agent: owner-less search with GH_TOKEN empty is refused"
  _run "${mode}" "${EX}" CODEX_THREAD_ID=t1 -- pr list
  _expect_refused "${mode}: Codex agent: unrouted repo is refused"
  _run "${mode}" "${EX}" CLAUDECODE=1 STUB_HOST=fail -- pr list
  _expect_refused "${mode}: agent: hostname failure is treated as a personal Mac"
  _run "${mode}" "${BR}" CLAUDECODE=1 -- pr list
  _expect_refused "${mode}: agent: malformed route is refused with the rule"

  # arich-mac (either case) keeps the old agent behavior.
  _run "${mode}" "${EX}" CLAUDECODE=1 STUB_HOST=ARICH-MAC -- pr list
  _expect swm-stub "${mode}: agent on ARICH-MAC: unrouted repo keeps GH_TOKEN_SWM"
  _run "${mode}" "${NEUTRAL}" CLAUDECODE=1 STUB_HOST=arich-mac -- pr list -R twistedmelonman/example
  _expect twm-stub "${mode}: agent on arich-mac: twistedmelonman keeps GH_TOKEN_TWM"

  # No cache and op fails.
  rm -f "${CACHE_FILE}"
  _run "${mode}" "${CW}" CLAUDECODE=1 -- pr list
  _expect_refused "${mode}: agent: mint failure is refused with the rule"
  _run "${mode}" "${CW}" -- pr list
  _expect swm-stub "${mode}: no agent: a failed mint cannot matter; the App is never tried"
done

# Default identity (2026-12-07): a * line names an App for an agent's unrouted reads. Writes stay refused.
DEF_ITEM='op://Automation/default app'
DEF_ROUTES="${WORKDIR}/routes-default.conf"
BADDEF_ROUTES="${WORKDIR}/routes-default-bad.conf"
{ printf '*\t%s\n' "${DEF_ITEM}" && cat "${ROUTES}"; } >"${DEF_ROUTES}"
{ printf '*\tnot-an-item\n' && cat "${ROUTES}"; } >"${BADDEF_ROUTES}"
DEF_KEY="$(printf '%s' "${DEF_ITEM}" | openssl dgst -sha256 -r)"
DEF_CACHE="${XDG_CACHE_HOME}/gh-app-tokens/${DEF_KEY%% *}"
_seed_def_cache() {
  _seed_cache
  printf '%s\nghs_def.tok-1\n' "$(($(date +%s) + 3000))" >"${DEF_CACHE}"
  chmod 600 "${DEF_CACHE}"
}
QFILE="${WORKDIR}/query.graphql"
printf 'query { viewer { login } }\n' >"${QFILE}"
printf '{"query":"query { viewer { login } }"}\n' >"${QFILE}.json"
NOTICE="using the default App identity, reads only."

# _expect_default LABEL WHO: ran once with the default token and printed one notice naming WHO.
_expect_default() {
  local label="$1" who="$2" n
  n="$(grep -c "${NOTICE}" <<<"${err}")"
  if [[ "${rc}" -eq 0 && "${calls}" == 1 && "${logged}" == ghs_def.tok-1 && "${n}" == 1
    && "${err}" == *"[gh] No App route for ${who}; ${NOTICE}"* ]]; then
    _pass "${label}"
  else
    _fail "${label}: rc=${rc} calls=${calls} token=${logged} notices=${n} err=${err}"
  fi
}
_expect_write_refused() {
  local label="$1"
  if [[ "${rc}" -ne 0 && "${calls}" == 0 && "${err}" == *"has no App route, and the default identity is read-only"*
    && "${err}" == *"[gh] Ask Andrew to run it."* && "${err}" != *"${NOTICE}"* ]]; then
    _pass "${label}"
  else
    _fail "${label}: rc=${rc} calls=${calls} token=${logged} err=${err}"
  fi
}
# The default identity serves github.com only: another host is refused before gh runs.
_expect_host_refused() {
  local label="$1"
  if [[ "${rc}" -ne 0 && "${calls}" == 0 && "${err}" == *"the default identity serves github.com only"*
    && "${err}" != *"${NOTICE}"* ]]; then
    _pass "${label}"
  else
    _fail "${label}: rc=${rc} calls=${calls} token=${logged} err=${err}"
  fi
}

for mode in standalone function; do
  echo "--- ${mode} mode: default identity"
  _seed_def_cache
  D=(CLAUDECODE=1 GH_APP_ROUTES_FILE="${DEF_ROUTES}")

  # Reads fall back to the default App.
  _run "${mode}" "${EX}" "${D[@]}" -- pr list
  _expect_default "${mode}: unrouted read uses the default App" smartwatermelon
  _run "${mode}" "${EX}" "${D[@]}" -- pr view 5 --json title
  _expect_default "${mode}: unrouted pr view uses the default App" smartwatermelon
  _run "${mode}" "${NEUTRAL}" "${D[@]}" -- pr list -R twistedmelonman/example
  _expect_default "${mode}: twistedmelonman read uses the default App" twistedmelonman
  _run "${mode}" "${NEUTRAL}" "${D[@]}" -- api repos/obra/superpowers/pulls
  _expect_default "${mode}: api GET with no fields is a read" obra
  _run "${mode}" "${NEUTRAL}" "${D[@]}" -- api -X GET repos/obra/superpowers/pulls -f state=open
  _expect_default "${mode}: api -X GET with -f is a read" obra
  _run "${mode}" "${NEUTRAL}" "${D[@]}" -- api -XGET repos/obra/superpowers/pulls -F per_page=5
  _expect_default "${mode}: api -XGET with -F is a read" obra
  _run "${mode}" "${NEUTRAL}" "${D[@]}" -- api --method=get repos/obra/superpowers/pulls --raw-field state=open
  _expect_default "${mode}: api --method=get is a read" obra
  _run "${mode}" "${NEUTRAL}" "${D[@]}" -- search issues foo
  _expect_default "${mode}: owner-less search uses the default App" "this call"
  _run "${mode}" "${NEUTRAL}" "${D[@]}" -- api rate_limit
  _expect_default "${mode}: owner-less api rate_limit uses the default App" "this call"
  _run "${mode}" "${NEUTRAL}" "${D[@]}" -- api graphql -f query='query { viewer { login } }'
  _expect_default "${mode}: GraphQL query is a read" "this call"
  _run "${mode}" "${NEUTRAL}" "${D[@]}" -- api -H 'X-A: b' graphql -f query='  # list
{ viewer { login } }'
  _expect_default "${mode}: GraphQL shorthand query after a comment is a read" "this call"

  # Writes are refused before gh runs.
  _run "${mode}" "${EX}" "${D[@]}" -- issue comment 5 --body hi
  _expect_write_refused "${mode}: unrouted issue comment is refused"
  _run "${mode}" "${EX}" "${D[@]}" -- browse
  _expect_write_refused "${mode}: browse is not a read"
  _run "${mode}" "${NEUTRAL}" "${D[@]}" -- pr --web view 5 -R obra/superpowers
  _expect_write_refused "${mode}: a flag before the verb is not a read"
  _run "${mode}" "${NEUTRAL}" "${D[@]}" -- api repos/obra/superpowers/issues -f title=x
  _expect_write_refused "${mode}: api -f with no method is a write (implicit POST)"
  _run "${mode}" "${NEUTRAL}" "${D[@]}" -- api repos/obra/superpowers/issues --input "${QFILE}.json"
  _expect_write_refused "${mode}: api --input is a write"
  _run "${mode}" "${NEUTRAL}" "${D[@]}" -- api -X GET -X POST repos/obra/superpowers/issues
  _expect_write_refused "${mode}: any non-GET method is a write"
  _run "${mode}" "${NEUTRAL}" "${D[@]}" -- api -iXPOST repos/obra/superpowers/issues
  _expect_write_refused "${mode}: a flag cluster hiding -X is a write"
  _run "${mode}" "${NEUTRAL}" "${D[@]}" -- api https://example.com/repos/obra/superpowers/pulls
  _expect_host_refused "${mode}: api to a full URL off api.github.com is refused"
  _run "${mode}" "${NEUTRAL}" "${D[@]}" -- api --hostname ghe.example.com repos/obra/superpowers/pulls
  _expect_write_refused "${mode}: api --hostname is refused"
  _run "${mode}" "${NEUTRAL}" "${D[@]}" -- api https://api.github.com/rate_limit
  _expect_default "${mode}: api to a full api.github.com URL is a read" "this call"
  _run "${mode}" "${NEUTRAL}" "${D[@]}" -- api --method DELETE notifications
  _expect_write_refused "${mode}: owner-less api DELETE is refused"
  _run "${mode}" "${NEUTRAL}" "${D[@]}" -- api graphql -f query='mutation { addStar(input: {}) { clientMutationId } }'
  _expect_write_refused "${mode}: GraphQL mutation is refused"
  _run "${mode}" "${NEUTRAL}" "${D[@]}" -- api graphql -f query='  # hi
  mutation{ a }'
  _expect_write_refused "${mode}: GraphQL mutation after a comment is refused"
  _run "${mode}" "${NEUTRAL}" "${D[@]}" -- api graphql -f query='query Q { a } mutation M { b }' -f operationName=M
  _expect_write_refused "${mode}: GraphQL document holding a mutation is refused"
  _run "${mode}" "${NEUTRAL}" "${D[@]}" -- api graphql -X GET -f query='mutation { a }'
  _expect_write_refused "${mode}: GraphQL mutation with -X GET is refused"
  _run "${mode}" "${NEUTRAL}" "${D[@]}" -- api graphql --input "${QFILE}.json"
  _expect_write_refused "${mode}: GraphQL --input is refused"
  _run "${mode}" "${NEUTRAL}" "${D[@]}" -- api graphql -F query=@"${QFILE}"
  _expect_write_refused "${mode}: GraphQL query from a file is refused"
  _run "${mode}" "${NEUTRAL}" "${D[@]}" -- api graphql -f query='{ a }' -f query='mutation { b }'
  _expect_write_refused "${mode}: two GraphQL query fields are refused"
  _run "${mode}" "${NEUTRAL}" "${D[@]}" -- api graphql -f query='{ a }' -f=query='mutation { b }'
  _expect_write_refused "${mode}: a -f=key=value field is refused"

  # gh takes the GraphQL path only for the exact endpoint `graphql`; anything else is REST, where fields mean POST.
  _run "${mode}" "${NEUTRAL}" "${D[@]}" -- api 'repos/obra/superpowers/issues#/graphql' -f query='{ a }' -f title=x
  _expect_write_refused "${mode}: a #/graphql fragment on issues is a write"
  _run "${mode}" "${NEUTRAL}" "${D[@]}" -- api 'repos/obra/superpowers/actions/workflows/ci.yml/dispatches#/graphql' \
    -f query='{ a }' -f ref=main
  _expect_write_refused "${mode}: a #/graphql fragment on workflow dispatches is a write"
  _run "${mode}" "${NEUTRAL}" "${D[@]}" -- api 'repos/obra/superpowers/forks#/graphql' -f query='{ a }'
  _expect_write_refused "${mode}: a #/graphql fragment on forks is a write"
  _run "${mode}" "${NEUTRAL}" "${D[@]}" -- api 'repos/twistedmelonman/example/issues#/graphql' -f query='{ a }' -f title=x
  _expect_write_refused "${mode}: a #/graphql fragment on an unrouted owner is a write"
  _run "${mode}" "${NEUTRAL}" "${D[@]}" -- api -X GET 'repos/obra/superpowers/issues#x'
  _expect_write_refused "${mode}: any endpoint holding # is refused"
  _run "${mode}" "${NEUTRAL}" "${D[@]}" -- api repos/obra/superpowers/graphql -f query='{ a }' -f title=x
  _expect_write_refused "${mode}: a repos/o/r/graphql suffix is REST, so a write"
  _run "${mode}" "${NEUTRAL}" "${D[@]}" -- api -X GET repos/obra/superpowers/../../rate_limit
  _expect_write_refused "${mode}: an endpoint holding .. is refused"
  _run "${mode}" "${NEUTRAL}" "${D[@]}" -- api -X GET 'repos/obra/superpowers/%2E%2E/x'
  _expect_write_refused "${mode}: an endpoint holding an encoded .. is refused"
  for ep in GraphQL graphql/ /graphql https://api.github.com/graphql; do
    _run "${mode}" "${NEUTRAL}" "${D[@]}" -- api "${ep}" -f query='{ a }'
    _expect_write_refused "${mode}: endpoint ${ep} is not gh's GraphQL path, so a write"
  done
  _run "${mode}" "${NEUTRAL}" "${D[@]}" -- api -X=POST repos/obra/superpowers/issues
  _expect_write_refused "${mode}: -X=POST is a write"
  _run "${mode}" "${NEUTRAL}" "${D[@]}" -- api --method=post repos/obra/superpowers/issues
  _expect_write_refused "${mode}: --method=post is a write"
  _run "${mode}" "${NEUTRAL}" "${D[@]}" -- api graphql -f query="query(\$n: Int) { viewer { login } }" -F n=5
  _expect_default "${mode}: a GraphQL query with a variable is a read" "this call"

  # Host: the default identity serves github.com only.
  _run "${mode}" "${NEUTRAL}" "${D[@]}" GH_HOST=ghe.example.com -- pr list -R obra/superpowers
  _expect_host_refused "${mode}: GH_HOST off github.com is refused"
  _run "${mode}" "${NEUTRAL}" "${D[@]}" GH_HOST=GitHub.com -- pr list -R obra/superpowers
  _expect_default "${mode}: GH_HOST=GitHub.com is a read" obra
  _run "${mode}" "${NEUTRAL}" "${D[@]}" -- pr list -R ghe.example.com/obra/superpowers
  _expect_host_refused "${mode}: -R HOST/OWNER/REPO off github.com is refused"
  _run "${mode}" "${NEUTRAL}" "${D[@]}" -- pr list --repo=https://acme.ghe.com/obra/superpowers
  _expect_host_refused "${mode}: --repo=https://HOST/... is refused"
  _run "${mode}" "${NEUTRAL}" "${D[@]}" -- repo view acme.ghe.com/obra/superpowers
  _expect_host_refused "${mode}: a positional HOST/OWNER/REPO is refused"
  _run "${mode}" "${NEUTRAL}" "${D[@]}" -- pr view https://acme.ghe.com/obra/superpowers/pull/1
  _expect_host_refused "${mode}: a PR URL on another host is refused"
  for spec in https://acme.ghe.com/obra/superpowers git@acme.ghe.com:obra/superpowers.git \
    ssh://git@acme.ghe.com/obra/superpowers github.localhost/obra/superpowers; do
    _run "${mode}" "${NEUTRAL}" "${D[@]}" -- repo clone "${spec}"
    _expect_host_refused "${mode}: repo clone ${spec} is refused"
  done
  _run "${mode}" "${NEUTRAL}" "${D[@]}" -- pr view -- https://acme.ghe.com/obra/superpowers/pull/1
  _expect_host_refused "${mode}: a URL on another host after -- is refused"
  _run "${mode}" "${NEUTRAL}" "${D[@]}" -- search issues 'cc @user: please look'
  _expect_default "${mode}: free text with @name: is not a host" "this call"
  _run "${mode}" "${NEUTRAL}" "${D[@]}" -- repo clone https://github.com/obra/superpowers
  _expect_default "${mode}: repo clone of a github.com URL is a read" obra

  # The other read verbs, through the stub.
  _run "${mode}" "${NEUTRAL}" "${D[@]}" -- repo clone obra/superpowers
  _expect_default "${mode}: repo clone is a read" obra
  _run "${mode}" "${NEUTRAL}" "${D[@]}" -- release download v1 -R obra/superpowers
  _expect_default "${mode}: release download is a read" obra
  _run "${mode}" "${NEUTRAL}" "${D[@]}" -- run watch 5 -R obra/superpowers
  _expect_default "${mode}: run watch is a read" obra

  # Andrew's shell: a * line changes nothing, for a read or a write.
  _run "${mode}" "${EX}" GH_APP_ROUTES_FILE="${DEF_ROUTES}" -- pr list
  _expect swm-stub "${mode}: no agent: a * line leaves a read on the PAT"
  [[ "${err}" == *"${NOTICE}"* ]] && _fail "${mode}: no agent: read printed the default notice"
  _run "${mode}" "${EX}" GH_APP_ROUTES_FILE="${DEF_ROUTES}" -- run rerun 5
  _expect swm-stub "${mode}: no agent: a * line leaves a write on the PAT"

  # Routed owners are unaffected: their own App, reads and writes, no notice.
  _run "${mode}" "${CW}" "${D[@]}" -- run rerun 5
  _expect ghs_app.tok-1 "${mode}: routed write still uses its own App"
  [[ "${err}" == *"${NOTICE}"* ]] && _fail "${mode}: routed write printed the default notice"
  _run "${mode}" "${CW}" "${D[@]}" -- pr list
  _expect ghs_app.tok-1 "${mode}: routed read still uses its own App"
  _run "${mode}" "${BR}" "${D[@]}" -- pr list
  _expect_refused "${mode}: a malformed route is still refused, not defaulted"
  _run "${mode}" "${EX}" "${D[@]}" STUB_HOST=arich-mac -- pr list
  _expect swm-stub "${mode}: arich-mac keeps its old agent behavior"

  # No * line: today's refusal, byte for byte.
  _run "${mode}" "${EX}" CLAUDECODE=1 -- pr list
  want="[gh] ERROR: agents act on GitHub only as a GitHub App; this call has no App route (no gh-app-routes.conf line matches this smartwatermelon target).
[gh] Refusing: no fallback to GH_TOKEN, GH_TOKEN_NOS/SWM/TWM, GITHUB_TOKEN or the gh keyring.
[gh] Fix: target a repo routed in gh-app-routes.conf with -R OWNER/REPO, or ask Andrew to run it."
  if [[ "${rc}" -ne 0 && "${calls}" == 0 && "${err}" == "${want}" ]]; then
    _pass "${mode}: no * line gives today's refusal byte for byte"
  else
    _fail "${mode}: no * line: rc=${rc} calls=${calls} err=${err}"
  fi
  _run "${mode}" "${NEUTRAL}" CLAUDECODE=1 -- api repos/obra/superpowers/pulls
  if [[ "${rc}" -ne 0 && "${calls}" == 0 && "${err}" == *"repos/OWNER/REPO"* && "${err}" != *"with -R OWNER/REPO"* ]]; then
    _pass "${mode}: the api refusal gives advice that works for gh api"
  else
    _fail "${mode}: api advice: rc=${rc} err=${err}"
  fi

  # A malformed * line and a failed default mint fail closed.
  _run "${mode}" "${EX}" CLAUDECODE=1 GH_APP_ROUTES_FILE="${BADDEF_ROUTES}" -- pr list
  _expect_refused "${mode}: a malformed * line is refused"
  rm -f "${DEF_CACHE}"
  _run "${mode}" "${EX}" "${D[@]}" -- pr list
  _expect_refused "${mode}: a failed default mint is refused"
done

exit "${fail}"
