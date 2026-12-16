#!/usr/bin/env bash
# git-wrapper routed reads (dev-env#277 A1): an agent's fetch, pull, clone and ls-remote of a routed repo go over HTTPS as the App.

# Stub git logs each network call and runs a real `git credential fill` with the wrapper's -c options. Nothing leaves the machine.

# KNOWN-BAD on origin/main: every routed case fails (plain SSH read, no App credential).
set -uo pipefail
unset CDPATH

TESTS_DIR="$(CDPATH='' cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WRAPPER="${TESTS_DIR}/../git-wrapper.sh"
# Inherited repo-selection variables (GIT_DIR from a hook, say) would aim fixture writes at a real repo (dotfiles#239).
while IFS= read -r v; do [[ -n "${v}" ]] && unset "${v}"; done < <(/usr/bin/git rev-parse --local-env-vars)

WORKDIR="$(mktemp -d "${TMPDIR:-/tmp}/git-app-read-test.XXXXXX")"
trap 'rm -rf "${WORKDIR}"' EXIT

REAL_GIT=/usr/bin/git
fail=0
_pass() { echo "  PASS: $1"; }
_fail() {
  echo "  FAIL: $1" >&2
  fail=1
}

export HOME="${WORKDIR}/home"
export XDG_CACHE_HOME="${WORKDIR}/cache"
export TMPDIR="${WORKDIR}/tmp"
export GIT_CONFIG_NOSYSTEM=1
mkdir -p "${HOME}/neutral" "${TMPDIR}"
unset GIT_ASKPASS SSH_ASKPASS GIT_TERMINAL_PROMPT _GIT_WRAPPER_ACTIVE
unset CLAUDECODE CODEX_THREAD_ID CODEX_SESSION_ID
# A URL-scoped personal helper, as osxkeychain could be: the wrapper's reset must silence it too.
cat >"${HOME}/.gitconfig" <<'GITCONFIG_EOF'
[credential "https://github.com"]
	helper = "!f() { echo username=me; echo password=personal; }; f"
[alias]
	fp = fetch --prune
GITCONFIG_EOF

ITEM='op://Automation/test app'
ITEM2='op://Automation/other app'
export GH_APP_ROUTES_FILE="${WORKDIR}/routes.conf"
printf 'smartwatermelon/*\t%s\notherorg/tool\t%s\nsmartwatermelon/broken no-tab\n*\t%s\n' \
  "${ITEM}" "${ITEM2}" "${ITEM}" >"${GH_APP_ROUTES_FILE}"
# Built in two parts so secret scanners skip the fake.
TOK="ghs_read"".tok-3"
TOK2="ghs_read"".tok-4"
_cache_file() {
  local key
  key="$(printf '%s' "$1" | openssl dgst -sha256 -r)"
  printf '%s/gh-app-tokens/%s\n' "${XDG_CACHE_HOME}" "${key%% *}"
}
CACHE_FILE="$(_cache_file "${ITEM}")"
CACHE_FILE2="$(_cache_file "${ITEM2}")"
_seed_cache() {
  local now
  now="$(date +%s)"
  mkdir -p "${CACHE_FILE%/*}"
  chmod 700 "${CACHE_FILE%/*}"
  printf '%s\n%s\n' "$((now + 3000))" "${TOK}" >"${CACHE_FILE}"
  printf '%s\n%s\n' "$((now + 3000))" "${TOK2}" >"${CACHE_FILE2}"
  chmod 600 "${CACHE_FILE}" "${CACHE_FILE2}"
}

# The stub intercepts only network subcommands; everything else (config, ls-remote --get-url) is the real git.
LOG="${WORKDIR}/read.log"
STUB_DIR="${WORKDIR}/stub-bin"
mkdir -p "${STUB_DIR}"
cat >"${STUB_DIR}/git" <<STUB_EOF
#!/usr/bin/env bash
orig=("\$@")
cfg=()
dir=.
while [[ "\${1:-}" == -c || "\${1:-}" == -C ]]; do
  if [[ "\$1" == -c ]]; then cfg+=(-c "\$2"); else dir="\$2"; fi
  shift 2
done
net=0
case "\${1:-} \${2:-}" in
  "fetch "* | "fp "* | "pull "* | "clone "* | "remote update"* | "submodule update"*) net=1 ;;
  "ls-remote "*) [[ " \$* " == *" --get-url "* ]] || net=1 ;;
  *) ;;
esac
((net == 1)) || exec ${REAL_GIT} "\${orig[@]}"
printf 'argv=%s\n' "\${orig[*]}" >>"${LOG}"
printf 'env=prompt:%s askpass:[%s]\n' "\${GIT_TERMINAL_PROMPT-unset}" "\${GIT_ASKPASS-unset}" >>"${LOG}"
for p in \${STUB_PATHS:-smartwatermelon/claude-wrapper.git}; do
  pw="\$(printf 'protocol=https\nhost=github.com\npath=%s\n\n' "\${p}" \
    | GIT_TERMINAL_PROMPT=0 ${REAL_GIT} \${cfg[@]+"\${cfg[@]}"} credential fill 2>/dev/null | sed -n 's/^password=//p')"
  echo "cred[\${p}]=\${pw}" >>"${LOG}"
done
for u in \${STUB_URLS:-}; do
  echo "url[\${u}]=\$(cd "\${dir}" && ${REAL_GIT} \${cfg[@]+"\${cfg[@]}"} ls-remote --get-url "\${u}")" >>"${LOG}"
done
# What a real ls-remote prints, so the test can see the wrapper adds nothing to stdout.
[[ "\$1" == ls-remote ]] && printf '0123abcd\tHEAD\n'
exit 0
STUB_EOF
printf '#!/usr/bin/env bash\nexit 1\n' >"${STUB_DIR}/op"
printf '#!/usr/bin/env bash\nexit 6\n' >"${STUB_DIR}/curl"
# The minter falls back to the macOS Keychain when op fails; keep it off the real one.
printf '#!/usr/bin/env bash\nexit 44\n' >"${STUB_DIR}/security"
cat >"${STUB_DIR}/hostname" <<'STUB_EOF'
#!/usr/bin/env bash
printf '%s\n' "${STUB_HOST:-ASIAGO}"
STUB_EOF
# ssh stub (ssh -G only): a github-* alias has HostName github.com; any other host is itself. Never the real ~/.ssh/config.
cat >"${STUB_DIR}/ssh" <<'STUB_EOF'
#!/usr/bin/env bash
[[ "$1" == -G ]] || exit 255
h="$2"
[[ "${h}" == -- ]] && h="$3"
case "${h}" in github-*) echo "hostname github.com" ;; *) echo "hostname ${h}" ;; esac
STUB_EOF
chmod +x "${STUB_DIR}"/*

DRIVER="${WORKDIR}/driver.sh"
{
  printf 'source %q\n' "${WRAPPER}"
  cat <<'DRIVER_EOF'
git "$@"
DRIVER_EOF
} >"${DRIVER}"

R_URL=git@github.com:smartwatermelon/claude-wrapper.git
APP_URL=https://github.com/smartwatermelon/claude-wrapper.git
_mkrepo() {
  "${REAL_GIT}" init -q "${WORKDIR}/$1"
  "${REAL_GIT}" -C "${WORKDIR}/$1" remote add origin "$2"
}
_mkrepo routed "${R_URL}"
"${REAL_GIT}" -C "${WORKDIR}/routed" remote add upstream git@github.com:thirdparty/example.git
"${REAL_GIT}" -C "${WORKDIR}/routed" remote add tool git@github.com:otherorg/tool.git
"${REAL_GIT}" -C "${WORKDIR}/routed" config submodule.lib.url git@github.com:smartwatermelon/lib.git
_mkrepo sshalias git@github-alias:SmartWatermelon/claude-wrapper.git
_mkrepo httpsurl https://github.com/smartwatermelon/claude-wrapper.git
"${REAL_GIT}" -C "${WORKDIR}/httpsurl" config url.ssh://elsewhere/.insteadOf https://github.com/
_mkrepo unrouted git@github.com:twistedmelonman/example.git
_mkrepo gitlab git@gitlab.com:smartwatermelon/claude-wrapper.git
"${REAL_GIT}" init -q --bare "${WORKDIR}/bare.git"
_mkrepo local "${WORKDIR}/bare.git"
_mkrepo broken git@github.com:smartwatermelon/broken.git
_mkrepo gitmodules "${R_URL}"
printf '[submodule "mod"]\n\tpath = mod\n\turl = git@github.com:smartwatermelon/mod.git\n' >"${WORKDIR}/gitmodules/.gitmodules"

# _run BASH CWD [VAR=VALUE ...] -- ARGS: sets rc, out, err, log (the stub's network log).
_run() {
  local sh="$1" cwd="$2"
  shift 2
  local -a assigns=()
  while [[ "$1" != "--" ]]; do
    assigns+=("$1")
    shift
  done
  shift
  : >"${LOG}"
  (cd "${cwd}" && env ${assigns[@]+"${assigns[@]}"} PATH="${STUB_DIR}:${PATH}" "${sh}" "${DRIVER}" "$@") \
    >"${WORKDIR}/out" 2>"${WORKDIR}/err"
  rc=$?
  out="$(cat "${WORKDIR}/out")"
  err="$(cat "${WORKDIR}/err")"
  log="$(cat "${LOG}")"
}

# _expect_app LABEL: rc 0, repo-scoped App helper after a reset, prompts off, token only via the helper, never in argv/stdout/stderr.
RK="credential.${APP_URL}"
_expect_app() {
  local label="$1" argv="${log%%$'\n'*}"
  if [[ "${rc}" -eq 0 && "${argv}" == *" -c ${RK}.helper= -c ${RK}.helper=!"* && "${argv}" == *" -c ${RK}.useHttpPath=true "*
    && "${log}" == *"cred[smartwatermelon/claude-wrapper.git]=${TOK}"* && "${log}" == *"prompt:0 askpass:[]"*
    && "${argv}" != *" credential.helper="* && "${err}" == *"as the GitHub App over HTTPS"*
    && "${argv}" != *"${TOK}"* && "${out}" != *"${TOK}"* && "${err}" != *"${TOK}"* ]]; then
    _pass "${label}"
  else
    _fail "${label}: rc=${rc} log=${log} err=${err}"
  fi
}
# _expect_plain LABEL ARGV: git ran exactly as called, with no App config or message.
_expect_plain() {
  local label="$1" want="$2"
  if [[ "${rc}" -eq 0 && "${log}" == "argv=${want}"$'\n'* && "${err}" != *"GitHub App"* ]]; then
    _pass "${label}"
  else
    _fail "${label}: rc=${rc} log=${log} err=${err}"
  fi
}
_has() {
  local label="$1" want="$2"
  if [[ "${log}" == *"${want}"* ]]; then _pass "${label}"; else _fail "${label}: want [${want}] in log=${log}"; fi
}

A=CLAUDECODE=1
BASHES=("${BASH}")
[[ -x /bin/bash && "${BASH}" != /bin/bash ]] && BASHES+=(/bin/bash)
for sh in "${BASHES[@]}"; do
  ver="$("${sh}" -c "echo \${BASH_VERSION}")"
  echo "--- ${sh} (${ver})"
  _seed_cache
  before="$("${REAL_GIT}" -C "${WORKDIR}/routed" config --list --local)"

  _run "${sh}" "${WORKDIR}/routed" "${A}" STUB_URLS="${R_URL} origin" -- fetch
  _expect_app "${ver}: fetch on a routed SSH repo goes as the App"
  _has "${ver}: fetch: origin rewrites to HTTPS" "url[origin]=${APP_URL}"
  after="$("${REAL_GIT}" -C "${WORKDIR}/routed" config --list --local)"
  if [[ "${before}" == "${after}" ]]; then _pass "${ver}: repo config unchanged"; else _fail "${ver}: config changed: ${after}"; fi
  _run "${sh}" "${HOME}/neutral" "${A}" STUB_URLS=origin -- -C "${WORKDIR}/routed" fetch
  _expect_app "${ver}: git -C <dir> fetch is routed"
  _run "${sh}" "${WORKDIR}/routed" "${A}" -- fetch origin main:refs/remotes/origin/main
  _expect_app "${ver}: fetch <remote> <refspec> is routed"
  _run "${sh}" "${WORKDIR}/routed" "${A}" STUB_URLS="origin upstream tool" \
    STUB_PATHS="smartwatermelon/claude-wrapper.git otherorg/tool.git thirdparty/example.git" -- fetch --all
  _expect_app "${ver}: fetch --all is routed"
  _has "${ver}: fetch --all: unrouted remote keeps SSH" "url[upstream]=git@github.com:thirdparty/example.git"
  _has "${ver}: fetch --all: second owner's remote rewrites" "url[tool]=https://github.com/otherorg/tool.git"
  _has "${ver}: fetch --all: second owner gets its own App token" "cred[otherorg/tool.git]=${TOK2}"
  _has "${ver}: fetch --all: unrouted repo keeps Andrew's own helper, no App token" "cred[thirdparty/example.git]=personal"
  _run "${sh}" "${WORKDIR}/routed" "${A}" -- pull --ff-only
  _expect_app "${ver}: pull --ff-only is routed"
  _run "${sh}" "${WORKDIR}/routed" "${A}" -- fetch --depth 1 origin
  _expect_app "${ver}: fetch --depth 1 origin: the option value is not read as the repository"
  _run "${sh}" "${WORKDIR}/routed" "${A}" -- remote update
  _expect_app "${ver}: remote update is routed"
  _run "${sh}" "${WORKDIR}/routed" "${A}" -- fp
  _expect_app "${ver}: an alias that expands to fetch is routed"
  _run "${sh}" "${WORKDIR}/routed" "${A}" STUB_URLS=git@github.com:smartwatermelon/lib.git -- submodule update
  _expect_app "${ver}: submodule update is routed"
  _has "${ver}: submodule URL rewrites" "url[git@github.com:smartwatermelon/lib.git]=https://github.com/smartwatermelon/lib.git"
  _run "${sh}" "${WORKDIR}/gitmodules" "${A}" STUB_URLS=git@github.com:smartwatermelon/mod.git -- submodule update --init
  _expect_app "${ver}: submodule update --init routes a URL that is only in .gitmodules"
  _has "${ver}: .gitmodules URL rewrites" "url[git@github.com:smartwatermelon/mod.git]=https://github.com/smartwatermelon/mod.git"
  _run "${sh}" "${WORKDIR}/routed" "${A}" -- fetch --recurse-submodules
  _expect_app "${ver}: fetch --recurse-submodules is routed"
  _run "${sh}" "${WORKDIR}/routed" "${A}" STUB_URLS=origin -- ls-remote origin
  _expect_app "${ver}: ls-remote origin is routed"
  if [[ "${out}" == $'0123abcd\tHEAD' ]]; then _pass "${ver}: ls-remote stdout passes through unchanged"; else _fail "${ver}: stdout=[${out}]"; fi
  _run "${sh}" "${HOME}/neutral" "${A}" STUB_URLS="${R_URL}" -- ls-remote "${R_URL}"
  _expect_app "${ver}: ls-remote <url> outside a repo is routed"
  _has "${ver}: ls-remote <url> rewrites" "url[${R_URL}]=${APP_URL}"
  _run "${sh}" "${HOME}/neutral" "${A}" STUB_URLS="${R_URL}" -- clone "${R_URL}" dest
  _expect_app "${ver}: clone <ssh url> <dir> is routed by the URL's owner"
  _run "${sh}" "${WORKDIR}/sshalias" "${A}" -- fetch
  _expect_app "${ver}: ~/.ssh/config alias of github.com is routed"
  _run "${sh}" "${WORKDIR}/routed" CODEX_SESSION_ID=s1 -- fetch
  _expect_app "${ver}: Codex agent fetch is routed"
  _run "${sh}" "${WORKDIR}/routed" "${A}" STUB_HOST=arich-mac -- fetch
  _expect_app "${ver}: agent on arich-mac is routed, as push is"

  # Not routed: Andrew's shell, unrouted owners, other hosts, local paths, offline remote subcommands.
  _run "${sh}" "${WORKDIR}/routed" -- fetch
  _expect_plain "${ver}: no agent: fetch runs unchanged" "fetch"
  _run "${sh}" "${HOME}/neutral" -- clone "${R_URL}" dest
  _expect_plain "${ver}: no agent: clone runs unchanged" "clone ${R_URL} dest"
  _run "${sh}" "${WORKDIR}/unrouted" "${A}" -- fetch
  _expect_plain "${ver}: agent: unrouted owner fetch keeps SSH" "fetch"
  _run "${sh}" "${HOME}/neutral" "${A}" -- clone git@github.com:thirdparty/example.git dest
  _expect_plain "${ver}: agent: unrouted owner clone keeps SSH" "clone git@github.com:thirdparty/example.git dest"
  _run "${sh}" "${WORKDIR}/gitlab" "${A}" -- fetch
  _expect_plain "${ver}: agent: non-GitHub remote untouched" "fetch"
  _run "${sh}" "${WORKDIR}/local" "${A}" -- pull --ff-only
  _expect_plain "${ver}: agent: local-path remote untouched" "pull --ff-only"
  _run "${sh}" "${WORKDIR}/routed" "${A}" -- status --short
  if [[ "${rc}" -eq 0 && -z "${log}" && "${err}" != *"GitHub App"* ]]; then
    _pass "${ver}: agent: non-network commands untouched"
  else
    _fail "${ver}: status: rc=${rc} log=${log} err=${err}"
  fi

  # Fail closed: a routed read that cannot be made as the App never falls back to SSH.
  _run "${sh}" "${WORKDIR}/httpsurl" "${A}" -- fetch
  if [[ "${rc}" -ne 0 && -z "${log}" && "${err}" == *"did not rewrite to https://github.com"* ]]; then
    _pass "${ver}: a user insteadOf that moves a routed URL off github.com refuses"
  else
    _fail "${ver}: insteadOf: rc=${rc} log=${log} err=${err}"
  fi
  _run "${sh}" "${WORKDIR}/broken" "${A}" -- fetch
  if [[ "${rc}" -ne 0 && -z "${log}" && "${err}" == *"malformed"* ]]; then _pass "${ver}: malformed route refuses"; else _fail "${ver}: broken: rc=${rc} err=${err}"; fi
  rm -f "${CACHE_FILE}" "${CACHE_FILE2}"
  _run "${sh}" "${WORKDIR}/routed" "${A}" -- remote -v
  if [[ "${rc}" -eq 0 && -z "${log}" && "${err}" != *"GitHub App"* ]]; then
    _pass "${ver}: remote -v needs no token"
  else
    _fail "${ver}: remote -v: rc=${rc} err=${err}"
  fi
  # With no token to mint, these must still run: none of them reads a routed repo.
  for cmd in "ls-remote --get-url origin" "fetch git@github.com:thirdparty/example.git" "fetch ${WORKDIR}/bare.git" "fetch ."; do
    read -r -a words <<<"${cmd}"
    _run "${sh}" "${HOME}/neutral" "${A}" -- -C "${WORKDIR}/routed" "${words[@]}"
    if [[ "${rc}" -eq 0 && "${err}" != *"GitHub App"* && "${log}" != *"credential."* ]]; then
      _pass "${ver}: ${cmd%% /*} in a routed repo needs no token"
    else
      _fail "${ver}: ${cmd}: rc=${rc} log=${log} err=${err}"
    fi
  done
  for cmd in fetch "ls-remote origin" "clone ${R_URL} dest"; do
    read -r -a words <<<"${cmd}"
    _run "${sh}" "${HOME}/neutral" "${A}" -- -C "${WORKDIR}/routed" "${words[@]}"
    if [[ "${rc}" -ne 0 && -z "${log}" && "${err}" == *"Failing closed"* ]]; then
      _pass "${ver}: mint failure refuses ${cmd%% *} (no SSH fallback)"
    else
      _fail "${ver}: mint failure ${cmd}: rc=${rc} log=${log} err=${err}"
    fi
  done
done

exit "${fail}"
