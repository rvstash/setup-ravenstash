# AGENTS.md

This repository owns the public `setup-ravenstash` GitHub Action. The action installs an authenticated, self-contained Ravenstash CLI archive, adds it to the job PATH, and configures whether `rvs` authenticates with `RVS_TOKEN` or with CI federation (OIDC).

## Boundaries

- The action installs and verifies the CLI and may configure how `rvs` authenticates:
  - It may write only these non-secret settings to `GITHUB_ENV`: `RVS_AUTH`, `RVS_WORKLOAD`, `RVS_OIDC_AUDIENCE`, and `RVS_API_URL`. Validate each value against its pattern and reject line breaks before writing it.
  - In `oidc` mode it may run `rvs auth ci check`.
  - It never accepts a credential as an input, and never reads, prints, exports, or caches `RVS_TOKEN`, an OIDC token, the GitHub OIDC request variables, or a Ravenstash session. It may test only whether the two GitHub OIDC request variables are set.
  - It does not log in interactively, select an account or repository, or publish.
- Install the CLI's signed portable release archive and reproduce the layout, command links, and receipt of the CLI's portable installer; the `installer-parity` CI job enforces this. Do not use APT, pip, npm, Homebrew, or another package manager to install `rvs`.
- Install only the exact CLI version the workflow names. Do not add a default version, resolve a "latest" release, or download anything but the requested release's assets.
- Signature and checksum verification are mandatory and cannot be disabled.
- Keep the release-signing public key pinned in `keys/`, both as the OpenPGP key (`ravenstash-cli.asc`) and as the matching RSA public key (`ravenstash-cli.pem`) that the OpenSSL check uses; `tests/test-setup.sh` checks that they are the same key. Key rotation requires an explicitly reviewed action update of both files before a CLI release trusts the new key.
- Verify the release on every run. Do not reintroduce GitHub Actions cache or reuse a CLI an earlier job left on the runner without verifying it again.
- Keep the initial action compatible with GitHub-hosted Linux and macOS runners. Add Windows only with equivalent release authentication and tests.
- Pin every third-party action by full commit SHA.

## Versioning

- The action uses its own semantic version, independent of the CLI, as immutable `vX.Y.Z` tags. While it is 0.x, a minor release may change inputs or behavior.
- When a new CLI release is supported, update `RVS_CLI_VERSION` in `.github/workflows/ci.yml` and the README usage examples together. Raise the oldest tested version only when support for it is dropped.
- `scripts/configure.sh` names the first CLI release with CI federation. `auth: oidc` refuses older versions.

## Verification

Run from this repository:

```bash
bash tests/test-setup.sh
bash -n scripts/*.sh tests/*.sh
shellcheck scripts/*.sh tests/*.sh
```

Do not commit, push, tag, release, publish, or create a Marketplace listing unless the user explicitly requests it.
