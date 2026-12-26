# Git Configuration

Personal git configuration with custom hooks, optimized diff settings, and modern best practices.

## Overview

This directory contains centralized git configuration that applies to all repositories on this system.

**Location**: `~/.config/git/`
**XDG**: Git automatically uses `~/.config/git/config` per XDG Base Directory spec

## Structure

```
git/
├── config              # Main git configuration
├── agent-identity      # Agent sessions only: App bot identity in App-routed repos
├── agent-identity-*    # One bot [user] block per App-routed owner
├── gitignore_global    # Global gitignore patterns
├── ignore              # Additional ignore patterns
├── hooks/              # Custom git hooks
│   ├── lint-shell.sh   # Shell script linting with auto-fix
│   ├── lib-symlink-exclusions.sh  # Which repo files are NOT symlinked to ~/.config
│   ├── lib-symlink-repair.sh      # Repairs ~/.config symlinks clobbered by atomic writes
│   ├── pre-commit      # Pre-commit hook (delegates to repo or global)
│   ├── commit-msg      # Commit-msg hook (conventional-commits validation + AI review)
│   ├── post-checkout   # Post-checkout hook (lockfile reinstall, then the template hook)
│   ├── post-merge      # Post-merge hook (lockfile reinstall)
│   ├── post-rewrite    # Post-rewrite hook (lockfile reinstall when a rebase ends)
│   ├── lockfile-reinstall.sh  # Runs npm ci / pnpm install when the top-level lockfile changed
│   └── pre-push        # Pre-push hook (syncs configs to GitHub repos)
├── template/           # init.templateDir contents
│   ├── .claude-template/  # .claude/ scaffold copied into new repos
│   └── hooks/
│       └── post-checkout  # Canonical .claude/ scaffolder + gitignore policy
└── README.md           # This file
```

## Configuration Highlights

### Diff & Merge Settings

- **Algorithm**: `histogram` - Better rename detection than default Myers algorithm
- **Conflict style**: `zdiff3` - Shows original + both sides + common ancestor
- **Custom prefixes**: `SRC` and `DST` instead of `a/` and `b/` for better readability
- **Color moved**: Highlights moved code blocks in diffs
- **Mnemonic prefixes**: Uses `i/` (index) and `w/` (working tree) prefixes

### Performance Optimizations

- **fsmonitor**: File system monitor for faster status in large repos
- **untrackedCache**: Caches list of untracked files for performance
- **Auto-correct**: Suggests autocorrected commands, runs after two seconds

### Workflow Settings

- **Default branch**: `main` (not `master`)
- **Pull strategy**: Rebase (cleaner history than merge commits)
- **Push behavior**:
  - `autoSetupRemote` - Automatically sets up tracking
  - `followTags` - Pushes annotated tags with commits
- **Fetch behavior**:
  - Prunes stale remote-tracking branches
  - Prunes stale tags
  - Fetches from all remotes (not just origin)

### Rebase Settings

- **autoSquash**: Automatically reorders and marks fixup! commits
- **autoStash**: Stashes uncommitted changes before rebase
- **updateRefs**: Updates branch pointers during rebase

### Conflict Resolution

- **rerere** (reuse recorded resolution): Remembers how you resolved conflicts and auto-applies them if they recur

## Codex sessions

`CODEX_THREAD_ID` or `CODEX_SESSION_ID` selects the isolated Codex path.
These sessions skip CC-specific AI review, personify length/prose approval,
local-review coaching, Claude receipt updates, and Claude scaffolding.
They also leave unrelated application symlink repair to the installer.

Protected branches, Conventional Commits validation, deterministic global
and repository linters, security scans, project tests, GitHub identity
routing, and server-side required checks/reviews remain in force. Skipped
CC gates are named in hook output; no `--no-verify` switch is needed.

Codex merges use `bash/gh-codex-merge.sh`, independently of Claude. The human
key is the account selected by the existing owner-to-human routing
(`twistedmelonman` for the personal repositories); it must currently have
write access and an undismissed approval of the exact live PR head. The
second key is the selected GitHub App installation identity. Personal-token
merge fallback is refused.

The authorizer requires an open, non-draft, approved, cleanly mergeable PR,
active branch rules requiring approval of the last push, and a nonempty
set of passing required checks. It paginates reviews/rules, rechecks PR
state, then supplies `--match-head-commit` to the ordinary CLI merge. GitHub
continues enforcing branch protections at merge time. Read errors, stale
heads, unavailable protection data, and failed/pending/skipped required
check buckets block. Classic-protection-only repositories need equivalent
active rules before this route can authorize them.

The head constraint is atomic at GitHub. Routed-human approval/permission
reads are preflight checks rather than an atomic review-state lock; GitHub
independently enforces the configured branch rules at merge time.

Use an explicit PR number or canonical GitHub PR URL and one immediate
method, for example `gh pr merge 7 -R smartwatermelon/example --squash`.
`--merge`, `--rebase`, `--match-head-commit`, and `--delete-branch` are also
supported. Admin overrides, auto-merge modes, implicit branch selection,
and other flags are refused without echoing their values. Merge queues
are refused because the CLI can implicitly enable deferred auto-merge.
Failed merges are not retried automatically.
Direct REST/GraphQL merge bypasses remain blocked; other sessions retain
their existing behavior. No Claude hook, authorization receipt, or AI
reviewer is involved in the Codex route.

Regression coverage: `bash bash/tests/run-tests.sh codex-hook-isolation`.
Merge coverage: `bash bash/tests/run-tests.sh gh-wrapper-codex-merge`.

Existing shells retain exported functions. Reload them after updating with
`source ~/.config/bash/gh-wrapper.sh`.

API contracts: [CLI head constraint](https://cli.github.com/manual/gh_pr_merge),
[review pagination](https://docs.github.com/en/rest/pulls/reviews#list-reviews-for-a-pull-request),
and [active branch rules](https://docs.github.com/en/rest/repos/rules#get-rules-for-a-branch).

## Git Hooks

All hooks are configured via `core.hooksPath` to use this directory instead of per-repo `.git/hooks/`.

### pre-commit

**Purpose**: Runs the global pre-commit framework configuration, then any repository-local one
**File**: `hooks/pre-commit`

**Behavior**:

1. Blocks commits to `main`/`master`
2. Runs the global config (`~/.config/pre-commit/config.yaml`, from `pre-commit/config.yaml`)
3. If the repo has `.pre-commit-config.yaml`, runs it next. It adds repo-specific hooks; it does not replace the global config
4. Blocks the commit if either run failed. Both run even when the first fails, so one attempt shows every error
5. Runs the repo's executable `.project-hooks/pre-commit`, if present

A missing global config is an error even when a local config exists. See
[`pre-commit/README.md`](../pre-commit/README.md#integration-with-git-hooks).

**Integration**: Works with [pre-commit framework](https://pre-commit.com/) configurations in individual repos

#### Symlink repair

Before linting, the hook sources `hooks/lib-symlink-repair.sh` and runs a
repair pass. Editors and tools that write atomically (write a temp file,
rename it over the target) replace a symlink with a regular file. The pass
walks `git ls-files`, finds `~/.config` entries that are regular files where
a symlink belongs, copies any changed content back into the repo, and
restores the link.

It decides which files it manages using `_symlink_is_excluded()` from
`hooks/lib-symlink-exclusions.sh` — the same list `install.sh` uses to decide
what to symlink in the first place. The two must agree; see
[What does not get symlinked](../README.md#what-does-not-get-symlinked).

`lib-symlink-repair.sh` is sourced from two different places, so it resolves
the exclusion list without assuming the caller's cwd or environment:

1. The sibling of its own fully-resolved path. The hook sources the deployed
   copy at `~/.config/git/hooks/lib-symlink-repair.sh`, which is a symlink
   into the repo; bash reports the symlink in `BASH_SOURCE`, so following it
   is what lands back inside the repo.
2. Its literal sibling directory.
3. `${REPO_DIR}/git/hooks/`.

If none resolve, it fails **closed** — `_symlink_is_excluded()` returns true
for everything, so the repair pass manages nothing rather than touching files
it has no list for.

#### Bypassing pre-existing zizmor findings

The `zizmor` hook (GitHub Actions security lint) checks the whole workflow
file on every run, not just your staged diff. This means a pre-existing
finding elsewhere in the file can block a commit even when your actual
change is unrelated and one line long — awkward in repos with strict
no-drive-by-cleanup norms that forbid bundling unrelated fixes into your
commit.

The supported escape hatch is to skip the hook for that commit:

```bash
SKIP=zizmor git commit
```

Tradeoff: this also skips checking your own newly-staged lines for zizmor
findings. If you want assurance your change didn't introduce a new
finding, run `zizmor <file>` manually against the changed file afterward
and check whether any reported findings' line ranges overlap your diff.

### commit-msg

**Purpose**: Validates Conventional Commits format and runs AI code review — this is the primary AI-review entry point
**File**: `hooks/commit-msg`

**Behavior**:

1. Skips merge commits and WIP/fixup/squash commits (`fixup!`, `squash!`, `wip:`, `WIP:`)
2. Validates the commit message subject against the Conventional Commits pattern: `<type>(<scope>)!?: <description>` (valid types: `feat`, `fix`, `docs`, `style`, `refactor`, `test`, `chore`, `perf`, `ci`, `build`, `revert`; optional scope; trailing `!` marks a breaking change); warns (non-blocking) if the subject exceeds 72 characters
3. If validation passes, runs AI code review via `~/.claude/hooks/run-review.sh` against the staged diff, forwarding the in-progress commit message file so the reviewer sees both the code change and the author's stated intent
4. Blocks the commit if either validation or review fails

**Why here (not pre-commit)**: Git only materializes the commit message on disk by the time `commit-msg` fires — during `pre-commit`, `COMMIT_EDITMSG` still contains the *previous* commit's message (per `man githooks`). Because this hook runs before the commit object exists, `run-review.sh` logs the parent commit hash; `post-commit` later patches the review log with the real commit hash.

**Integration**: Works with `~/.claude/hooks/run-review.sh` (AI code review) and the `post-commit` hook (hash patching)

### pre-push

**Purpose**: Syncs configuration files to GitHub repos before pushing
**File**: `hooks/pre-push`

**Behavior**:

1. Detects if remote is GitHub
2. Checks if `.github/workflows/` exists and uses config files
3. Creates/updates hardlinks from global configs to `.github/workflows/`:
   - `.shellcheckrc` → `${HOME}/.config/shellcheck/.shellcheckrc`
   - `.yamllint` → `${HOME}/.config/yamllint/config`
4. Stages updated configs for inclusion in push
5. Falls back to copying if hardlinks fail (cross-filesystem)

**Why**: Ensures CI workflows use same linting rules as local development

**Also runs AI review**: on non-main branches with a diff against `main`, the hook runs `~/.claude/hooks/run-review.sh` in `--mode=full-diff`. That pass reports its findings to stderr and gates the push on its exit code; it **files no GitHub issues**. `--mode=codebase` used to run here in parallel and was the only thing on the push path that filed issues. It was removed from the push path — see `dev-env/docs/plans/2026-08-26-review-pipeline-redesign-design.md` §1 — because a whole-codebase scan hunts pre-existing defects, which do not appear between pushes. The mode itself remains in `run-review.sh` for weekly and on-demand use. The reviewer lives in claude-config; if `run-review.sh` moves, the docs move with it.

### post-checkout

**Purpose**: Scaffolds `.claude/` infrastructure into newly created repos, and records a tracking policy for what it created
**Files**: `hooks/post-checkout` (thin delegate resolved via `core.hooksPath`) -> `template/hooks/post-checkout` (the canonical hook)

Before it hands over to the template hook, the delegate runs the [lockfile reinstall](#post-merge-post-rewrite-and-post-checkout-lockfile-reinstall) for a branch switch. That step never changes the delegate's exit status.

**Behavior**:

1. Exits unless git reports a branch checkout (`$3 == 1`)
2. Exits if `.claude/` already exists
3. Copies `template/.claude-template/` to `.claude/`
4. Records `.claude/` as ignored, subject to the guards below

**Why ignore by default**: the scaffold is generated content the hook can reproduce on demand, and the other common inhabitant of `.claude/` (`settings.local.json`) is machine-local by Claude Code's own `.local.` naming convention. Without a recorded decision, each repo's `.claude/` ended up tracked or ignored by whoever touched it next — a survey of 27 repos found 14 tracking it, 12 ignoring it, and 1 doing neither, all holding byte-identical content (smartwatermelon/dotfiles#220).

**Where the entry goes**:

- **`.gitignore`** normally — the shared, committed policy.
- **`.git/info/exclude`** when `.gitignore` is already tracked. Rewriting a committed `.gitignore` would leave every fresh clone holding a *modified tracked file*, which breaks `git diff --exit-code` checks, `git describe --dirty`, and any `git commit -a` that would sweep the line into an unrelated commit. Writing to `info/exclude` has the same effect on `.claude/`, stays local to that clone, and leaves the tree clean.

**Guards — the hook writes only into a genuinely fresh repo that hasn't already decided**:

- **Fresh clone/init only.** `post-checkout` also fires with `$3 == 1` on `git checkout -b` and on `git worktree add`. Two signals separate those from a real clone or init:
  - `prev_head` (`$1`) is the null SHA on clone and init, but the commit you moved away from on a branch switch — that rules out `git checkout -b`.
  - A *linked worktree* also reports the null SHA, so `prev_head` alone is not enough. A linked worktree's `--git-dir` (`<repo>/.git/worktrees/<name>`) differs from its `--git-common-dir`, whereas a main work tree's two agree. This matters because a new worktree's `.claude/` is absent — the parent repo ignores it, so it never materializes — which means the "does `.claude/` exist" no-op does *not* fire, and without this check the hook would write into an established repo.
- **Already tracked.** If any path under `.claude/` is in the index, the hook writes nothing. `.gitignore` has no effect on already-tracked files, so adding the line would leave the repo claiming a policy it isn't following.
- **Already ignored.** Checked with `git check-ignore -q .claude/`, which consults `.gitignore`, `.git/info/exclude`, and any global `core.excludesFile` in one call. Grepping `.gitignore` alone would miss the `info/exclude` case and promote someone's deliberate private hold to a shared committed policy.
- **Non-regular target.** A `.gitignore` that is a symlink or directory is skipped. `-e` follows symlinks, so a dangling link reports neither `-e` nor `-w`; the hook tests `-L` explicitly rather than walking into a failing write.

**Failure tolerance**: every write is `|| return 0`, and the whole step is called with `|| true`. A `post-checkout` that exits non-zero makes `git clone` itself exit 1 *after* the files have already landed — a far worse outcome than skipping the ignore line. Because this hook is global via `core.hooksPath` and fires on every clone, init, and branch switch on this machine, it does nothing rather than write whenever the state is ambiguous.

**Sharing part of `.claude/`**: negate the specific paths.

```gitignore
.claude/
!.claude/skills/
!.claude/pre-launch.sh
```

**Diagnosing an existing repo**: `git check-ignore -v .claude/` prints the source file and line, which distinguishes a `.gitignore` entry from a `.git/info/exclude` one.

**Tests**: `bash/tests/test-post-checkout-gitignore.sh` drives real `git clone`, `git checkout -b`, and worktree creation through the hook and asserts each guard plus the exit code; `bash/tests/test-post-checkout-hookspath.sh` covers delegate resolution via `core.hooksPath`.

### New-repo note (`git init` and `gh repo create`)

This is not a hook. `bash/git-wrapper.sh` and `bash/gh-wrapper.sh` print a short note on stderr when you start a repo by hand. It points at the supported way: run `~/Developer/github-workflows/new-repo.sh <owner>/<name>`, then clone ([runbook](https://github.com/smartwatermelon/dev-env/blob/main/docs/runbooks/new-repo.md)).

**Why**: the global hooks block commits and pushes on `main`. A repo started with a bare `git init` can't get its first `main` commit to GitHub.

**Behavior**:

- The note never blocks or prompts. It doesn't change stdout or the exit status.
- It prints only when stderr is a terminal. `NEW_REPO_NOTE=1` forces it and `NEW_REPO_NOTE=0` hides it.
- `git init` stays silent on a repo that already has an `origin` or a commit.
- `gh repo create` stays silent when the template is `smartwatermelon/repo-template`, because that is the script's own call.

**Tests**: `bash/tests/test-git-wrapper-new-repo-note.sh` and `bash/tests/test-gh-wrapper-new-repo-note.sh`.

### post-merge, post-rewrite and post-checkout: lockfile reinstall

**Purpose**: Brings `node_modules` up to date when a pull, merge, rebase or branch switch changes the repo's top-level lockfile (smartwatermelon/dotfiles#520).
**Files**: `hooks/post-merge`, `hooks/post-rewrite` and `hooks/post-checkout` each call the shared helper, `hooks/lockfile-reinstall.sh`, as their first step.

| Lockfile at the top level | Command |
| --- | --- |
| `package-lock.json` | `npm ci` |
| `pnpm-lock.yaml` | `pnpm install --frozen-lockfile` |

Yarn is not covered.

**When it runs**: only when the top-level lockfile changed *and* `node_modules` exists. A lockfile under `packages/` or inside `node_modules/` does not count. Without `node_modules` (a fresh clone, a new worktree) it does nothing, so `git worktree add` stays fast. When nothing changed it prints nothing.

**Output**: one line before the install (`[lockfile-reinstall] package-lock.json changed: running npm ci`), the package manager's own output, then one result line. All of it goes to stderr.

**Skip it for one command**: `SKIP_LOCKFILE_REINSTALL=1 git pull`. The hook prints one line saying the install was skipped.

**When the install fails**: git still succeeds, and the hook prints:

```text
[lockfile-reinstall] !!! npm ci FAILED (exit 1) in /path/to/repo
[lockfile-reinstall] !!! npm ci deletes node_modules before it installs, so node_modules is now missing or incomplete.
[lockfile-reinstall] !!! Re-run it: cd '/path/to/repo' && npm ci
```

**Which event does the work**:

- **Pull and merge**: `post-merge`, comparing `ORIG_HEAD` with `HEAD`. If `ORIG_HEAD` is missing, or is not an ancestor of `HEAD` (stale), the hook does not compare. It prints one line asking you to reinstall yourself if needed.
- **Squash merge** (`git merge --squash`): `HEAD` does not move, so the hook compares the staged lockfile with `HEAD`.
- **Branch switch**: `post-checkout`, only when `$3 == 1` and the two commits differ.
- **Rebase**, including `git pull` here, since `pull.rebase = true`: the rebase fires `post-checkout` at the start and `post-rewrite` at the end. The install runs once, in `post-rewrite`, comparing the pre-rebase tip (`rebase-merge/orig-head`, or `ORIG_HEAD` for the apply backend) with `HEAD`. A rebase with nothing to replay (a fast-forward) fires no `post-rewrite`, so its `post-checkout` installs. An aborted rebase installs nothing.
- **Bisect**: never installs. Git offers no hook for the end of a bisect, because `git bisect reset` still runs with bisect state present. Instead, each bisect checkout that changes the lockfile prints one line.
- **Cherry-pick and revert sequences** fire none of these hooks.

**Both lockfiles present**: a `packageManager` field in `package.json` decides (`npm@…` or `pnpm@…`). Its lockfile is the one that counts, and a change to the other is ignored. Another manager, such as yarn, means no install. With no `packageManager` field the hook follows the lockfile that changed. If both changed, it installs nothing and says so.

**Never fails git**: every path exits with status zero. This matters for `post-checkout`, whose exit status becomes the exit status of `git checkout` and `git switch` commands. Git ignores the exit status of the `post-merge` and `post-rewrite` hooks. GUI clients and launchd jobs can give git a different `PATH` from a login shell. If the package manager is not on that `PATH`, the hook prints one line and skips.

**Concurrency**: a lock stops two git commands from running two installs at once. The lock is `lockfile-reinstall.lock` in the work tree's own git dir, a symlink to the owner's pid. If the lock is held, the second command prints one line and skips; it never waits. A lock is stale when its pid no longer exists or when it is over an hour old.

**Environment**: the install runs at the top of the work tree. It first unsets git's repository variables: `GIT_DIR` and the others that `git rev-parse --local-env-vars` lists. Otherwise a git dependency or a `prepare` script could act on this repo instead of its own.

**Lifecycle scripts**: `npm ci` and `pnpm install` run install scripts. The hook passes no `--ignore-scripts`, so a pull that changes the lockfile now runs the new commit's scripts without anyone typing the install. npm 12 blocks dependency install scripts unless `allowScripts` in `package.json` or `allow-scripts` in npm config permits them. The root project's own `preinstall`, `install`, `postinstall` and `prepare` scripts still run.

**Deploying**: `install.sh --sync` creates the new `~/.config/git/hooks/` links (`post-merge`, `post-rewrite`, `lockfile-reinstall.sh`). Until then only the `post-checkout` part runs; it finds the helper beside its resolved path.

**Tests**: `bash/tests/test-lockfile-reinstall.sh` drives real git commands in temp repos against stub `npm`, `pnpm` and `rm`. It aborts before any hook can fire unless every stub is in place.

### lint-shell.sh

**Purpose**: Auto-fix shell scripts with shellcheck + shfmt
**File**: `hooks/lint-shell.sh`

**Tools used**:

- **shellcheck**: Static analysis and linting
- **shfmt**: Formatting (2-space indent, case indent, binary ops on left)

**Behavior**:

1. Runs shellcheck in diff mode for each shell file
2. Applies auto-fixes using patch
3. Runs shfmt for formatting
4. Reports summary: ✅ fixed, ❌ remaining issues, 🎉 clean
5. Exits non-zero if unfixable issues remain

**Exclusions**:

- SC2312 globally excluded (command substitution masking exit codes)

**Temporary files**: Creates atomic temp files in same directory, cleaned up via trap

## Ignores

### gitignore_global

System-wide gitignore patterns that apply to all repos:

- OS artifacts (.DS_Store, Thumbs.db)
- Editor files (.vscode/, .idea/, *.swp)
- Common build artifacts

**Path**: Set in `core.excludesfile`

### ignore

Additional local ignore patterns for this config directory.

## Best Practices

### When to Edit

- **User identity** (`user.name`, `user.email`): Set before first commit
- **Aliases**: Add frequently-used command shortcuts under `[alias]`
- **Diff settings**: Customize diff algorithm or color scheme
- **Hooks**: Modify hook behavior or add new hooks

### When NOT to Edit

- **Per-repo settings**: Use repo's `.git/config` for repo-specific settings
- **Credentials**: Use credential helpers, not plain config
- **Experimental settings**: Test in a scratch repo first

## Troubleshooting

### Hooks not running

Check that `core.hooksPath` points to this directory:

```bash
git config --get core.hooksPath
# Should output: ~/.config/git/hooks
```

### Pre-commit hook fails

If pre-commit framework is not installed:

```bash
pipx install pre-commit
```

For repo-specific hooks, run:

```bash
pre-commit install
```

### Shellcheck issues

Install shellcheck and shfmt:

```bash
brew install shellcheck shfmt
```

### Config not applying

Verify config file location:

```bash
git config --list --show-origin | grep config
```

## References

- [Git SCM Documentation](https://git-scm.com/docs/git-config)
- [How Git Core Devs Configure Git](https://blog.gitbutler.com/how-git-core-devs-configure-git/)
- [Pre-commit Framework](https://pre-commit.com/)
- [ShellCheck](https://www.shellcheck.net/)
- [shfmt](https://github.com/mvdan/sh)
