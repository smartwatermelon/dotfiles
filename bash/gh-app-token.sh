#!/usr/bin/env bash
# ~/.config/bash/gh-app-token.sh
# shellcheck shell=bash

# GitHub App tokens for routed repos (claude-config#659). Design: dev-env specs/2026-10-01-agent-github-app-design.md
# The key comes from the macOS login Keychain, a key file, or 1Password, in that order (see --help).

# Usage text, printed by --help. Kept out of comments so it can say enough.
_gh_app_usage() {
  cat <<'USAGE_EOF'
gh-app-token.sh: mint GitHub App installation tokens for repos routed to an App.

  gh-app-token.sh route <spec>
      Print the 1Password item routed for <spec> (owner/repo, a git remote URL or a
      github.com URL). Exit 0 routed, 1 not routed, 2 route file malformed for it.
  gh-app-token.sh owner-route <owner>
      As route, for a call that names only an owner: only an <owner>/* line matches.
  gh-app-token.sh default-route
      Print the item of the * line: the default identity the gh wrapper uses for an
      agent's read call that no route matches. Exit 0 found, 1 no * line, 2 malformed.
      route, owner-route, git-credential and the <owner> form never use the * line.
  gh-app-token.sh [--item <op-item>] <owner>
      Print an installation token. The item defaults to the first route for <owner>.
      This prints a secret: do not run it at a terminal.
  gh-app-token.sh repo <spec>
      Print <spec> as lowercase owner/repo; exit 1 if it names no github.com repo.
  gh-app-token.sh ensure <op-item>
      Mint or reuse the item's token without printing it. Exit 0 when a token is available.
  gh-app-token.sh git-credential <op-item> get
      git credential helper. Answers only https://github.com/<path> where <path> routes
      to <op-item>, so git must send path= (credential.useHttpPath=true).
  gh-app-token.sh git-credential-read <op-item> get
      As git-credential, and says on stderr which repo it read as the App.
  gh-app-token.sh git-config
      Print the git config (key=value, one per line) the git wrapper gives an agent's git:
      each routed owner's and repo's SSH URLs map to https://github.com, and a
      credential helper scoped to that URL hands out the App token. Exit 2 when the
      route file is missing, unreadable or malformed.
  gh-app-token.sh ssh-guard <ssh args>
      GIT_SSH_COMMAND for an agent's git: refuses SSH to a routed (or unparseable)
      GitHub repo, then runs $_GIT_WRAPPER_SSH_ORIG, $_GIT_WRAPPER_SSH_PROG,
      core.sshCommand or ssh.
  gh-app-token.sh check <spec>
      Show the route and how long its token has left, minting one if none is cached.
      Never prints the token.

Route file: $GH_APP_ROUTES_FILE, else gh-app-routes.conf beside this script's real
path. One route per line: owner/repo, a TAB, op://vault/item, then optionally
TAB-separated app_id=N and installation_id=N. A key of owner/* routes every repo of
that owner; an owner/repo line beats it wherever each sits. Unlisted repos are not routed. Any
other trailing field makes the route malformed (exit 2), so a typo fails closed.
A key of * names the default identity. Only default-route reads it; it routes nothing,
so an unlisted repo stays unrouted for git pushes. Remove the line to drop the default.
Its app_id and installation_id are read like any line naming the same item, so they must agree.

Sources: app_id and installation_id come from the route line's fields when present,
else from `op read <item>/<field>`. The private_key comes from the login Keychain
first: a generic password with service = the item minus op://<vault>/
(op://Automation/my app -> "my app") and account = the current user (id -un).
security -w prints a multi-line PEM as hex; that is decoded. If the Keychain has no
such item, the key comes from the key file $GH_APP_KEY_DIR/<service>.pem (default
~/.config/gh-app-keys), for a host whose job has no unlocked login Keychain (cron
with no GUI login). The file must be a regular file owned by this user, mode 600 or
400, holding a PEM; any other file there stops the mint. With no file, the key comes
from `op read <item>/private_key`, then <item>/private_key.pem (an attachment named
private_key; the 1Password app adds the extension).

Cache: ${XDG_CACHE_HOME:-~/.cache}/gh-app-tokens (dir 0700, files 0600), one file per
item. A token is reused until 5 minutes before mint time + 1 hour.

The private key goes to a 0600 temp file for one openssl call and is then removed;
it is never put in an environment variable. The JWT reaches curl on stdin, not argv.
USAGE_EOF
}

_GH_APP_TOKEN_LIFETIME=3600
_GH_APP_TOKEN_MARGIN=300

_gh_app_err() { printf '[gh-app] %s\n' "$*" >&2; }

_gh_app_lower() { printf '%s' "$1" | tr '[:upper:]' '[:lower:]'; }

# This script's directory with symlinks resolved, so the default route file is the tracked one beside it.
_gh_app_self_dir() {
  local src="${BASH_SOURCE[0]}" real
  real="$(realpath "${src}" 2>/dev/null)" || real="${src}"
  CDPATH='' cd "$(dirname "${real}")" && pwd
}

_gh_app_routes_file() {
  if [[ -n "${GH_APP_ROUTES_FILE:-}" ]]; then
    printf '%s\n' "${GH_APP_ROUTES_FILE}"
  else
    local dir
    dir="$(_gh_app_self_dir)" || return 1
    printf '%s/gh-app-routes.conf\n' "${dir}"
  fi
}

# HostName that ssh would use for SSH host $1 (an ~/.ssh/config alias resolves); else nothing. ssh is found on PATH so tests stub it.
_gh_app_ssh_hostname() {
  [[ "$1" =~ ^[A-Za-z0-9][A-Za-z0-9._-]*$ ]] || return 0
  ssh -G -- "$1" </dev/null 2>/dev/null | awk '$1 == "hostname" { print tolower($2); exit }'
}

# Lowercase owner/repo of owner/repo, a github.com URL or remote (any SSH alias whose HostName is github.com too); else nothing.
_gh_app_spec_repo() {
  local v="$1" host owner repo scheme="" ssh_form=0
  if [[ "${v}" =~ ^([A-Za-z][A-Za-z0-9+.-]*)://([^/@]+@)?([^/:]+)(:[0-9]+)?/(.*)$ ]]; then
    scheme="$(_gh_app_lower "${BASH_REMATCH[1]}")"
    host="${BASH_REMATCH[3]}"
    v="${BASH_REMATCH[5]}"
    [[ "${scheme}" == ssh || "${scheme}" == git+ssh || "${scheme}" == ssh+git ]] && ssh_form=1
  elif [[ "${v}" =~ ^([^/@]+@)?([^/:]+):(.*)$ ]]; then
    host="${BASH_REMATCH[2]}"
    v="${BASH_REMATCH[3]}"
    ssh_form=1
  else
    host="github.com"
    v="${v#[Gg]ithub.com/}"
  fi
  host="$(_gh_app_lower "${host}")"
  # A routed push or call through an alias such as github-smartwatermelon must not slip past as non-GitHub.
  if [[ "${host}" != "github.com" && "${host}" != "www.github.com" && "${host}" != github.com-* ]] && ((ssh_form == 1)); then
    host="$(_gh_app_ssh_hostname "${host}")"
  fi
  [[ "${host}" == "github.com" || "${host}" == "www.github.com" || "${host}" == github.com-* ]] || return 0
  v="${v#/}"
  [[ "${v}" == */* ]] || return 0
  owner="${v%%/*}"
  repo="${v#*/}"
  repo="${repo%%/*}"
  repo="${repo%%[?#]*}"
  repo="${repo%.git}"
  [[ "${owner}" =~ ^[A-Za-z0-9._-]+$ && "${repo}" =~ ^[A-Za-z0-9._-]+$ ]] || return 0
  _gh_app_lower "${owner}/${repo}"
  printf '\n'
}

# Route value -> _GH_APP_ITEM, _GH_APP_FIELDS. 2 on a bad field. No arrays: bash 3.2 + set -u.
_gh_app_split() {
  local rest="$1" f
  while [[ "${rest}" == $'\t'* ]]; do rest="${rest#?}"; done
  _GH_APP_ITEM="${rest%%$'\t'*}"
  _GH_APP_FIELDS=""
  [[ "${rest}" == *$'\t'* ]] || return 0
  rest="${rest#*$'\t'}"
  while [[ -n "${rest}" ]]; do
    f="${rest%%$'\t'*}"
    if [[ "${rest}" == *$'\t'* ]]; then rest="${rest#*$'\t'}"; else rest=""; fi
    [[ -z "${f}" ]] && continue
    [[ "${f}" =~ ^(app_id|installation_id)=[0-9]+$ ]] || return 2
    _GH_APP_FIELDS+="${f}"$'\n'
  done
  return 0
}

# Key $1 vs $2: 0 exact or owner form, 3 owner-wide, 1 no. Only literal owner/* is a wildcard.
_gh_app_key_hit() {
  local key="$1" want="$2"
  [[ "${key}" == "${want}" || "owner:${key%%/*}" == "${want}" ]] && return 0
  [[ "${want}" != owner:* && "${want}" == */* && "${key}" == "${want%%/*}/*" ]] && return 3
  return 1
}

# _gh_app_route <owner/repo | owner:NAME>: print the routed item. 0 routed, 1 not, 2 malformed (fail closed).
# A repo line beats owner/* in any order. owner:NAME takes the owner's first line.
_gh_app_route() {
  local want="$1" file line key hit wide=""
  file="$(_gh_app_routes_file)"
  [[ -r "${file}" ]] || return 1
  while IFS= read -r line || [[ -n "${line}" ]]; do
    line="${line%$'\r'}"
    [[ -z "${line//[[:space:]]/}" || "${line}" =~ ^[[:space:]]*# ]] && continue
    # The * line is the default identity: only default-route reads it, so git pushes stay unrouted.
    [[ "${line%%[[:space:]]*}" == "*" ]] && continue
    if [[ "${line}" != *$'\t'* ]]; then
      key="$(_gh_app_lower "${line%%[[:space:]]*}")"
      if _gh_app_key_hit "${key}" "${want}" || [[ $? -eq 3 ]]; then
        _gh_app_err "route for ${key} in ${file} has no TAB before its item; refusing to guess"
        return 2
      fi
      continue
    fi
    key="$(_gh_app_lower "${line%%$'\t'*}")"
    hit=0
    _gh_app_key_hit "${key}" "${want}" || hit=$?
    ((hit == 1)) && continue
    if ! _gh_app_split "${line#*$'\t'}"; then
      _gh_app_err "route for ${key} in ${file} has a field that is not app_id=N or installation_id=N"
      return 2
    fi
    if [[ "${_GH_APP_ITEM}" != op://* ]]; then
      _gh_app_err "route for ${key} in ${file} does not name an op:// item"
      return 2
    fi
    if ((hit == 3)); then
      [[ -z "${wide}" ]] && wide="${_GH_APP_ITEM}"
      continue
    fi
    printf '%s\n' "${_GH_APP_ITEM}"
    return 0
  done <"${file}"
  [[ -n "${wide}" ]] || return 1
  printf '%s\n' "${wide}"
}

# Print the item of the * line (the default identity for reads). 0 found, 1 no * line, 2 malformed (fail closed).
_gh_app_default_route() {
  local file line
  file="$(_gh_app_routes_file)"
  [[ -r "${file}" ]] || return 1
  while IFS= read -r line || [[ -n "${line}" ]]; do
    line="${line%$'\r'}"
    [[ "${line%%[[:space:]]*}" == "*" ]] || continue
    if [[ "${line}" != "*"$'\t'* ]]; then
      _gh_app_err "the * line in ${file} has no TAB before its item; refusing to guess"
      return 2
    fi
    if ! _gh_app_split "${line#*$'\t'}"; then
      _gh_app_err "the * line in ${file} has a field that is not app_id=N or installation_id=N"
      return 2
    fi
    if [[ "${_GH_APP_ITEM}" != op://* ]]; then
      _gh_app_err "the * line in ${file} does not name an op:// item"
      return 2
    fi
    printf '%s\n' "${_GH_APP_ITEM}"
    return 0
  done <"${file}"
  return 1
}

# <op-item> <name>: print the field from its route lines. 0 found, 1 none, 2 malformed or conflicting.
_gh_app_item_field() {
  local want="$1" name="$2" file line f val="" star=""
  file="$(_gh_app_routes_file)"
  [[ -r "${file}" ]] || return 1
  while IFS= read -r line || [[ -n "${line}" ]]; do
    line="${line%$'\r'}"
    [[ -z "${line//[[:space:]]/}" || "${line}" =~ ^[[:space:]]*# || "${line}" != *$'\t'* ]] && continue
    if ! _gh_app_split "${line#*$'\t'}"; then
      if [[ "${_GH_APP_ITEM}" == "${want}" ]]; then
        # The * line (default identity) can share the item: name it when it is the bad one.
        f=""
        [[ "${line%%[[:space:]]*}" == "*" ]] && f=" (the * line)"
        _gh_app_err "a route for ${want} in ${file} has a field that is not app_id=N or installation_id=N${f}"
        return 2
      fi
      continue
    fi
    [[ "${_GH_APP_ITEM}" == "${want}" ]] || continue
    [[ "${line%%[[:space:]]*}" == "*" ]] && star=" (a * line also names this item)"
    while IFS= read -r f; do
      [[ -n "${f}" && "${f%%=*}" == "${name}" ]] || continue
      if [[ -n "${val}" && "${val}" != "${f#*=}" ]]; then
        _gh_app_err "routes for ${want} in ${file} disagree on ${name}${star}"
        return 2
      fi
      val="${f#*=}"
    done <<<"${_GH_APP_FIELDS}"
  done <"${file}"
  [[ -n "${val}" ]] || return 1
  printf '%s\n' "${val}"
}

# An ID for an item: the route line's field when present, else op read. Fails closed on a malformed field.
_gh_app_id() {
  local item="$1" name="$2" v rc=0
  v="$(_gh_app_item_field "${item}" "${name}")" || rc=$?
  ((rc == 2)) && return 2
  if ((rc != 0)); then
    v="$(_gh_app_op_read "${item}/${name}")" || return 1
  fi
  [[ "${v}" =~ ^[0-9]+$ ]] || return 1
  printf '%s\n' "${v}"
}

_gh_app_op_read() {
  command -v op >/dev/null 2>&1 || return 1
  op read "$1" 2>/dev/null
}

# Keychain service for an item: the item with op://<vault>/ removed.
_gh_app_keychain_service() {
  local s="${1#op://}"
  printf '%s\n' "${s#*/}"
}

# Print the key from the login Keychain. security -w prints data with newlines as hex: decode it.
_gh_app_keychain_key() {
  local svc acct out
  command -v security >/dev/null 2>&1 || return 1
  svc="$(_gh_app_keychain_service "$1")"
  acct="$(id -un)" || return 1
  out="$(security find-generic-password -s "${svc}" -a "${acct}" -w 2>/dev/null)" || return 1
  if [[ "${out}" != -----BEGIN* && "${out}" =~ ^[0-9a-fA-F]+$ ]]; then
    out="$(xxd -r -p <<<"${out}")" || return 1
  fi
  printf '%s\n' "${out}"
  out=""
}

# Key file for an item: <dir>/<Keychain service>.pem. For a host whose job has no unlocked login Keychain.
_gh_app_key_file() {
  local svc
  svc="$(_gh_app_keychain_service "$1")" || return 1
  printf '%s/%s.pem\n' "${GH_APP_KEY_DIR:-${HOME}/.config/gh-app-keys}" "${svc}"
}

# Print the key from the key file. Exit 1 no file; 2 a file that is unsafe or holds no PEM (the caller stops).
_gh_app_file_key() {
  local file mode out me
  file="$(_gh_app_key_file "$1")" || return 1
  [[ -e "${file}" || -L "${file}" ]] || return 1
  if [[ -L "${file}" || ! -f "${file}" || ! -O "${file}" ]]; then
    me="$(id -un)" || me="this user"
    _gh_app_err "refusing key file ${file}: not a regular file owned by ${me}"
    return 2
  fi
  mode="$(stat -c %a "${file}" 2>/dev/null || stat -f %Lp "${file}" 2>/dev/null)" || mode="?"
  if [[ "${mode}" != 600 && "${mode}" != 400 ]]; then
    _gh_app_err "refusing key file ${file}: mode ${mode}; it must be 600 or 400"
    return 2
  fi
  # Unreadable (a sandbox read-deny on this folder): treat as no file, so an agent session keeps the op path.
  if ! out="$(cat -- "${file}" 2>/dev/null)"; then
    _gh_app_err "key file ${file} is not readable here; trying 1Password"
    return 1
  fi
  if [[ "${out}" != -----BEGIN* ]]; then
    out=""
    _gh_app_err "refusing key file ${file}: it does not hold a PEM key"
    return 2
  fi
  printf '%s\n' "${out}"
  out=""
}

# Keyed on a hash of the whole item, so two items can never share a cache file.
_gh_app_cache_file() {
  local key
  key="$(printf '%s' "$1" | openssl dgst -sha256 -r)" || return 1
  key="${key%% *}"
  [[ "${key}" =~ ^[0-9a-f]{64}$ ]] || return 1
  printf '%s/gh-app-tokens/%s\n' "${XDG_CACHE_HOME:-${HOME}/.cache}" "${key}"
}

# Print the cached token for an item if it has more than the margin left.
_gh_app_cached_token() {
  local file exp="" tok="" now
  file="$(_gh_app_cache_file "$1")" || return 1
  [[ -f "${file}" && -O "${file}" ]] || return 1
  { IFS= read -r exp && IFS= read -r tok; } <"${file}" || return 1
  [[ "${exp}" =~ ^[0-9]+$ && "${tok}" =~ ^[A-Za-z0-9_.-]+$ ]] || return 1
  now="$(date +%s)"
  ((exp - now > _GH_APP_TOKEN_MARGIN)) || return 1
  printf '%s\n' "${tok}"
}

_gh_app_write_cache() {
  local item="$1" exp="$2" tok="$3" file dir tmp
  file="$(_gh_app_cache_file "${item}")" || return 1
  dir="${file%/*}"
  (umask 077 && mkdir -p "${dir}") || return 1
  chmod 700 "${dir}" || return 1
  tmp="$(umask 077 && mktemp "${dir}/.tmp.XXXXXX")" || return 1
  if ! printf '%s\n%s\n' "${exp}" "${tok}" >"${tmp}" || ! mv -f "${tmp}" "${file}"; then
    rm -f "${tmp}"
    return 1
  fi
}

_gh_app_b64url() { openssl base64 -A | tr '+/' '-_' | tr -d '='; }

# Write the PEM to $2. 1Password may flatten a pasted PEM onto one line: rebuild header, body at 64, footer.
_gh_app_write_pem() {
  local raw="$1" out="$2" kind body
  if [[ "${raw}" == *$'\n'* ]]; then
    printf '%s\n' "${raw}" >"${out}"
    return
  fi
  kind="$(sed -E 's/^-----BEGIN ([A-Z ]+)-----.*/\1/' <<<"${raw}")"
  body="$(sed -E 's/^-----BEGIN [A-Z ]+-----//; s/-----END [A-Z ]+-----$//' <<<"${raw}" | tr -d ' ')"
  {
    printf -- '-----BEGIN %s-----\n' "${kind}"
    fold -w 64 <<<"${body}"
    printf -- '-----END %s-----\n' "${kind}"
  } >"${out}"
}

# Mint a token for an item and cache it. Prints the token.
_gh_app_mint() {
  local item="$1" app_id inst_id raw keyfile now header payload sig jwt resp tok status msg rc=0 svc acct frc kf
  app_id="$(_gh_app_id "${item}" app_id)" || rc=$?
  if ((rc != 0)); then
    _gh_app_err "cannot read app_id from ${item} (route line or 1Password)"
    return "${rc}"
  fi
  inst_id="$(_gh_app_id "${item}" installation_id)" || rc=$?
  if ((rc != 0)); then
    _gh_app_err "cannot read installation_id from ${item} (route line or 1Password)"
    return "${rc}"
  fi
  # The login Keychain first (dotfiles#450), then the key file, then 1Password. A missing item fails at once, no dialog.
  if ! raw="$(_gh_app_keychain_key "${item}")" || [[ "${raw}" != -----BEGIN* ]]; then
    frc=0
    raw="$(_gh_app_file_key "${item}")" || frc=$?
    # A key file that is there but unsafe stops here: falling through to op could prompt where no one is.
    if ((frc == 2)); then
      raw=""
      return 1
    fi
    # The 1Password app appends ".pem" to an attachment renamed private_key, so try that name second.
    if ((frc != 0)) \
      && { ! raw="$(_gh_app_op_read "${item}/private_key")" || [[ "${raw}" != -----BEGIN* ]]; } \
      && { ! raw="$(_gh_app_op_read "${item}/private_key.pem")" || [[ "${raw}" != -----BEGIN* ]]; }; then
      raw=""
      svc="$(_gh_app_keychain_service "${item}")" || svc="?"
      acct="$(id -un)" || acct="?"
      kf="$(_gh_app_key_file "${item}")" || kf="the key file"
      _gh_app_err "cannot read a PEM private_key from the macOS Keychain (service '${svc}', account '${acct}')," \
        "from ${kf}, or from ${item} (1Password)"
      return 1
    fi
  fi
  keyfile="$(umask 077 && mktemp "${TMPDIR:-/tmp}/gh-app-key.XXXXXX")" || return 1
  trap 'rm -f "${keyfile}"; exit 130' INT TERM HUP
  now="$(date +%s)"
  header="$(printf '{"alg":"RS256","typ":"JWT"}' | _gh_app_b64url)"
  # iat 60 s back for clock drift; exp 9 min ahead (GitHub caps a JWT at 10).
  payload="$(printf '{"iat":%d,"exp":%d,"iss":"%s"}' $((now - 60)) $((now + 540)) "${app_id}" | _gh_app_b64url)"
  sig=""
  if _gh_app_write_pem "${raw}" "${keyfile}"; then
    sig="$(printf '%s.%s' "${header}" "${payload}" | openssl dgst -sha256 -sign "${keyfile}" 2>/dev/null | _gh_app_b64url)"
  fi
  rm -f "${keyfile}"
  trap - INT TERM HUP
  raw=""
  if [[ -z "${sig}" ]]; then
    _gh_app_err "could not sign the App JWT (bad private_key in ${item}?)"
    return 1
  fi
  jwt="${header}.${payload}.${sig}"
  # The status rides on the last line, so a 401 (bad key), a 404 (not installed) and no network read differently.
  if ! resp="$(printf 'header = "Authorization: Bearer %s"\n' "${jwt}" | curl -sS --max-time 30 -K - -X POST \
    -w '\n%{http_code}' -H 'Accept: application/vnd.github+json' -H 'X-GitHub-Api-Version: 2022-11-28' \
    "https://api.github.com/app/installations/${inst_id}/access_tokens")"; then
    _gh_app_err "could not reach GitHub to mint a token for installation ${inst_id}"
    return 1
  fi
  status="${resp##*$'\n'}"
  resp="${resp%$'\n'*}"
  if [[ "${status}" != 201 ]]; then
    msg="$(jq -r '.message // empty' <<<"${resp}" 2>/dev/null)" || msg=""
    _gh_app_err "GitHub answered HTTP ${status} for installation ${inst_id}: ${msg:-no message}"
    return 1
  fi
  tok="$(jq -r '.token // empty' <<<"${resp}" 2>/dev/null)" || tok=""
  if [[ ! "${tok}" =~ ^[A-Za-z0-9_.-]+$ ]]; then
    _gh_app_err "the token response for installation ${inst_id} held no token"
    return 1
  fi
  _gh_app_write_cache "${item}" $((now + _GH_APP_TOKEN_LIFETIME)) "${tok}" \
    || _gh_app_err "warning: could not cache the token; the next call mints again"
  printf '%s\n' "${tok}"
}

_gh_app_token() {
  _gh_app_cached_token "$1" || _gh_app_mint "$1"
}

# The SSH spellings of a GitHub path prefix $1 (owner/ or owner/repo.git) that git-config maps to HTTPS.
_gh_app_ssh_spellings() {
  local p="$1" h
  for h in git@github.com: github.com: git@ssh.github.com: ssh://git@github.com/ ssh://github.com/ \
    git+ssh://git@github.com/ ssh+git://git@github.com/ ssh://git@ssh.github.com:443/ ssh://git@ssh.github.com/; do
    printf '%s%s\n' "${h}" "${p}"
  done
}

# git-config: the -c key=value lines an agent's git gets, one per line. Exit 2 when the route file is missing, unreadable or malformed.
_gh_app_git_config() {
  local file line key item self helper p kind owners="" repos="" k
  file="$(_gh_app_routes_file)" || return 2
  if [[ ! -r "${file}" ]]; then
    _gh_app_err "route file ${file} is missing or unreadable"
    return 2
  fi
  self="$(_gh_app_self_dir)/gh-app-token.sh" || return 2
  while IFS= read -r line || [[ -n "${line}" ]]; do
    line="${line%$'\r'}"
    [[ -z "${line//[[:space:]]/}" || "${line}" =~ ^[[:space:]]*# ]] && continue
    [[ "${line%%[[:space:]]*}" == "*" ]] && continue
    key="$(_gh_app_lower "${line%%[[:space:]]*}")"
    if [[ "${line}" != *$'\t'* ]] || ! _gh_app_split "${line#*$'\t'}" || [[ "${_GH_APP_ITEM}" != op://* ]]; then
      _gh_app_err "route for ${key} in ${file} is malformed; no App routes for this command"
      return 2
    fi
    if [[ "${key}" =~ ^[a-z0-9._-]+/\*$ ]]; then
      owners="${owners}${key%/\*}/"$'\t'"${_GH_APP_ITEM}"$'\n'
    elif [[ "${key}" =~ ^[a-z0-9._-]+/[a-z0-9._-]+$ ]]; then
      repos="${repos}${key%.git}.git"$'\t'"${_GH_APP_ITEM}"$'\n'
    else
      _gh_app_err "route key ${key} in ${file} is not owner/repo or owner/*; no App routes for this command"
      return 2
    fi
  done <"${file}"
  # Owner lines first: a repo line's later reset then replaces its owner's helper for that repo.
  while IFS=$'\t' read -r p item; do
    [[ -z "${p}" ]] && continue
    k="credential.https://github.com/${p}"
    # Unset SHELLOPTS and BASH_ENV: an inherited xtrace would print the token on stderr.
    helper="!env -u SHELLOPTS -u BASHOPTS -u BASH_ENV $(printf '%q' "${BASH}") $(printf '%q' "${self}") git-credential-read $(printf '%q' "${item}")"
    while IFS= read -r kind; do
      printf 'url.https://github.com/%s.insteadOf=%s\n' "${p}" "${kind}"
    done < <(_gh_app_ssh_spellings "${p}")
    printf '%s\n' "${k}.helper=" "${k}.helper=${helper}" "${k}.useHttpPath=true"
  done <<<"${owners}${repos}"
}

# Percent-decode $1 (an ssh path may carry %2D and the like); the result is checked by _gh_app_spec_repo.
_gh_app_pct_decode() {
  local s="${1//+/%2B}"
  printf '%b' "${s//%/\\x}"
}

# Run the ssh git itself would pick, in git's order: GIT_SSH_COMMAND (as the wrapper recorded it), core.sshCommand, GIT_SSH, ssh.
_gh_app_ssh_run() {
  local orig="${_GIT_WRAPPER_SSH_ORIG:-}" prog="${_GIT_WRAPPER_SSH_PROG:-}"
  if [[ -z "${orig}" ]]; then
    orig="$(command git config --get core.sshCommand 2>/dev/null)" || orig=""
  fi
  if [[ -n "${orig}" ]]; then
    sh -c "${orig} \"\$@\"" "${orig}" "$@"
  elif [[ -n "${prog}" ]]; then
    "${prog}" "$@"
  else
    ssh "$@"
  fi
}

# A host as ssh compares it: lowercase, no [ ] around an IPv6 literal, no trailing dot.
_gh_app_norm_host() {
  local h
  h="$(_gh_app_lower "$1")"
  h="${h#[}"
  h="${h%]}"
  while [[ "${h}" == *. ]]; do h="${h%.}"; done
  printf '%s\n' "${h}"
}

# 0 when a normalised host is GitHub by name or an IP literal (v6, or v4 of 1-4 parts, each decimal, octal or hex).
_gh_app_maybe_github() {
  local part='(0x[0-9a-f]*|[0-9]+)'
  case "$1" in
    github.com | ssh.github.com | www.github.com) return 0 ;;
    *:*) return 0 ;;
    *) ;;
  esac
  [[ "$1" =~ ^(${part}\.){0,3}${part}$ ]]
}

# ssh-guard <ssh args>: GIT_SSH_COMMAND for an agent's git. It refuses SSH to a routed GitHub repo and runs git's ssh otherwise.

# The SSH guard is a second layer that gives a clear refusal; a text check on ssh arguments cannot be complete.

# The boundary that stops an agent reading as Andrew over SSH is the sandbox's deny on the SSH private keys.

# A routed, dotted (. or ..) or unparseable path, or no route file, is judged by the host the real ssh command reports with -G.
_gh_app_ssh_guard() {
  local a host cmd path seg file repo rc=0 why="" eff
  for a in "$@"; do
    # git's ssh-variant probe: run it as git would.
    if [[ "${a}" == -G ]]; then
      _gh_app_ssh_run "$@"
      return
    fi
  done
  if (($# < 2)); then
    _gh_app_ssh_run "$@"
    return
  fi
  host="${*: -2:1}"
  host="$(_gh_app_norm_host "${host##*@}")"
  cmd="${*: -1}"
  path="${cmd#* }"
  path="${path#\'}"
  path="${path%\'}"
  path="$(_gh_app_pct_decode "${path#/}")"
  local -a segs=()
  IFS=/ read -r -a segs <<<"${path}"
  for seg in ${segs[@]+"${segs[@]}"}; do
    [[ "${seg}" == . || "${seg}" == .. ]] && why="its path has a . or .. segment"
  done
  file="$(_gh_app_routes_file)" || file=""
  if [[ -z "${why}" && (-z "${file}" || ! -r "${file}") ]]; then
    why="route file ${file:-?} is missing or unreadable"
  fi
  if [[ -z "${why}" ]]; then
    repo="$(_gh_app_spec_repo "${path}")"
    if [[ -z "${repo}" ]]; then
      why="its path cannot be parsed as owner/repo"
    else
      _gh_app_route "${repo}" >/dev/null || rc=$?
      case "${rc}" in
        0) why="${repo} is routed to a GitHub App (gh-app-routes.conf)" ;;
        1) ;;
        *) why="route file ${file} is malformed, so it cannot tell if ${repo} is routed" ;;
      esac
    fi
  fi
  if [[ -z "${why}" ]]; then
    _gh_app_ssh_run "$@"
    return
  fi
  if ! _gh_app_maybe_github "${host}"; then
    # The ssh command's own -G says where it would really go (-o HostName, -F, ~/.ssh/config). No answer: refuse.
    eff="$(_gh_app_ssh_run -G "${@:1:$#-1}" </dev/null 2>/dev/null | awk '$1 == "hostname" { print $2; exit }')" || eff=""
    if [[ -z "${eff}" ]]; then
      _gh_app_err "refusing SSH to ${host}: ${why}, and the ssh command's -G gave no hostname, so it cannot tell if this is GitHub"
      return 255
    fi
    eff="$(_gh_app_norm_host "${eff}")"
    if ! _gh_app_maybe_github "${eff}"; then
      _gh_app_ssh_run "$@"
      return
    fi
    host="${host} (ssh resolves it to ${eff})"
  fi
  _gh_app_err "refusing SSH to ${host}: ${why}. An agent reads routed GitHub repos over HTTPS as the App."
  _gh_app_err "this URL spelling was not mapped to HTTPS; use git@github.com:<owner>/<repo>.git or https://github.com/<owner>/<repo>.git"
  return 255
}

_gh_app_main() {
  local cmd="${1:-}" item="" spec repo rc=0 tok line host="" proto="" path="" file exp now
  case "${cmd}" in
    route)
      repo="$(_gh_app_spec_repo "${2:-}")"
      [[ -n "${repo}" ]] || return 1
      _gh_app_route "${repo}"
      return
      ;;
    owner-route)
      # Only an owner/* line answers: a call that names an owner but no repo has no repo line to match.
      spec="$(_gh_app_lower "${2:-}")"
      [[ "${spec}" =~ ^[a-z0-9._-]+$ ]] || return 1
      _gh_app_route "${spec}/*"
      return
      ;;
    default-route)
      _gh_app_default_route
      return
      ;;
    repo)
      repo="$(_gh_app_spec_repo "${2:-}")"
      [[ -n "${repo}" ]] || return 1
      printf '%s\n' "${repo}"
      return 0
      ;;
    ensure)
      [[ "${2:-}" == op://* ]] || return 2
      _gh_app_token "$2" >/dev/null
      return
      ;;
    git-config)
      _gh_app_git_config
      return
      ;;
    ssh-guard)
      shift
      _gh_app_ssh_guard "$@"
      return
      ;;
    git-credential | git-credential-read)
      item="${2:-}"
      # Answer only a get for https://github.com/<path> whose repo routes to this item; ignore store/erase.
      while IFS= read -r line && [[ -n "${line}" ]]; do
        case "${line}" in
          host=*) host="${line#host=}" ;;
          protocol=*) proto="${line#protocol=}" ;;
          path=*) path="${line#path=}" ;;
          *) ;;
        esac
      done
      [[ "${3:-}" == "get" ]] || return 0
      spec=""
      # The git wrapper sets credential.useHttpPath, so git sends path=; without it, refuse rather than guess.
      if [[ "${proto}" == "https" && "${host}" == "github.com" && "${item}" == op://* ]]; then
        repo="$(_gh_app_spec_repo "${path}")"
        if [[ -n "${repo}" ]]; then
          spec="$(_gh_app_route "${repo}" 2>/dev/null)" || spec=""
        fi
      fi
      if [[ -z "${spec}" || "${spec}" != "${item}" ]]; then
        # The read helper is scoped to a routed URL: quit=1 stops git, else it would prompt or try another credential.
        if [[ "${cmd}" == git-credential-read ]]; then
          _gh_app_err "no App token for https://${host}/${path}: it does not route to ${item}; refusing"
          printf 'quit=1\n'
        fi
        return 0
      fi
      if ! tok="$(_gh_app_token "${item}")"; then
        [[ "${cmd}" == git-credential-read ]] && printf 'quit=1\n'
        return 1
      fi
      printf 'username=x-access-token\npassword=%s\n' "${tok}"
      # Said only when a token is handed out, so it never claims App routing for a read that went another way.
      [[ "${cmd}" == git-credential-read ]] && printf '[git] Reading %s as the GitHub App over HTTPS (gh-app-routes.conf).\n' "${repo}" >&2
      return 0
      ;;
    check)
      repo="$(_gh_app_spec_repo "${2:-}")"
      item="$(_gh_app_route "${repo:-none}")" || rc=$?
      if ((rc != 0)); then
        file="$(_gh_app_routes_file)" || file="?"
        [[ "${rc}" -eq 2 ]] && printf '%s: malformed route (route file %s)\n' "${repo}" "${file}" && return 2
        printf '%s: not routed (route file %s)\n' "${repo:-${2:-}}" "${file}"
        return "${rc}"
      fi
      _gh_app_token "${item}" >/dev/null || return 1
      file="$(_gh_app_cache_file "${item}")" || return 1
      exp="$(head -1 "${file}" 2>/dev/null)" || exp=""
      now="$(date +%s)"
      if [[ "${exp}" =~ ^[0-9]+$ ]]; then
        printf '%s: routed to %s; token cached, %s min left\n' "${repo}" "${item}" "$(((exp - now) / 60))"
      else
        printf '%s: routed to %s; token minted but not cached (each call mints)\n' "${repo}" "${item}"
      fi
      return 0
      ;;
    --item)
      item="${2:-}"
      shift 2 || true
      ;;
    "" | -h | --help)
      _gh_app_usage
      [[ -n "${cmd}" ]]
      return
      ;;
    *) ;;
  esac
  spec="${1:-}"
  if [[ -z "${spec}" || "${spec}" == */* ]]; then
    _gh_app_err "usage: gh-app-token.sh [--item <op-item>] <owner>"
    return 2
  fi
  if [[ -z "${item}" ]]; then
    spec="$(_gh_app_lower "${spec}")"
    item="$(_gh_app_route "owner:${spec}")" || {
      _gh_app_err "no route names owner '${spec}'"
      return 1
    }
  fi
  _gh_app_token "${item}"
}

if [[ "${BASH_SOURCE[0]}" == "${0}" ]]; then
  # An inherited SHELLOPTS=xtrace would trace the token; the git-config helper also unsets it.
  set +x
  set -uo pipefail
  _gh_app_main "$@"
  exit $?
fi
