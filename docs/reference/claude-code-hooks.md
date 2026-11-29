Reference — Claude Code hooks

# Claude Code hooks

Scope: how this repo wires the machine-global Claude Code hooks, how the settings merge treats them, and which command forms the Bash guards refuse. Read it before writing or debugging a hook, or when a Bash or Edit call is refused without naming the form that caused it. Hook behaviour cites code.claude.com/docs/en/hooks and /permissions. **Observed** marks what was seen in sessions, not read in docs or source.

## Layout and wiring

- Scripts live in `home/dot_claude/hooks/`, which lands at `~/.claude/hooks/`. Tests live in `home/dot_claude/hooks/tests/`. The managed `hooks` block in `home/.chezmoitemplates/claude-settings-merge` wires them, and `home/dot_claude/modify_settings.json.tmpl` includes that block.
- Ids follow `<event>:<purpose>`, and the Bash checks `pre:bash:<check>` (`pre:bash:block-dangerous-git`, `stop:verify`). `HOOKS_DISABLED=<id>[,<id>]` turns one off; `isHookEnabled` in `lib/hook-flags.js` reads it. Other shared helpers: `lib/hook-io.js` (stdin), `lib/git.js`, `lib/shell.js` (segment splitting, wrapper unwrapping, `cd` tracking), `lib/transcript.js`.

| Event | Matcher | Hook | Job |
|---|---|---|---|
| PreToolUse | `Bash` | `pre-bash-dispatcher.js` | Runs the Bash checks below in order; the first exit 2 blocks, as does a check that throws |
| PreToolUse | `Bash`, `if: Bash(*git*)` | `git-commit-precheck.sh` | The harness commits with `core.hooksPath=/dev/null`, so this runs the repo's lefthook pre-commit and gitleaks on staged files, plus `public-leaks.gitleaks.toml` in a public GitHub repo |
| PreToolUse | `Bash\|PowerShell\|Monitor` | `dcg-unattended-ask.js` | Turns a dcg "ask" into a deny in an unattended session (`claude -p`, SDK, scheduled runs) |
| PreToolUse | Artifact, Claude Docs, Azure DevOps `wit_` tools | `work-safety-ask.js` | Asks before creating an artifact or doc, or writing a work item |
| PreToolUse | `Edit\|Write` | `edit-governance-guard.cjs` | Denies edits to governance surfaces unless an unlocking command ran this session (also wired at UserPromptExpansion) |
| PreToolUse | `Edit\|Write` | `~/.hub/hooks/block-windows-root-files.cjs` | Lives in hub; skipped when the file is absent |
| PostToolUse | `Edit\|Write` | `post-edit-format.js` | Formats and lints the edited file; only a lint error on a changed line blocks |
| Stop | | `stop-verify.js` | Typechecks changed TypeScript in a moon workspace before the turn ends |
| Stop | | `stop-reply-paths.js` | In a T3 Code session, sends back a reply that names by relative path a file not found here (pingdotgg/t3code#29421), once per turn |
| SessionStart (not Windows) | | `worktree-guidance-topup.sh`, `session-start-mistakes.sh`, `session-start-behind.sh` | Guidance links in secondary worktrees, the repo's MISTAKES.md lessons, behind-upstream warning |
| CwdChanged | | `cwd-changed-worktree-check.js` | Warns on entering a main checkout that sits on a ticket branch |

dcg's own PreToolUse entry is not managed here, because each dcg run rewrites it to its binary path.

### Shell form and `if`

- A hook without `args` runs under `sh -c` on macOS and Linux, and under Git Bash on Windows, falling back to PowerShell only when Git Bash is missing. That shell expands `${CLAUDE_CONFIG_DIR:-$HOME/.claude}` itself, so a `bash -c 'node …'` wrapper costs one extra process per hook. A tombstone in the merge strips the old wrapper forms.
- `if` holds one permission rule and applies to tool events only. It checks every subcommand of a compound command, and runs the hook anyway when it cannot split the command. Before matching it strips only a fixed wrapper set (`timeout`, `time`, `nice`, `nohup`, `stdbuf`, `command`, `builtin`, `noglob`, bare `xargs`, known-safe env assignments), so `Bash(git *)` misses `/usr/bin/git commit` and `sh -c "git commit"`. Hence `git-commit-precheck.sh` uses `Bash(*git*)`.

### Plugin hook paths

A plugin cache path embeds the version (`~/.claude/plugins/cache/<marketplace>/<plugin>/<version>/hooks/<script>`), and old versions stay beside new ones. With marketplace `autoUpdate: true`, a pinned path dies silently at the next release. Glob and fail open:

```sh
sh -c 'h=$(ls -d "$HOME"/.claude/plugins/cache/<mp>/<plugin>/*/hooks/<script> 2>/dev/null | sort -V | tail -1); [ -x "$h" ] && exec "$h"; exit 0'
```

## How the settings merge treats hooks

- The merge keeps each live hook-event array as it is. It appends a managed hook only when its exact command string appears nowhere in that event's live array.
- It never collapses duplicates already in the live file. **Observed** on the Mac on 2026-11-15: live SessionStart holds three managed entries, listing `worktree-guidance-topup.sh` three times and `session-start-mistakes.sh` twice. Claude Code dedupes the same handler only across settings files, so these can run more than once per session start.
- The merge is add-only. A changed or retired command string needs a tombstone in the jq after `dm`, or old and new both fire.
- Scalars are runtime-wins, so a managed default reaches only machines that have not set their own. `statusLine`, `preferredNotifChannel`, `attribution` and a few plugin toggles are pinned after the merge.
- Test a merge change: `chezmoi --source <worktree> execute-template < home/dot_claude/modify_settings.json.tmpl > merge.sh`, run `bash merge.sh < <copy of live settings>`, then check the output is valid JSON, a second run is identical, and the hook commands differ only as intended.

## Which events can inject context

`hookSpecificOutput.additionalContext` reaches the model. A synchronous hook's `systemMessage` reaches the user.

| Event | What reaches the model |
|---|---|
| `PreToolUse`, `PostToolUse`, `PostToolUseFailure`, `UserPromptSubmit`, `UserPromptExpansion`, `SessionStart`, `SubagentStart` | `additionalContext` |
| `Stop`, `SubagentStop` | `additionalContext` or `decision: "block"` with `reason`; both keep the turn going |
| `CwdChanged` | Nothing: no decision control. `cwd-changed-worktree-check.js` uses `systemMessage` |

- A check that should reach the model without keeping the turn going cannot sit at `Stop`. At `UserPromptSubmit` it fires at the top of the next turn instead.
- Common payload fields include `session_id`, `transcript_path`, `cwd` and `hook_event_name`. Not every event gets `permission_mode`.

## Anchoring a check to what the session is for

- The native task list sits on disk at `~/.claude/tasks/<session_id>/<n>.json` (`subject`, `description`, `status`, `blockedBy`), and any hook can read it. It is almost always empty, because nothing in Drew's skills creates tasks.
- The working fallback is the transcript's opening ask. In a session started with a slash command, message one is the injected skill payload; its `ARGUMENTS:` line holds what the user typed.

## Writing a guard

- `lib/git.js`'s `currentBranch(cwd)` takes an optional path. Without it, it reads the hook process's working directory. In a worktree session, that is not the repo a `git -C <other> …` or `cd <other> && …` command targets.
- Resolve the target with `lib/shell.js`, as `gate-commit-not-protected.js` and `block-dangerous-git.js` do: split into segments on `&&`, `||`, `;`, `|` and newlines; match only segments that start with git; unwrap `bash -c`, `sh -c`, `zsh -c`, `eval` and `xargs`, then rescan; honour the nearest preceding `cd`. `git -C <path> commit` stays allowed by design, because the caller named another repo.
- Anchor a matcher to the start of a segment. A substring match on `git commit` blocks any command that merely mentions it, such as an `echo`, a grep pattern or a test fixture.
- Before shipping a matcher change, diff old and new behaviour across a case table. Tightening a match to kill false positives once silently opened `bash -c "git commit"`.

## The Bash checks

`pre-bash-dispatcher.js` runs these in order:

| Id | Refuses |
|---|---|
| `pre:bash:block-dangerous-git` | A bare `git push` from `main`, `master` or `develop`, and a switch, branch-creating checkout or `branch -f` in a primary checkout that has linked worktrees. Splits the line per git call, so it never reads a branch named by another command as the push's |
| `pre:bash:gate-governance-writes` | Common shell write forms against governance files. Only a tripwire; interpreter writes pass unseen |
| `pre:bash:gate-push-convention` | A push whose checked-out branch fails commit-check's Conventional Branch rules; allows when commit-check is absent |
| `pre:bash:gate-commit-not-protected` | A commit on a protected branch, resolved as above |
| `pre:bash:gate-blocked-issue-close` | `gh issue close <n>` while an issue listed after "Blocked by" is open; a failed lookup allows |
| `pre:bash:gate-uat-live-ports` | A UAT run or a kill of the live dev ports, unless a prompt this session named them; ports come from an untracked local file |

Elsewhere:

- dcg owns force-pushes, pushes naming a protected branch and destructive git commands (`core.git` plus `home/dot_config/dcg/packs/git-policy.yaml`).
- `permissions.deny` Read rules in the same template cover secret files, with filesystem-wide `//**/` patterns for `.env*`, `secrets*`, keys and credential files. A Read deny also denies Edit. These rules replaced the `block-secrets.js` hook.

## Claude Code's worktree-isolation guard

**Observed** through 2026-10. It is not a chezmoi hook and not in the docs. In a worktree session, including one the session did not create with `EnterWorktree`, Claude Code refuses some Bash forms as "too complex to verify" or "the repository it targets cannot be verified". The guard lifts once `ExitWorktree` returns the session.

Refused:

- `$(…)` or a variable where an option could stand (`VAR="$(fnox get X)" cmd`, `for f in …; do tail $f`); `sed -n` with a variable line range; `mise` or `fnox` with a loop variable or array element as an argument.
- `git -C <shared checkout>`; `cd <shared checkout> && git …`; `git` with `&&`; `xargs git` or any git fed on stdin; process substitution around git (`diff <(git show <ref>:<path>) <path>`); `git worktree add … && cd … && …`.
- A loop variable or branch name that expands to the word `git` counts as a second git (`chore/git-cliff-…`).
- `bash <script>`; `xargs` or `find -exec` running `sh`; `powershell.exe` or `cmd.exe` in a plain command; heredocs that `cd` first; several `cat > f <<'EOF'` heredocs in one call.
- Any `> file` redirect around `az` or `gh`; `az --query` with braces or inside a `for` loop; `$(cat file)` in a `gh` argument; a `gh` repo argument held in a variable inside a compound command; quoted JSON with spaces as an argument.
- `env -i HOME=…` ("sets HOME, injecting git configuration").

Passing:

- Literal arguments; one plain `git` command per call; a script written to a file and run by path.
- `mise exec -E <env> -- cmd`; `env -u VAR PATH=… bash -lc '…'`; Windows binaries by full path (`/mnt/c/Windows/System32/reg.exe`).
- `az … -o tsv --query "[].[a,b]"` with no redirect; `gh … --body-file <path>` with the owner and repo spelled out. `gh issue close` takes no body file, so comment first, then close.
- `git show <ref>:<path> > <tmp>` as one plain command, then a separate `diff` of two real files.
- The Write tool instead of heredocs; plain `cat`, `grep` and `sed` on absolute paths outside the worktree. The guard gates only git-ish and write-ish forms.
- A pipe around git (`git show-ref | grep <word>`) has both passed and been refused, so treat it as unreliable.

Working around it:

- Start a second worktree with `ExitWorktree` (keep), then `EnterWorktree name:<type/slug>`. The directory gets a dash; the branch keeps the slash.
- A background session cannot edit the shared checkout, even after `ExitWorktree`. For a gitignored file there, write the change to the job's temp dir and hand Drew a `!` command.

## Auto-mode refusals seen beside the hooks

**Observed**, from the auto-mode classifier rather than a hook:

- `kill` of another app's processes ("Interfere With Workloads").
- A perl bulk rewrite of the settings template ("Self-Modification"), even under a governance unlock; per-line Edit passed.
- A background `sleep 900; <run>` drew a permission prompt, not the guard. Hand a long wait to Drew.
