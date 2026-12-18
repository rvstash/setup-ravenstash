# Setup Ravenstash

`setup-ravenstash` installs an authenticated portable `rvs` release, adds it to the GitHub Actions job `PATH`, and configures how `rvs` signs in for the rest of the job. It deliberately avoids APT, pip, npm, and system-level installation so ephemeral CI jobs start quickly and leave the runner unchanged.

The action installs exactly the CLI version your workflow names. It never resolves a "latest" release, so the installed CLI changes only when the workflow changes. The CLI is pre-1.0 and can change commands between minor releases; read its [changelog](https://github.com/rvstash/ravenstash-cli/blob/main/CHANGELOG.md) before raising `version`.

The action requires CLI 0.15.0 or later, and CLI 0.22.0 or later for CI federation. It fails closed instead of silently falling back to APT on Debian-family runners.

For GitLab CI/CD, use its counterpart, the [`ravenstash/setup-ravenstash`](https://gitlab.com/ravenstash/setup-ravenstash) CI/CD component.

## Usage

The action supports two ways for `rvs` to authenticate, chosen with the `auth` input. The [GitHub Actions guide](https://docs.ravenstash.com/ci/github-actions/) and the [CI federation guide](https://docs.ravenstash.com/ci/federation/) cover the Ravenstash side of each.

### CI federation (recommended)

With `auth: oidc`, the job signs in with a short-lived GitHub OIDC token instead of a stored secret. Ravenstash accepts it only when a trust rule of the workload matches the job, and the job then acts for the workload's account within the trust's access ceiling.

```yaml
jobs:
  build:
    runs-on: ubuntu-24.04
    permissions:
      contents: read
      id-token: write
    steps:
      - uses: actions/checkout@FULL_COMMIT_SHA # vX
      - uses: rvstash/setup-ravenstash@FULL_COMMIT_SHA # v0.3.1
        with:
          version: "0.24.0"
          auth: oidc
          workload: wk_7d2mq4xp
      - run: rvs uv sync
```

The action checks that the job can request an OIDC token and that the CLI supports CI federation, then sets `RVS_AUTH=oidc` and `RVS_WORKLOAD` for later steps. By default it also runs `rvs auth ci check` once, so a workload or trust that does not match the job fails the setup step rather than halfway through a build. The log shows which account the workload acts for, its access, and when the authorization ends:

```text
Ravenstash CI federation: workload wk_7d2mq4xp acts for ac_… (read + publish) until 14:05 UTC
```

When the check fails, the step shows the CLI's message and fails with the Ravenstash error code. A trust denial also carries a denial reference (`dn_…`) to look up in the workload's denied attempts:

```text
rvs: error: No trust rule of workload wk_7d2mq4xp matches this job (denial dn_…). …
setup-ravenstash: error: the CI federation check failed (WorkloadTrustDenied); denial reference dn_…; see the rvs message above
```

### Long-lived token

`auth: token` is the default. The job uses an `RVS_TOKEN` from a CI secret, set only on the steps that need it:

```yaml
      - uses: rvstash/setup-ravenstash@FULL_COMMIT_SHA # v0.3.1
        with:
          version: "0.24.0"
          # auth: token is the default
      - name: Publish
        env:
          RVS_TOKEN: ${{ secrets.RVS_TOKEN }}
        run: |
          rvs art select platform/releases
          rvs npm --rvs-yes publish
```

`rvs` acts for the account that owns `RVS_TOKEN`, so the job does not select an account. The action sets `RVS_AUTH=token`, so `rvs` uses only `RVS_TOKEN` and never a login stored on a self-hosted runner. It does not look for `RVS_TOKEN` itself, because the workflow sets it on later steps. CLI releases before 0.22.0 ignore `RVS_AUTH`, so token mode works with every supported version.

### Pinned projects

A project pinned with `rvs art native init` needs no `rvs art select` or `--rvs-target` for `rvs uv`, `rvs npm`, and `rvs pnpm` installs, nor for their publishes when the pin is a repository; a project pinned to a mirror needs one only to publish. `rvs` reads the pin from the committed project files, so the job does not run `rvs art native init`.

### What the action does with credentials

The action never accepts a credential as an input, and never reads, prints, exports, or caches `RVS_TOKEN`, an OIDC token, GitHub's OIDC request variables, or a Ravenstash session. It writes only these non-secret settings to `GITHUB_ENV`, after checking each against its expected format: `RVS_AUTH`, `RVS_WORKLOAD`, `RVS_OIDC_AUDIENCE`, and `RVS_API_URL`. The session `rvs auth ci check` obtains ends with that process. The action does not log in interactively, select an account or repository, or publish.

## Inputs

| Input | Default | Description |
|---|---|---|
| `version` | required | Exact CLI release to install, as `X.Y.Z` or `X.Y.ZrcN`, 0.15.0 or later. `auth: oidc` needs 0.22.0 or later. |
| `auth` | `token` | `token` or `oidc`. Any other value fails. |
| `workload` | empty | Required with `auth: oidc`: the workload reference, such as `wk_7d2mq4xp`. Setting it with `auth: token` fails. |
| `audience` | empty | Only with `auth: oidc`. Overrides the audience `rvs` requests for the OIDC token; normally left empty. |
| `api-url` | empty | Control-plane URL, exported as `RVS_API_URL`. Needed only for non-production environments. It must be an `https://` URL without credentials, a query string, or a fragment. |
| `check` | `true` | Only with `auth: oidc`. `false` skips `rvs auth ci check`; then the `account` and `access` outputs stay empty. With `auth: token` the action ignores it and says so. |
| `github-token` | empty | Optional token for release-asset download. Public stable releases do not require one. |
| `cache`, `cache-key-suffix` | — | Deprecated and ignored since v0.2.0; GitHub prints a warning when a workflow still sets them. |

## Outputs

| Output | Description |
|---|---|
| `version` | Exact installed CLI version. |
| `cache-hit` | Always `false`; kept so existing workflows keep working. |
| `rvs-path` | Absolute path to the executable. |
| `auth` | The authentication mode configured, `token` or `oidc`. |
| `account` | With `auth: oidc` and the check: the account reference (`ac_…`) the workload acts for. Empty otherwise. |
| `access` | With `auth: oidc` and the check: the trust's access ceiling, `read`, `read_publish`, or `read_publish_delete`. Empty otherwise. |

## Securing CI federation

- `id-token: write` lets every step of the job request an OIDC token, not only `rvs`. Grant it only to jobs whose code you trust with the trust's access ceiling.
- Use separate workloads or trusts for reading and for publishing, and run publishing jobs in an environment with required reviewers.
- Pull requests from forks never receive an OIDC token, so CI federation does not work in them.
- Put `id-token: write` on the job, not the whole workflow.

## Installation performance and security

Every run downloads three assets of the requested CLI release in parallel: the native portable archive, the release's checksum inventory, and the inventory's detached OpenPGP signature. Verification cannot be disabled:

- The action bundles the public release-signing key: the OpenPGP key, whose fingerprint it checks, and the same key as an RSA public key for OpenSSL.
- It verifies the inventory signature with that key, requires exactly one inventory line for the archive, and compares the archive's SHA-256 with it. On macOS it verifies with the system OpenSSL, so GnuPG is not needed. On Linux it uses GnuPG when the runner has it and OpenSSL otherwise.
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

The action has its own version, independent of the CLI it installs. Releases are immutable `vX.Y.Z` tags. While the action is 0.x, a minor release may change inputs or behavior; patch releases do not. Pin the full commit SHA with the tag as a comment, as in the usage examples, so Dependabot or Renovate can propose action updates. A CLI release does not need a new action release.

### Changes in v0.3.1

- Runners without GnuPG can use the action: macOS checks the release signature with the system OpenSSL (LibreSSL), and Linux falls back to OpenSSL when `gpg` is missing. The check accepts only what CLI releases contain (one v4 binary-document signature, RSA, SHA-512), against the same pinned key.
- Tested with CLI 0.23.1.

### Changes in v0.3.0

- New `auth` input with two modes: `oidc` (CI federation, with the `workload`, `audience`, `api-url`, and `check` inputs) and `token`, the default. New outputs `auth`, `account`, and `access`.
- Behavior change: the default `token` mode now writes `RVS_AUTH=token` to `GITHUB_ENV`. With CLI 0.22.0 or later, `rvs` in later steps then uses only `RVS_TOKEN` and refuses a login stored on a self-hosted runner; a step that relied on that stored login fails until it sets `RVS_TOKEN`. Workflows that set `RVS_TOKEN` on the steps that need it keep working unchanged.

## License

This project is licensed under Apache License 2.0.
