# Coding standards

Applied in review.

- A new comment or doc line carries only what the next editor of that file needs: a reason or gotcha the code can't show. What a thread discussed and personal setup (accounts, vaults, hosts) stay out of this public repo.
- A new ADR or doc file only when the request asks for one.
- A change that adds a hook, automation, workflow, subagent step or scheduled job names the mechanisms that already do that job (T3 settings and workflows, worktrunk hooks, dcg, Claude Code hooks and auto mode rules, subagents) and says why each falls short. A change that names none is a duplicate mechanism until shown otherwise.
