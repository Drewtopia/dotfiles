# GitHub auth architecture (Reference)

How git, `gh`, SSH and 1Password secrets are wired on each machine.

## Machine classes

`home/.chezmoi.toml.tmpl` sets one 1Password vault per machine as `.opVault`:

| Class | Detected by | `.opVault` |
|---|---|---|
| Personal | Known hostname (the Mac, two personal Windows hosts), or "personal" at the prompt | `Private` |
| Work | "not personal" at the prompt | `Employee` |
| Ephemeral | Codespaces, dev containers, root/ubuntu/vagrant/vscode users, no TTY, or "ephemeral" at the prompt | empty, no secrets |

Both vaults hold every item below under the same name and field, so templates read `op://<.opVault>/...` without branching on `.work`.

## Identity

- Global git `[user]` is the personal identity everywhere. It comes from `[identity]` in `home/.chezmoidata/constants.toml`, not 1Password.
- `.name` and `.email` come from the `Identity` item (`handle`, `email`). Only the work identity uses them: `home/dot_config/git/azure-signing.inc.tmpl` applies it to Azure DevOps remotes on work WSL.

## SSH keys

- `chezmoi apply` writes `SSH Key` to `~/.ssh/id_ed25519` and `SSH Key - RSA` to `~/.ssh/id_rsa` when `op` is on PATH. Each vault has one of each, shared by its machines.
- The private keys and `~/.ssh/git_signing` are `create_` files, so apply reads them from 1Password only when the file is missing. The `.pub` files and `allowed_signers` come from the local key with `ssh-keygen -y` (`home/.chezmoitemplates/ssh-public-key`), and from 1Password only on a fresh machine. An everyday apply therefore reads no key from `Private`. To rotate a key, change it in 1Password, delete the local file, then apply.
- The 1Password agent offers `SSH Key`, `SSH Key - RSA` and `GitHub CLI` from `.opVault` (`home/.chezmoitemplates/1password-agent.toml`). On macOS `SSH_AUTH_SOCK` points at it, but `~/.ssh/config` sets `IdentityAgent none` for every host. ssh reads the key file and never waits on an approval.
- `github.com` goes to `ssh.github.com:443` because the corporate firewall blocks port 22.
- Azure DevOps doesn't take ed25519, so work machines use `id_rsa` for `ssh.dev.azure.com`.
- Work WSL runs native Linux `ssh` with the keys in `~/.ssh`, not Windows `ssh.exe`.

## Tokens in the shell

On personal machines no file holds these tokens. The global fnox config (`home/dot_config/fnox/config.toml.tmpl`) declares them, and fnox reads them from the `Dev` vault on use:

| Variable | 1Password item | Used by |
|---|---|---|
| `GITHUB_TOKEN` | `GitHub PAT` / `credential` | `gh`, mise, chezmoi's GitHub template functions |
| `GEMINI_API_KEY` | `Gemini API Key` / `credential` | Gemini tools |
| `CONTEXT7_API_KEY` | `Context7 API Key` / `credential` | Context7 tools (`ctx7`) |

- Interactive shells: `fnox activate` (in `020-shell-tools.sh`) exports them at the first prompt.
- Agent sessions source no shell config, so they run `fnox exec -- <cmd>`.
- On darwin personal, fnox's `op` provider runs as the read-only service account, with its token read from the Keychain, so neither waits on a 1Password app approval. Elsewhere fnox goes through the 1Password app.
- mise sets `github.credential_command = 'fnox get GITHUB_TOKEN'`, so it authenticates wherever `GITHUB_TOKEN` is unset.
- Homebrew has no token file on personal machines. It falls back to the GitHub credential in the macOS Keychain.
- `GITHUB_TOKEN` outranks the `gh` keyring, so `gh auth login` does nothing in a shell that has it.

Work machines still render `~/.config/shell/015-vault.sh` (mode 0600) and `HOMEBREW_GITHUB_API_TOKEN` in `~/.config/homebrew/brew.env` at apply time. Once the file exists, a missing `op` fails the apply instead of blanking it.

## chezmoi GitHub API calls

The `gitHubLatestRelease*` calls in `home/.chezmoiexternal.toml.tmpl` authenticate with `GITHUB_TOKEN`. Without it GitHub allows 60 requests an hour, so an agent runs `fnox exec -- chezmoi apply`.

## Git credential helpers

Helpers chain in file order, and git uses the first that returns credentials. An empty `helper =` clears every helper read before it.

| Platform | github.com, gist.github.com | dev.azure.com | Other HTTPS |
|---|---|---|---|
| macOS | `gh auth git-credential` | `manager` (Git Credential Manager) | `osxkeychain` |
| Native Windows | `gh auth git-credential` | `manager` | `manager` |
| Work WSL | `gh auth git-credential` | Windows GCM `.exe` via interop, then `~/.git-azdo-helper.sh` | Windows GCM `.exe` |
| Personal WSL, Linux | `gh auth git-credential` | none | none |

- Apply time resolves the `gh` path with `lookPath "gh"`, falling back to the mise shim.
- The `gh` block must stay below every global `[credential]` helper. Placed earlier, GitHub logins reach GCM or osxkeychain, and on WSL the GCM store call hangs when interop is down.
- Every Azure DevOps platform sets `useHttpPath = true` and `azreposCredentialType = oauth`. GCM needs `useHttpPath` to find the organization, WSL included.
- Personal machines rewrite `https://github.com/Drewtopia/` to SSH (`url.insteadOf`).
- Every machine with a vault signs commits with `~/.ssh/git_signing`, which `chezmoi apply` writes from `Git Signing Key` (one per vault). Git runs plain `ssh-keygen` on that file, so signing works while 1Password is locked or WSL interop is down. Each vault's public key is a GitHub signing key.
- Machine-only entries go in the untracked `~/.config/git/config.local`, included last.

## Work WSL and Azure DevOps

- GCM is the primary helper. It returns the cached AAD token from Windows Credential Manager.
- `~/.git-azdo-helper.sh` (`home/executable_dot_git-azdo-helper.sh`, work WSL only) is the fallback. It mints a token from the cached `az` session with no sign-in dialog, which covers headless sessions such as SSH from the Mac after the GCM token expires. Its `--resource` GUID is the public Azure DevOps app ID, not a secret.
- Never put `helper =` before the az helper. That clears the inherited GCM helper and leaves the az helper alone.
- Azure DevOps repos include `~/.config/git/azure-signing.inc`, which sets the work identity and signs tags. Commits there use the same key file as every other repo. Other repos keep the personal identity.
