# Setup Ravenstash

`setup-ravenstash` installs an authenticated portable `rvs` release and adds it to the GitHub Actions job `PATH`. It deliberately avoids APT, pip, npm, and system-level installation so ephemeral CI jobs start quickly and leave the runner unchanged.

The action installs exactly the CLI version your workflow names. It never resolves a "latest" release, so the installed CLI changes only when the workflow changes. The CLI is pre-1.0 and can change commands between minor releases; read its [changelog](https://github.com/rvstash/ravenstash-cli/blob/main/CHANGELOG.md) before raising `version`.

The action requires CLI 0.15.0 or later. It fails closed instead of silently falling back to APT on Debian-family runners.

## Usage

```yaml
- name: Set up Ravenstash CLI
  uses: rvstash/setup-ravenstash@FULL_COMMIT_SHA # v0.1.1
  with:
    version: "0.21.0"

- name: Publish
  env:
    RVS_TOKEN: ${{ secrets.RVS_TOKEN }}
  run: |
    rvs art select platform/releases
    rvs npm --rvs-yes publish
```

`rvs` acts for the account that owns `RVS_TOKEN`, so the job does not select an account.

The action is install-only. It never receives, stores, or forwards `RVS_TOKEN`. Keep credentials on the shortest possible later step.

## Inputs

| Input | Default | Description |
|---|---:|---|
| `version` | required | Exact CLI release to install, as `X.Y.Z` or `X.Y.ZrcN`, 0.15.0 or later. |
| `cache`, `cache-key-suffix` | — | Deprecated and ignored since v0.2.0; GitHub prints a warning when a workflow still sets them. |
| `github-token` | empty | Optional token for release-asset download. Public stable releases do not require one. |

## Outputs

| Output | Description |
|---|---|
| `version` | Exact installed CLI version. |
| `cache-hit` | Always `false`; kept so existing workflows keep working. |
| `rvs-path` | Absolute path to the executable. |

## Performance and security

Every run downloads three assets of the requested CLI release in parallel: the native portable archive, the release's checksum inventory, and the inventory's detached OpenPGP signature. Verification cannot be disabled:

- The action bundles the public release-signing key and checks its fingerprint.
- It verifies the inventory signature with that key, requires exactly one inventory line for the archive, and compares the archive's SHA-256 with it.
- It refuses archive members outside the release directory, unpacks the verified archive, and checks that the `rvs`, `ravenstash`, and `docker-credential-rvs` launchers are present before adding them to `PATH`.

The action does not use GitHub Actions cache, and it does not trust a CLI an earlier job left in the runner tool cache: a rerun on a self-hosted runner replaces that version's directory with a freshly verified one. On GitHub-hosted runners a verified install from GitHub Releases takes about as long as restoring a cache entry of the same size, so a cache would save little and would add an input that later jobs run without checking. The optional `github-token` reaches curl through a private header file in the job's temporary directory, deleted as soon as the downloads finish; it never appears on a command line.

The installed tree, command links, and install receipt match what the CLI's own portable installer produces; CI compares the two for the documented CLI version.

The first release supports Linux glibc/musl and macOS on amd64 and arm64; its CI matrix covers the corresponding GitHub-hosted Ubuntu and macOS runners. Windows should be added only after its PowerShell installer can provide the same exact-version portable contract and verification coverage.

## Development

```bash
bash tests/test-setup.sh
bash -n scripts/*.sh tests/*.sh
shellcheck scripts/*.sh tests/*.sh
```

## Versioning

The action has its own version, independent of the CLI it installs. Releases are immutable `vX.Y.Z` tags. While the action is 0.x, a minor release may change inputs or behavior; patch releases do not. Pin the full commit SHA with the tag as a comment, as in the usage example, so Dependabot or Renovate can propose action updates. A CLI release does not need a new action release.

This project is licensed under Apache License 2.0.
