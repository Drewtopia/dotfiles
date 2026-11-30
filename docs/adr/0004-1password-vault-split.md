# ADR-0004: Agents read a token-only 1Password vault through a service account

Status: accepted, 2026-11-29. Tracked in #164.

## Context

Every secret agents use lives in the machine class's vault (`Private` or `Employee`), beside everything personal. Agents reach it through the 1Password desktop app, which asks for approval at the Mac once per terminal session, again after 10 minutes idle, and again whenever it locks. 1Password has no remote approval, so agent work stalls when nobody is at the Mac, and an approved agent can read the whole vault.

## Decision

- Vaults split by who reads them. `Private` (`Employee` on work machines) keeps SSH keys, `Identity`, `Git Signing Key` and everything personal. A `Dev` vault holds API tokens only, ones that can be rotated in minutes.
- One 1Password service account, read-only on `Dev`, serves agent sessions. Its token lives in the macOS Keychain, and fnox's op provider reads it through `token = { secret = ... }`. chezmoi and interactive `op` keep using desktop app integration, since a service account can't read `Private`.
- ssh reads key files on every personal and work machine. `chezmoi apply` writes them from 1Password, and on macOS `~/.ssh/config` sets `IdentityAgent none`, so ssh never waits on an approval.
- Agents see secret names and metadata, never values. They don't run `op read` or `--reveal`, and `fnox mcp` offers only `exec` and `request_secret`.
- 1Password changes are made in the app, or by an agent with `op` when Drew asks, without a value ever being shown. Repo changes go through PRs.

## Consequences

- An agent that leaks its token exposes only `Dev`, which holds nothing that takes more than minutes to rotate.
- `chezmoi apply` still needs the desktop app unlocked, so it can't run unattended.
- Personal token templates and the fnox provider must read `Dev` while keys keep reading `.opVault`. `tests/op-vaults.test.sh` checks each template's reads by item kind.
- Work machines, `Employee` and Azure Key Vault are unchanged.
