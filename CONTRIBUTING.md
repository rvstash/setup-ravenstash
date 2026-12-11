# Contributing

Changes should preserve the action's boundary in `AGENTS.md` and include focused tests. Run the commands in `AGENTS.md` before opening a pull request. The action may configure how `rvs` authenticates, but it must never accept, read, print, export, or cache a credential. Do not add interactive login, account or repository selection, package publication, or optional verification skips to this action.
