#!/usr/bin/env bash
# git-wrapper agent reads (dev-env#277 A1): a routed owner's or repo's GitHub reads go over HTTPS as the App, never SSH.

# Real git, but GIT_ALLOW_PROTOCOL=file:ssh and a fake ssh: an https read dies before connecting, so nothing leaves the machine.

# "transport 'https' not allowed" in stderr proves git chose HTTPS; the fake ssh logs every SSH connection git tried.

# KNOWN-BAD on origin/main: every routed case fails (git connects over SSH).
set -uo pipefail
unset CDPATH

TESTS_DIR="$(CDPATH='' cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
WRAPPER="${TESTS_DIR}/../git-wrapper.sh"
# Inherited repo-selection variables (GIT_DIR from a hook, say) would aim fixture writes at a real repo (dotfiles#239).
while IFS= read -r v; do [[ -n "${v}" ]] && unset "${v}"; done < <(/usr/bin/git rev-parse --local-env-vars)

WORKDIR="$(mktemp -d "${TMPDIR:-/tmp}/git-app-read-test.XXXXXX")"
trap 'rm -rf "${WORKDIR}"' EXIT

G=/usr/bin/git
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
# The network fence for every git in this test, children and !-aliases included.
export GIT_ALLOW_PROTOCOL=file:ssh
mkdir -p "${HOME}/neutral" "${TMPDIR}"
unset GIT_ASKPASS SSH_ASKPASS GIT_TERMINAL_PROMPT GIT_SSH _GIT_WRAPPER_ACTIVE
unset CLAUDECODE CODEX_THREAD_ID CODEX_SESSION_ID _GIT_WRAPPER_SSH_ORIG _GIT_WRAPPER_SSH_PROG
# A personal helper, as osxkeychain would be: routed URLs must never reach it.
cat >"${HOME}/.gitconfig" <<'GITCONFIG_EOF'
[credential]
	helper = "!f() { [ \"$1\" = get ] || exit 0; echo username=me; echo password=personal; }; f"
[credential "https://github.com/scoped/"]
	helper = "!f() { [ \"$1\" = get ] || exit 0; echo username=me; echo password=scopedpersonal; }; f"
	useHttpPath = true
[alias]
	fp = fetch --prune
GITCONFIG_EOF

ITEM='op://Automation/test app'
ITEM2='op://Automation/other app'
export GH_APP_ROUTES_FILE="${WORKDIR}/routes.conf"
printf 'smartwatermelon/*\t%s\notherorg/tool\t%s\n*\t%s\n' "${ITEM}" "${ITEM2}" "${ITEM}" >"${GH_APP_ROUTES_FILE}"
BAD_ROUTES="${WORKDIR}/bad-routes.conf"
printf 'smartwatermelon/* %s\n' "${ITEM}" >"${BAD_ROUTES}"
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

STUB_DIR="${WORKDIR}/stub-bin"
SSH_LOG="${WORKDIR}/ssh.log"
ASK_LOG="${WORKDIR}/askpass.log"
mkdir -p "${STUB_DIR}"
# The "real" ssh: -G prints the hostname, as ssh does; a connection is logged and refused. fake-noG cannot answer -G.
cat >"${WORKDIR}/fake-ssh" <<STUB_EOF
#!/usr/bin/env bash
self="\${0##*/}"
g=0
hn=""
last=""
for a in "\$@"; do
  [[ "\${a}" == -G ]] && g=1
  case "\${a}" in HostName=* | -oHostName=*) hn="\${a#*=}" ;; *) ;; esac
  last="\${a}"
done
if ((g == 1)); then
  [[ "\${self}" == fake-noG ]] && exit 1
  h="\${hn:-\${last##*@}}"
  # As ~/.ssh/config would: a github-* alias has HostName github.com.
  [[ "\${h}" == github-* ]] && h=github.com
  printf 'hostname %s\n' "\$(printf '%s' "\${h}" | tr '[:upper:]' '[:lower:]')"
  exit 0
fi
printf 'CONNECT via=%s self=%s %s\n' "\${GIT_SSH_COMMAND##*/}" "\${self}" "\$*" >>"${SSH_LOG}"
exit 255
STUB_EOF
for v in fake-ssh-core fake-ssh-prog fake-noG; do cp "${WORKDIR}/fake-ssh" "${WORKDIR}/${v}"; done
cat >"${WORKDIR}/askpass" <<STUB_EOF
#!/usr/bin/env bash
echo "asked: \$*" >>"${ASK_LOG}"
echo nope
STUB_EOF
printf '#!/usr/bin/env bash\nexit 1\n' >"${STUB_DIR}/op"
printf '#!/usr/bin/env bash\nexit 6\n' >"${STUB_DIR}/curl"
# The minter falls back to the macOS Keychain when op fails; keep it off the real one.
printf '#!/usr/bin/env bash\nexit 44\n' >"${STUB_DIR}/security"
cat >"${STUB_DIR}/hostname" <<'STUB_EOF'
#!/usr/bin/env bash
printf '%s\n' "${STUB_HOST:-ASIAGO}"
STUB_EOF
# ssh on PATH answers only -G (alias lookup): a github-* alias has HostName github.com. Never the real ~/.ssh/config.
cat >"${STUB_DIR}/ssh" <<'STUB_EOF'
#!/usr/bin/env bash
[[ "$1" == -G ]] || exit 255
h="$2"
[[ "${h}" == -- ]] && h="$3"
case "${h}" in github-*) echo "hostname github.com" ;; *) echo "hostname ${h}" ;; esac
STUB_EOF
chmod +x "${STUB_DIR}"/* "${WORKDIR}"/fake-* "${WORKDIR}/askpass"
export GIT_SSH_COMMAND="${WORKDIR}/fake-ssh"

DRIVER="${WORKDIR}/driver.sh"
{
  printf 'source %q\n' "${WRAPPER}"
  # TEST_MINTER stands in for a broken install whose gh-app-token.sh is gone.
  cat <<'DRIVER_EOF'
[[ -n "${TEST_MINTER:-}" ]] && _git_wrapper_app_minter="${TEST_MINTER}"
git "$@"
DRIVER_EOF
} >"${DRIVER}"

# Fixture: smartwatermelon/super has submodule "my mod" (../lib.git), which nests leafdir (../leaf.git). Local bare repos.
GH="${WORKDIR}/gh"
MAP=(-c "url.file://${GH}/.insteadOf=git@github.com:" -c user.name=t -c user.email=t@example.invalid)
_bare() {
  "${G}" init -q --bare "${GH}/$1.git"
  "${G}" -C "${GH}/$1.git" symbolic-ref HEAD refs/heads/main
  "${G}" "${MAP[@]}" clone -q "git@github.com:$1.git" "${WORKDIR}/seed-${1//\//-}" 2>/dev/null
  "${G}" -C "${WORKDIR}/seed-${1//\//-}" checkout -q -b main
}
_publish() {
  "${G}" -C "$1" add -A
  "${G}" -C "$1" "${MAP[@]}" commit -q --allow-empty -m seed
  "${G}" -C "$1" "${MAP[@]}" push -q origin HEAD:refs/heads/main
}
_bare smartwatermelon/leaf
_publish "${WORKDIR}/seed-smartwatermelon-leaf"
_bare smartwatermelon/lib
"${G}" -C "${WORKDIR}/seed-smartwatermelon-lib" "${MAP[@]}" submodule add -q ../leaf.git leafdir >/dev/null 2>&1
"${G}" -C "${WORKDIR}/seed-smartwatermelon-lib" config -f .gitmodules submodule.leafdir.url ../leaf.git
_publish "${WORKDIR}/seed-smartwatermelon-lib"
_bare smartwatermelon/super
"${G}" -C "${WORKDIR}/seed-smartwatermelon-super" "${MAP[@]}" submodule add -q --name "my mod" ../lib.git "my mod" >/dev/null 2>&1
"${G}" -C "${WORKDIR}/seed-smartwatermelon-super" config -f .gitmodules "submodule.my mod.url" ../lib.git
_publish "${WORKDIR}/seed-smartwatermelon-super"
R_URL=git@github.com:smartwatermelon/super.git
# work: submodules not initialised. work2: "my mod" initialised (by Andrew's own git), its nested leafdir not.
"${G}" "${MAP[@]}" clone -q "${R_URL}" "${WORKDIR}/work"
"${G}" -C "${WORKDIR}/work" remote add upstream git@github.com:thirdparty/example.git
"${G}" "${MAP[@]}" clone -q "${R_URL}" "${WORKDIR}/work2"
"${G}" -C "${WORKDIR}/work2" "${MAP[@]}" submodule update -q --init >/dev/null 2>&1
# super2: superproject over file://, only its submodule (an absolute SSH URL) routed, so submodule tests are not vacuous.
_bare smartwatermelon/super2
"${G}" -C "${WORKDIR}/seed-smartwatermelon-super2" "${MAP[@]}" submodule add -q git@github.com:smartwatermelon/lib.git lib >/dev/null 2>&1
_publish "${WORKDIR}/seed-smartwatermelon-super2"
SUPER2="file://${GH}/smartwatermelon/super2.git"
"${G}" clone -q "${SUPER2}" "${WORKDIR}/work3"
"${G}" -C "${WORKDIR}/work3" "${MAP[@]}" submodule update -q --init >/dev/null 2>&1
if [[ "$("${G}" -C "${WORKDIR}/work3/lib" config remote.origin.url)" != git@github.com:smartwatermelon/lib.git ]]; then
  echo "FIXTURE BROKEN: work3/lib origin is not the routed SSH URL" >&2
  exit 1
fi
"${G}" init -q "${WORKDIR}/unrouted"
"${G}" -C "${WORKDIR}/unrouted" remote add origin git@github.com:twistedmelonman/example.git
"${G}" init -q "${WORKDIR}/gitlab"
"${G}" -C "${WORKDIR}/gitlab" remote add origin git@gitlab.com:smartwatermelon/super.git
"${G}" init -q "${WORKDIR}/local"
"${G}" -C "${WORKDIR}/local" remote add origin "${GH}/smartwatermelon/super.git"
if [[ ! -e "${WORKDIR}/work2/my mod/.git" || -e "${WORKDIR}/work2/my mod/leafdir/.git" ]]; then
  echo "FIXTURE BROKEN: work2 submodules are not in the expected state" >&2
  exit 1
fi

# _run BASH CWD [VAR=VALUE ...] -- ARGS: sets rc, out, err, ssh (the fake ssh's connection log). STDIN_FILE feeds stdin.
_run() {
  local sh="$1" cwd="$2"
  shift 2
  local -a assigns=()
  while [[ "$1" != "--" ]]; do
    assigns+=("$1")
    shift
  done
  shift
  : >"${SSH_LOG}"
  : >"${ASK_LOG}"
  (cd "${cwd}" && env ${assigns[@]+"${assigns[@]}"} PATH="${STUB_DIR}:${PATH}" "${sh}" "${DRIVER}" "$@") \
    <"${STDIN_FILE:-/dev/null}" >"${WORKDIR}/out" 2>"${WORKDIR}/err"
  rc=$?
  out="$(cat "${WORKDIR}/out")"
  err="$(cat "${WORKDIR}/err")"
  ssh="$(cat "${SSH_LOG}")"
}
NOHTTPS="transport 'https' not allowed"
# _routed LABEL: git chose HTTPS (the fence stopped it) and tried no SSH.
_routed() {
  if [[ "${err}" == *"${NOHTTPS}"* && -z "${ssh}" && "${err}" != *"refusing SSH"* ]]; then
    _pass "$1"
  else
    _fail "$1: rc=${rc} ssh=[${ssh}] err=${err}"
  fi
}
# _guarded LABEL: the SSH guard refused the connection; the real ssh never ran.
_guarded() {
  if [[ "${rc}" -ne 0 && "${err}" == *"refusing SSH to"* && -z "${ssh}" ]]; then
    _pass "$1"
  else
    _fail "$1: rc=${rc} ssh=[${ssh}] err=${err}"
  fi
}
# _ssh LABEL WANT: git reached the real ssh with WANT in its arguments, with no App or warning output.
_ssh() {
  if [[ "${ssh}" == *"$2"* && "${err}" != *"GitHub App"* && "${err}" != *"${NOHTTPS}"* ]]; then
    _pass "$1"
  else
    _fail "$1: rc=${rc} ssh=[${ssh}] err=${err}"
  fi
}

A=CLAUDECODE=1
CRED_IN="${WORKDIR}/cred.in"
_cred_in() { printf 'protocol=https\nhost=github.com\npath=%s\n%s\n' "$1" "${2:-}" >"${CRED_IN}"; }
BASHES=("${BASH}")
[[ -x /bin/bash && "${BASH}" != /bin/bash ]] && BASHES+=(/bin/bash)
for sh in "${BASHES[@]}"; do
  ver="$("${sh}" -c "echo \${BASH_VERSION}")"
  echo "--- ${sh} (${ver})"
  _seed_cache
  W="${WORKDIR}/work"
  before="$("${G}" -C "${W}" config --list --local)"

  # Routed: whatever the command shape, git ends up on HTTPS.
  _run "${sh}" "${W}" "${A}" -- fetch
  _routed "${ver}: fetch"
  _run "${sh}" "${HOME}/neutral" "${A}" -- -C "${W}" fetch
  _routed "${ver}: git -C <dir> fetch"
  _run "${sh}" "${W}" "${A}" -- fetch origin main:refs/remotes/origin/x
  _routed "${ver}: fetch <remote> <refspec>"
  _run "${sh}" "${W}" "${A}" -- fetch --all
  if [[ "${err}" == *"${NOHTTPS}"* && "${ssh}" == *"thirdparty/example.git"* && "${ssh}" != *smartwatermelon* ]]; then
    _pass "${ver}: fetch --all: routed remote HTTPS, unrouted remote still SSH"
  else
    _fail "${ver}: fetch --all: ssh=[${ssh}] err=${err}"
  fi
  _run "${sh}" "${W}" "${A}" -- pull --ff-only
  _routed "${ver}: pull --ff-only"
  _run "${sh}" "${W}" "${A}" -- remote update
  if [[ "${err}" == *"${NOHTTPS}"* && "${ssh}" == *"thirdparty/example.git"* && "${ssh}" != *smartwatermelon* ]]; then
    _pass "${ver}: remote update: routed remote HTTPS, unrouted remote still SSH"
  else
    _fail "${ver}: remote update: ssh=[${ssh}] err=${err}"
  fi
  _run "${sh}" "${W}" "${A}" -- fp
  _routed "${ver}: alias fp = fetch --prune"
  _run "${sh}" "${W}" "${A}" -- -c 'alias.sync=!git fetch origin' sync
  _routed "${ver}: !-alias running git fetch (real git from the exec path)"
  _run "${sh}" "${W}" "${A}" -- ls-remote origin
  _routed "${ver}: ls-remote origin"
  _run "${sh}" "${HOME}/neutral" "${A}" -- ls-remote "${R_URL}"
  _routed "${ver}: ls-remote <url>"
  _run "${sh}" "${HOME}/neutral" "${A}" -- clone "${R_URL}" dest
  _routed "${ver}: clone <ssh url> <dir>"
  _run "${sh}" "${HOME}/neutral" "${A}" -- clone --recurse-submodules "${SUPER2}" dest
  _routed "${ver}: clone --recurse-submodules: superproject over file://, routed submodule over HTTPS"
  rm -rf "${HOME}/neutral/dest"
  _run "${sh}" "${W}" "${A}" -- submodule update --init
  _routed "${ver}: submodule update --init: relative ../lib.git, name with a space"
  _run "${sh}" "${WORKDIR}/work2" "${A}" -- submodule update --init --recursive
  _routed "${ver}: nested submodule (../leaf.git inside ../lib.git)"
  _run "${sh}" "${WORKDIR}/work3" "${A}" -- fetch --recurse-submodules=yes
  _routed "${ver}: fetch --recurse-submodules: superproject over file://, routed submodule over HTTPS"
  for u in ssh://git@ssh.github.com:443/smartwatermelon/super.git ssh://git@github.com/smartwatermelon/sup%65r.git \
    ssh://git@github.com/smartwatermelon/super git+ssh://git@github.com/smartwatermelon/super.git; do
    _run "${sh}" "${HOME}/neutral" "${A}" -- ls-remote "${u}"
    _routed "${ver}: ls-remote ${u}"
  done
  _run "${sh}" "${HOME}/neutral" "${A}" -- ls-remote git@github.com:smartwatermelon/super.git/
  _routed "${ver}: ls-remote <url>/ (trailing slash)"
  _run "${sh}" "${HOME}/neutral" "${A}" -- -C "${W}" fetch --multiple origin
  _routed "${ver}: fetch --multiple origin (git takes only remote names here)"
  _run "${sh}" "${HOME}/neutral" "${A}" -- ls-remote git@github.com:otherorg/tool.git
  _routed "${ver}: per-repo route (otherorg/tool.git)"
  # Shapes the old argv parser missed (review finding 8).
  _run "${sh}" "${HOME}/neutral" "${A}" -- clone --bran main "${R_URL}" dest
  _routed "${ver}: clone --bran main (abbreviated option)"
  _run "${sh}" "${WORKDIR}/unrouted" "${A}" -- fetch --dep 1 "${R_URL}"
  _routed "${ver}: fetch --dep 1 <url> (abbreviated option)"
  _run "${sh}" "${W}" "${A}" -- --attr-source HEAD ls-remote "${R_URL}"
  _routed "${ver}: --attr-source HEAD ls-remote <url>"
  _run "${sh}" "${WORKDIR}/unrouted" "${A}" -- pull --cleanup strip "${R_URL}"
  _routed "${ver}: pull --cleanup strip <url>"
  _run "${sh}" "${HOME}/neutral" "${A}" -- -c alias.ls-remote=status ls-remote "${R_URL}"
  _routed "${ver}: alias named like a builtin"
  _run "${sh}" "${WORKDIR}/unrouted" "${A}" -- remote add -f r2 "${R_URL}"
  _routed "${ver}: remote add -f"
  "${G}" -C "${WORKDIR}/unrouted" remote remove r2 2>/dev/null
  _run "${sh}" "${W}" "${A}" -- remote set-head origin -a
  _routed "${ver}: remote set-head -a"
  _run "${sh}" "${WORKDIR}/unrouted" "${A}" -- submodule add "${R_URL}" sub
  _routed "${ver}: submodule add <url>"
  rm -rf "${WORKDIR}/unrouted/sub" "${WORKDIR}/unrouted/.git/modules"
  "${G}" -C "${WORKDIR}/unrouted" rm -q --cached -r sub .gitmodules >/dev/null 2>&1
  rm -f "${WORKDIR}/unrouted/.gitmodules"
  _run "${sh}" "${W}" CODEX_SESSION_ID=s1 -- fetch
  _routed "${ver}: Codex agent fetch"
  _run "${sh}" "${W}" "${A}" STUB_HOST=arich-mac -- fetch
  _routed "${ver}: agent on arich-mac, as push is"
  _run "${sh}" "${W}" "${A}" -- -c help.autocorrect=1 fecth origin
  if [[ "${rc}" -ne 0 && "${err}" == *"not a git command"* && "${err}" != *"${NOHTTPS}"* && -z "${ssh}" ]]; then
    _pass "${ver}: typo is not autocorrected into a fetch"
  else
    _fail "${ver}: autocorrect: rc=${rc} ssh=[${ssh}] err=${err}"
  fi
  # submodule init records submodule URLs (git's own behaviour); nothing of the wrapper's may land in the repo config.
  after="$("${G}" -C "${W}" config --list --local)"
  if [[ "${after}" != *"https://github.com"* && "${after}" != *credential* && "${after}" != *insteadof*
    && "$(grep '^remote\.' <<<"${before}")" == "$(grep '^remote\.' <<<"${after}")" ]]; then
    _pass "${ver}: repo config holds no rewrite, credential or changed remote"
  else
    _fail "${ver}: config: before=${before} after=${after}"
  fi

  # Spellings no prefix rule covers: the SSH guard refuses them, loudly.
  _run "${sh}" "${HOME}/neutral" "${A}" -- ls-remote git@github-alias:smartwatermelon/super.git
  _guarded "${ver}: ~/.ssh/config alias of github.com"
  _run "${sh}" "${HOME}/neutral" "${A}" -- ls-remote git@github.com:SmartWatermelon/super.git
  _guarded "${ver}: owner in another case"
  _run "${sh}" "${HOME}/neutral" "${A}" -- ls-remote git@github.com:otherorg/tool
  _guarded "${ver}: per-repo route without .git"
  _run "${sh}" "${HOME}/neutral" "${A}" -- ls-remote git@github.com:/smartwatermelon/super.git
  _guarded "${ver}: scp form with a leading / in the path"
  # N1: GitHub by trailing-dot name, other case, or IP literal (v4, decimal, v6).
  for u in git@github.com.:smartwatermelon/super.git ssh://git@GitHub.com/smartwatermelon/super.git \
    git@140.82.112.4:smartwatermelon/super.git git@2387406852:smartwatermelon/super.git git@140.0x52.112.4:smartwatermelon/super.git \
    'ssh://git@[2606:50c0:8000::153]/smartwatermelon/super.git'; do
    _run "${sh}" "${HOME}/neutral" "${A}" -- ls-remote "${u}"
    _guarded "${ver}: N1 ${u}"
  done
  _run "${sh}" "${HOME}/neutral" "${A}" GH_APP_ROUTES_FILE="${BAD_ROUTES}" -- ls-remote ssh://git@github.com:22/smartwatermelon/super.git
  if [[ "${rc}" -ne 0 && -z "${ssh}" && "${err}" == *"is malformed"* && "${err}" != *"is routed to"* ]]; then
    _pass "${ver}: malformed route file: SSH refused, and the error names the file, not a route"
  else
    _fail "${ver}: malformed route file: rc=${rc} ssh=[${ssh}] err=${err}"
  fi
  _run "${sh}" "${HOME}/neutral" "${A}" -- ls-remote git@140.82.112.4:thirdparty/example.git
  _ssh "${ver}: N1 an unrouted repo at an IP still runs" "thirdparty/example.git"
  # N6: a . or .. segment in a GitHub path.
  _run "${sh}" "${HOME}/neutral" "${A}" -- ls-remote ssh://git@github.com/thirdparty/../smartwatermelon/super.git
  _guarded "${ver}: N6 thirdparty/../smartwatermelon"
  _run "${sh}" "${HOME}/neutral" "${A}" -- ls-remote git@github.com:./smartwatermelon/super.git
  _guarded "${ver}: N6 ./ segment"
  _run "${sh}" "${HOME}/neutral" "${A}" -- ls-remote git@gitlab.com:a/../b.git
  _ssh "${ver}: N6 dotted path on a non-GitHub host still runs" "gitlab.com"
  # N2: the host the real ssh command would use, not the name in the URL.
  _run "${sh}" "${HOME}/neutral" "${A}" GIT_SSH_COMMAND="${WORKDIR}/fake-ssh -o HostName=github.com" -- \
    ls-remote git@notgithub:smartwatermelon/super.git
  _guarded "${ver}: N2 caller GIT_SSH_COMMAND -o HostName=github.com"
  "${G}" -C "${WORKDIR}/unrouted" config core.sshCommand "${WORKDIR}/fake-ssh -o HostName=github.com"
  _run "${sh}" "${WORKDIR}/unrouted" "${A}" GIT_SSH_COMMAND= -- ls-remote git@notgithub:smartwatermelon/super.git
  _guarded "${ver}: N2 repo-local core.sshCommand -o HostName=github.com"
  "${G}" -C "${WORKDIR}/unrouted" config --unset core.sshCommand
  _run "${sh}" "${HOME}/neutral" "${A}" GIT_SSH_COMMAND="${WORKDIR}/fake-noG" -- ls-remote git@notgithub:smartwatermelon/super.git
  if [[ "${rc}" -ne 0 && "${err}" == *"gave no hostname"* && -z "${ssh}" ]]; then
    _pass "${ver}: N2 ssh command with no -G answer: routed path refused, and it says why"
  else
    _fail "${ver}: N2 no -G: rc=${rc} ssh=[${ssh}] err=${err}"
  fi
  _run "${sh}" "${HOME}/neutral" "${A}" GIT_SSH_COMMAND="${WORKDIR}/fake-noG" -- ls-remote git@notgithub:thirdparty/x.git
  _ssh "${ver}: N2 ssh command with no -G answer: unrouted path still runs" "self=fake-noG"
  _run "${sh}" "${HOME}/neutral" "${A}" -- ls-remote git@gitlab.com:smartwatermelon/super.git
  _ssh "${ver}: N2 a non-GitHub mirror with a routed owner's name still runs" "gitlab.com"
  _run "${sh}" "${HOME}/neutral" "${A}" -- -c ssh.variant=simple ls-remote git@github.com:SmartWatermelon/super.git
  _guarded "${ver}: ssh.variant=simple"
  _run "${sh}" "${HOME}/neutral" "${A}" -- -c ssh.variant=putty ls-remote ssh://git@github.com:22/SmartWatermelon/super.git
  _guarded "${ver}: ssh.variant=putty with a port"
  # N3: a repo-local insteadOf of the same length as the wrapper's rule, pointing the routed owner at an IP.
  "${G}" -C "${W}" config url.ssh://git@140.82.112.4/smartwatermelon/.insteadOf git@github.com:smartwatermelon/
  _run "${sh}" "${W}" "${A}" -- fetch origin
  if [[ -z "${ssh}" && ("${err}" == *"${NOHTTPS}"* || "${err}" == *"refusing SSH to"*) ]]; then
    _pass "${ver}: N3 repo-local same-length insteadOf to an IP: no SSH"
  else
    _fail "${ver}: N3: rc=${rc} ssh=[${ssh}] err=${err}"
  fi
  "${G}" -C "${W}" config --unset url.ssh://git@140.82.112.4/smartwatermelon/.insteadOf
  # N5: the guard runs git's own choice of ssh: core.sshCommand before GIT_SSH.
  "${G}" -C "${WORKDIR}/unrouted" config core.sshCommand "${WORKDIR}/fake-ssh-core"
  _run "${sh}" "${WORKDIR}/unrouted" "${A}" GIT_SSH_COMMAND= GIT_SSH="${WORKDIR}/fake-ssh-prog" -- fetch
  _ssh "${ver}: N5 core.sshCommand beats GIT_SSH, as in git" "self=fake-ssh-core"
  "${G}" -C "${WORKDIR}/unrouted" config --unset core.sshCommand
  _run "${sh}" "${WORKDIR}/unrouted" "${A}" GIT_SSH_COMMAND= GIT_SSH="${WORKDIR}/fake-ssh-prog" -- fetch
  _ssh "${ver}: N5 GIT_SSH when there is no core.sshCommand" "self=fake-ssh-prog"
  _run "${sh}" "${W}" "${A}" GH_APP_ROUTES_FILE=/nonexistent -- fetch
  if [[ "${err}" == *"no usable GitHub App routes"* && "${err}" == *"refusing SSH to"* && -z "${ssh}" ]]; then
    _pass "${ver}: missing route file: warning, and GitHub SSH refused"
  else
    _fail "${ver}: missing routes: rc=${rc} ssh=[${ssh}] err=${err}"
  fi
  _run "${sh}" "${HOME}/neutral" "${A}" GH_APP_ROUTES_FILE="${BAD_ROUTES}" -- ls-remote "${R_URL}"
  if [[ "${err}" == *"no usable GitHub App routes"* && "${err}" == *"refusing SSH to"* && -z "${ssh}" ]]; then
    _pass "${ver}: malformed route file: warning, and routed SSH refused"
  else
    _fail "${ver}: malformed routes: rc=${rc} ssh=[${ssh}] err=${err}"
  fi

  # No change: unrouted owners, other hosts, local paths, Andrew's own shell.
  _run "${sh}" "${WORKDIR}/unrouted" "${A}" -- fetch
  _ssh "${ver}: unrouted owner keeps SSH" "twistedmelonman/example.git"
  _run "${sh}" "${HOME}/neutral" "${A}" -- clone git@github.com:thirdparty/example.git dest
  _ssh "${ver}: unrouted clone keeps SSH" "thirdparty/example.git"
  _run "${sh}" "${HOME}/neutral" "${A}" -- ls-remote git@github.com:otherorg/other.git
  _ssh "${ver}: owner with only a per-repo route: other repos keep SSH" "otherorg/other.git"
  _run "${sh}" "${WORKDIR}/gitlab" "${A}" -- fetch
  _ssh "${ver}: non-GitHub host keeps SSH" "gitlab.com"
  _run "${sh}" "${WORKDIR}/local" "${A}" -- fetch -q
  if [[ "${rc}" -eq 0 && -z "${ssh}" && "${err}" != *"GitHub App"* ]]; then _pass "${ver}: local path fetch runs"; else _fail "${ver}: local: rc=${rc} err=${err}"; fi
  _run "${sh}" "${W}" -- fetch
  if [[ "${ssh}" == *"via=fake-ssh"*"smartwatermelon/super.git"* && "${err}" != *"GitHub App"* ]]; then
    _pass "${ver}: Andrew's shell: routed repo still SSH, straight to his ssh (no guard)"
  else
    _fail "${ver}: human: ssh=[${ssh}] err=${err}"
  fi

  # Credentials, through the wrapper's real argv order (git credential is offline).
  _cred_in smartwatermelon/x.git
  STDIN_FILE="${CRED_IN}" _run "${sh}" "${HOME}/neutral" "${A}" -- credential fill
  if [[ "${out}" == *"password=${TOK}"* && "${err}" == *"Reading smartwatermelon/x as the GitHub App"* && "${err}" != *"${TOK}"* ]]; then
    _pass "${ver}: routed owner: App token, and the helper says so on stderr"
  else
    _fail "${ver}: fill: out=${out} err=${err}"
  fi
  _cred_in smartwatermelon-evil/x.git
  STDIN_FILE="${CRED_IN}" _run "${sh}" "${HOME}/neutral" "${A}" -- credential fill
  if [[ "${out}" == *"password=personal"* ]]; then _pass "${ver}: owner prefix stops at the /"; else _fail "${ver}: evil: out=${out}"; fi
  _cred_in otherorg/tool.git
  STDIN_FILE="${CRED_IN}" _run "${sh}" "${HOME}/neutral" "${A}" -- credential fill
  if [[ "${out}" == *"password=${TOK2}"* ]]; then _pass "${ver}: per-repo route gets its own App"; else _fail "${ver}: tool: out=${out}"; fi
  _cred_in otherorg/other.git
  STDIN_FILE="${CRED_IN}" _run "${sh}" "${HOME}/neutral" "${A}" -- credential fill
  if [[ "${out}" == *"password=personal"* ]]; then _pass "${ver}: unrouted repo keeps Andrew's helper"; else _fail "${ver}: other: out=${out}"; fi
  _cred_in smartwatermelon/x.git $'username=x-access-token\npassword='"${TOK}"
  STDIN_FILE="${CRED_IN}" _run "${sh}" "${HOME}/neutral" "${A}" -- -c credential.helper=store credential approve
  if [[ ! -e "${HOME}/.git-credentials" ]]; then
    _pass "${ver}: caller's -c credential.helper=store cannot persist the App token"
  else
    _fail "${ver}: token stored: $(cat "${HOME}/.git-credentials")"
    rm -f "${HOME}/.git-credentials"
  fi
  STDIN_FILE="${CRED_IN}" _run "${sh}" "${HOME}/neutral" "${A}" -- --frobnicate -c credential.helper=store credential approve
  if [[ "${rc}" -ne 0 && "${err}" == *"may not set credential."* && ! -e "${HOME}/.git-credentials" ]]; then
    _pass "${ver}: unknown global option plus a credential override is refused"
  else
    _fail "${ver}: unknown global: rc=${rc} err=${err}"
  fi
  _cred_in smartwatermelon/x.git
  STDIN_FILE="${CRED_IN}" _run "${sh}" "${HOME}/neutral" "${A}" SHELLOPTS=xtrace -- credential fill
  if [[ "${out}" == *"password=${TOK}"* && "${err}" != *"${TOK}"* ]]; then
    _pass "${ver}: exported SHELLOPTS=xtrace does not put the token on stderr"
  else
    _fail "${ver}: xtrace: token on stderr or no token: out=${out}"
  fi
  _cred_in thirdparty/y.git
  STDIN_FILE="${CRED_IN}" _run "${sh}" "${HOME}/neutral" "${A}" GH_APP_ROUTES_FILE=/nonexistent -- credential fill
  if [[ "${out}" != *"password=personal"* ]]; then
    _pass "${ver}: no route file: no stored personal GitHub credential either"
  else
    _fail "${ver}: no routes gave personal: out=${out}"
  fi
  _cred_in scoped/y.git
  STDIN_FILE="${CRED_IN}" _run "${sh}" "${HOME}/neutral" "${A}" GH_APP_ROUTES_FILE=/nonexistent -- credential fill
  if [[ "${out}" != *personal* ]]; then
    _pass "${ver}: no route file: a URL-scoped personal helper is reset too"
  else
    _fail "${ver}: scoped personal helper answered: out=${out}"
  fi
  STDIN_FILE="${CRED_IN}" _run "${sh}" "${HOME}/neutral" "${A}" -- credential fill
  if [[ "${out}" == *personal* ]]; then _pass "${ver}: with routes, that scoped helper still answers"; else _fail "${ver}: scoped: out=${out}"; fi
  _run "${sh}" "${WORKDIR}/gitlab" "${A}" TEST_MINTER="${WORKDIR}/no-such-minter.sh" -- fetch
  if [[ "${rc}" -ne 0 && "${err}" == *"minter missing"*"no SSH, to any host"* && -z "${ssh}" ]]; then
    _pass "${ver}: minter missing: no SSH at all, and the warning says so"
  else
    _fail "${ver}: minter missing: rc=${rc} ssh=[${ssh}] err=${err}"
  fi

  # Mint failure and offline commands.
  rm -f "${CACHE_FILE}" "${CACHE_FILE2}"
  _cred_in smartwatermelon/x.git
  STDIN_FILE="${CRED_IN}" _run "${sh}" "${HOME}/neutral" "${A}" GIT_ASKPASS="${WORKDIR}/askpass" -- credential fill
  if [[ "${rc}" -ne 0 && "${err}" == *"[gh-app]"* && "${err}" == *"told us to quit"* && "${out}" != *password=* && ! -s "${ASK_LOG}" ]]; then
    _pass "${ver}: mint failure: loud error, no other credential, no prompt (helper quit=1)"
  else
    _fail "${ver}: mint failure: rc=${rc} out=${out} asked=$(cat "${ASK_LOG}") err=${err}"
  fi
  _cred_in smartwatermelon/odd%2Dname.git
  STDIN_FILE="${CRED_IN}" _run "${sh}" "${HOME}/neutral" "${A}" GIT_ASKPASS="${WORKDIR}/askpass" -- credential fill
  if [[ "${rc}" -ne 0 && "${err}" == *"does not route to"* && "${out}" != *password=* && ! -s "${ASK_LOG}" ]]; then
    _pass "${ver}: routed owner path the helper cannot parse: refused, no prompt, no personal credential"
  else
    _fail "${ver}: unparseable path: rc=${rc} out=${out} asked=$(cat "${ASK_LOG}") err=${err}"
  fi
  _cred_in thirdparty/y.git
  STDIN_FILE="${CRED_IN}" _run "${sh}" "${HOME}/neutral" "${A}" -- credential fill
  if [[ "${out}" == *"password=personal"* ]]; then _pass "${ver}: unrouted owner unaffected by the failing mint"; else _fail "${ver}: tp: out=${out}"; fi
  _run "${sh}" "${W}" "${A}" -- fetch upstream
  _ssh "${ver}: fetch of an unrouted remote with the mint failing: plain SSH" "thirdparty/example.git"
  for cmd in "status --short" "log -1 --format=%h" "remote -v" "ls-remote --get-url origin" "submodule status"; do
    read -r -a words <<<"${cmd}"
    _run "${sh}" "${W}" "${A}" -- "${words[@]}"
    if [[ "${rc}" -eq 0 && "${err}" != *"[gh-app]"* && -z "${ssh}" ]]; then
      _pass "${ver}: offline '${cmd}' mints nothing"
    else
      _fail "${ver}: ${cmd}: rc=${rc} err=${err}"
    fi
  done
done

exit "${fail}"
