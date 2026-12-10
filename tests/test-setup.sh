#!/usr/bin/env bash
set -euo pipefail

root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
temporary_directory="$(mktemp -d)"
trap 'rm -rf -- "$temporary_directory"' EXIT

fail_test() {
  printf 'test failure: %s\n' "$*" >&2
  exit 1
}

sha256_of() {
  if command -v sha256sum >/dev/null 2>&1; then
    sha256sum "$1" | awk '{ print $1 }'
  else
    shasum -a 256 "$1" | awk '{ print $1 }'
  fi
}

# Release fixtures: one portable archive per variant, served by a mock curl
# together with a checksum inventory that names the archive being served.
releases="${temporary_directory}/releases"
mkdir -p "$releases"
make_archive() {
  local variant="$1" version="$2" target="$3"
  local prefix="ravenstash-cli-v${version}-${target}"
  local staging="${temporary_directory}/staging-${variant}"
  rm -rf -- "$staging"
  mkdir -p "${staging}/${prefix}/_internal"
  printf 'bundled runtime\n' > "${staging}/${prefix}/_internal/runtime.txt"
  local command_name
  for command_name in rvs ravenstash docker-credential-rvs; do
    if [[ "$variant" == missing-launcher && "$command_name" == docker-credential-rvs ]]; then
      continue
    fi
    cat > "${staging}/${prefix}/${command_name}" <<SCRIPT
#!/usr/bin/env bash
set -euo pipefail
if [[ "\${1:-}" == _record-install ]]; then
  shift
  output=""
  record=""
  while (( \$# > 0 )); do
    case "\$1" in
      --output) output="\$2" ;;
      *) record+="\$1=\$2"\$'\\n' ;;
    esac
    shift 2
  done
  printf '%s' "\$record" > "\$output"
  exit 0
fi
printf 'Ravenstash CLI %s\\n' '${version}'
SCRIPT
    chmod 0755 "${staging}/${prefix}/${command_name}"
  done
  if [[ "$variant" == outside-path ]]; then
    mkdir -p "${staging}/elsewhere"
    printf 'not part of the release\n' > "${staging}/elsewhere/file"
  fi
  local members=("$prefix")
  [[ "$variant" != outside-path ]] || members+=(elsewhere)
  mkdir -p "${releases}/${variant}"
  tar -czf "${releases}/${variant}/${prefix}.tar.gz" -C "$staging" "${members[@]}"
}

mock_bin="${temporary_directory}/mock-bin"
mkdir -p "$mock_bin"
cat > "${mock_bin}/curl" <<'MOCK_CURL'
#!/usr/bin/env bash
set -euo pipefail
output=""
url=""
headers=()
while (( $# > 0 )); do
  case "$1" in
    -o | --output) output="$2"; shift 2 ;;
    -H) headers+=("$2"); shift 2 ;;
    https://*) url="$1"; shift ;;
    *) shift ;;
  esac
done
test -n "$output"
printf '%s %s\n' "$url" "${headers[*]-}" >> "${MOCK_CURL_LOG}"
if [[ -n "${MOCK_HTTP_ERROR:-}" ]]; then
  exit 22
fi
name="${url##*/}"
if [[ -n "${MOCK_DROP_ONCE_ROOT:-}" ]]; then
  marker="${MOCK_DROP_ONCE_ROOT}/${name}"
  if [[ ! -e "$marker" ]]; then
    : > "$marker"
    printf 'partial' > "$output"
    exit 56
  fi
fi
variant_root="${MOCK_RELEASES}/${MOCK_VARIANT:-good}"
case "$url" in
  https://api.github.com/repos/rvstash/ravenstash-cli/releases/tags/v*)
    test "${headers[0]}" = "@${RVS_SETUP_WORK_ROOT}/github-auth"
    grep -Fqx 'Authorization: Bearer fixture-token' "${RVS_SETUP_WORK_ROOT}/github-auth"
    {
      printf '{\n  "assets": [\n'
      index=0
      for asset in "${variant_root}"/*.tar.gz checksums.txt checksums.txt.asc; do
        asset_name="${asset##*/}"
        case "$asset_name" in
          checksums.txt*) asset_name="ravenstash-cli-v${RVS_SETUP_VERSION}-${asset_name}" ;;
        esac
        index=$((index + 1))
        printf '    {\n      "url": "https://api.github.com/repos/rvstash/ravenstash-cli/releases/assets/%s",\n' "$index"
        printf '      "name": "%s"\n    },\n' "$asset_name"
      done
      printf '  ]\n}\n'
    } > "$output"
    exit 0
    ;;
  https://api.github.com/repos/rvstash/ravenstash-cli/releases/assets/*)
    test "${headers[1]}" = 'Accept: application/octet-stream'
    index=0
    for asset in "${variant_root}"/*.tar.gz checksums.txt checksums.txt.asc; do
      index=$((index + 1))
      if [[ "$index" == "$name" ]]; then
        name="${asset##*/}"
        case "$name" in
          checksums.txt*) name="ravenstash-cli-v${RVS_SETUP_VERSION}-${name}" ;;
        esac
      fi
    done
    ;;
  https://github.com/rvstash/ravenstash-cli/releases/download/v*/*) ;;
  *)
    printf 'unexpected mock download: %s\n' "$url" >&2
    exit 1
    ;;
esac
case "$name" in
  *.tar.gz)
    test -f "${variant_root}/${name}" || exit 22
    cp "${variant_root}/${name}" "$output"
    if [[ "${MOCK_TAMPER:-0}" == 1 ]]; then
      printf 'tampered' >> "$output"
    fi
    ;;
  *-checksums.txt.asc)
    printf 'mock signature\n' > "$output"
    ;;
  *-checksums.txt)
    : > "$output"
    for archive in "${variant_root}"/*.tar.gz; do
      if command -v sha256sum >/dev/null 2>&1; then
        checksum="$(sha256sum "$archive" | awk '{ print $1 }')"
      else
        checksum="$(shasum -a 256 "$archive" | awk '{ print $1 }')"
      fi
      for (( copy = 0; copy < ${MOCK_INVENTORY_COPIES:-1}; copy += 1 )); do
        printf '%s  %s\n' "$checksum" "${archive##*/}" >> "$output"
      done
    done
    ;;
  *)
    exit 22
    ;;
esac
MOCK_CURL
cat > "${mock_bin}/gpg" <<'MOCK_GPG'
#!/usr/bin/env bash
set -euo pipefail
# A fresh runner has no default GnuPG home, and --no-options does not create
# one: every call must name the action's own temporary home.
[[ " $* " == *" --homedir "* ]] || { echo "gpg called without --homedir" >&2; exit 2; }
for argument in "$@"; do
  case "$argument" in
    --with-colons)
      printf 'fpr:::::::::%s:\n' "${MOCK_FINGERPRINT:-3B7C20FC370D1A7C813DF3A2E9679F951AD8BAA0}"
      exit 0
      ;;
    --verify)
      [[ "${MOCK_BAD_SIGNATURE:-0}" != 1 ]] || exit 1
      exit 0
      ;;
  esac
done
MOCK_GPG
printf '#!/usr/bin/env bash\n' > "${mock_bin}/sleep"
chmod 0755 "${mock_bin}/curl" "${mock_bin}/gpg" "${mock_bin}/sleep"

export PATH="${mock_bin}:${PATH}"
export MOCK_RELEASES="$releases"
export MOCK_CURL_LOG="${temporary_directory}/curl.log"
export RUNNER_TEMP="${temporary_directory}/runner"
export RUNNER_TOOL_CACHE="${temporary_directory}/tools"
export INPUT_VERSION="0.15.1"
export GITHUB_OUTPUT="${temporary_directory}/prepare.out"
mkdir -p "$RUNNER_TEMP" "$RUNNER_TOOL_CACHE"

# Prepare resolves the release target without network access.
bash "${root}/scripts/prepare.sh"
test ! -e "$MOCK_CURL_LOG"
grep -Fx 'version=0.15.1' "$GITHUB_OUTPUT"
expected_system=""
expected_architecture=""
case "$(uname -s)" in
  Linux)
    if getconf GNU_LIBC_VERSION >/dev/null 2>&1; then
      expected_system=linux
    else
      expected_system=linux-musl
    fi
    ;;
  Darwin) expected_system=macos ;;
esac
case "$(uname -m)" in
  x86_64 | amd64) expected_architecture=amd64 ;;
  aarch64 | arm64) expected_architecture=arm64 ;;
esac
target="${expected_system}-${expected_architecture}"
grep -Fx "target=${target}" "$GITHUB_OUTPUT"
install_root="${RUNNER_TOOL_CACHE}/ravenstash-cli/0.15.1/${target}"
grep -Fx "install-root=${install_root}" "$GITHUB_OUTPUT"
work_root="$(sed -n 's/^work-root=//p' "$GITHUB_OUTPUT")"
[[ "$work_root" == "${RUNNER_TEMP}"/setup-ravenstash.* && -d "$work_root" ]]

for variant in good missing-launcher outside-path; do
  make_archive "$variant" 0.15.1 "$target"
done

export RVS_SETUP_VERSION=0.15.1
export RVS_SETUP_TARGET="$target"
export RVS_SETUP_WORK_ROOT="$work_root"
export RVS_SETUP_INSTALL_ROOT="$install_root"

# Each run fetches the archive and the signed inventory from the requested
# release only, then unpacks the verified archive.
bash "${root}/scripts/install.sh"
release_assets="https://github.com/rvstash/ravenstash-cli/releases/download/v0.15.1"
grep -Fx "${release_assets}/ravenstash-cli-v0.15.1-${target}.tar.gz " "$MOCK_CURL_LOG"
grep -Fx "${release_assets}/ravenstash-cli-v0.15.1-checksums.txt " "$MOCK_CURL_LOG"
grep -Fx "${release_assets}/ravenstash-cli-v0.15.1-checksums.txt.asc " "$MOCK_CURL_LOG"
test "$(wc -l < "$MOCK_CURL_LOG")" -eq 3
version_directory="${install_root}/versions/0.15.1"
test -x "${version_directory}/rvs"
test -f "${version_directory}/_internal/runtime.txt"
receipt="${version_directory}/ravenstash-cli-install.json"
grep -Fx -- '--scope=user' "$receipt"
grep -Fx -- '--version=0.15.1' "$receipt"
grep -Fx -- '--channel=v0' "$receipt"
grep -Fx -- "--target=${target}" "$receipt"
grep -Fx -- "--install-root=${install_root}/versions" "$receipt"
grep -Fx -- "--bin-directory=${install_root}/bin" "$receipt"
test -z "$(find "${install_root}/versions" -maxdepth 1 -name '.unpack.*')"

export GITHUB_PATH="${temporary_directory}/path.out"
export GITHUB_OUTPUT="${temporary_directory}/activate.out"
bash "${root}/scripts/activate.sh"
grep -Fx "${install_root}/bin" "$GITHUB_PATH"
grep -Fx "rvs-path=${install_root}/bin/rvs" "$GITHUB_OUTPUT"
test "$(readlink "${install_root}/versions/current")" = 0.15.1
test "$(readlink "${install_root}/bin/rvs")" = ../versions/current/rvs
test "$("${install_root}/bin/ravenstash")" = "Ravenstash CLI 0.15.1"

# A rerun on a persistent runner replaces the earlier tree instead of trusting it.
printf 'planted\n' > "${version_directory}/planted"
: > "$MOCK_CURL_LOG"
bash "${root}/scripts/install.sh"
test ! -e "${version_directory}/planted"
test "$(wc -l < "$MOCK_CURL_LOG")" -eq 3
bash "${root}/scripts/activate.sh"

# A GitHub token resolves assets through the release API and is never left on disk.
: > "$MOCK_CURL_LOG"
RVS_SETUP_GITHUB_TOKEN=fixture-token bash "${root}/scripts/install.sh"
grep -F 'https://api.github.com/repos/rvstash/ravenstash-cli/releases/tags/v0.15.1 ' "$MOCK_CURL_LOG"
test "$(grep -c 'releases/assets/' "$MOCK_CURL_LOG")" -eq 3
test "$(wc -l < "$MOCK_CURL_LOG")" -eq 4
test ! -e "${work_root}/github-auth"
if grep -F fixture-token "$MOCK_CURL_LOG"; then
  fail_test "the GitHub token appeared on a curl command line"
fi

# Verification failures are fail-closed and leave the installed tree untouched.
expect_install_failure() {
  local description="$1"
  local failure_root="${RUNNER_TEMP}/setup-ravenstash.${description}"
  local failure_install="${temporary_directory}/failed-${description}"
  mkdir -p "$failure_root"
  if RVS_SETUP_WORK_ROOT="$failure_root" RVS_SETUP_INSTALL_ROOT="$failure_install" \
    bash "${root}/scripts/install.sh" 2>/dev/null; then
    fail_test "expected ${description} to fail"
  fi
  test ! -e "${failure_install}/versions/0.15.1"
  if [[ -d "${failure_install}/versions" ]]; then
    test -z "$(find "${failure_install}/versions" -maxdepth 1 -name '.unpack.*')"
  fi
}
MOCK_TAMPER=1 expect_install_failure tampered-archive
MOCK_BAD_SIGNATURE=1 expect_install_failure bad-signature
MOCK_FINGERPRINT=0000000000000000000000000000000000000000 expect_install_failure other-key
MOCK_INVENTORY_COPIES=0 expect_install_failure unlisted-archive
MOCK_INVENTORY_COPIES=2 expect_install_failure ambiguous-inventory
MOCK_VARIANT=missing-launcher expect_install_failure missing-launcher
MOCK_VARIANT=outside-path expect_install_failure outside-path
RVS_SETUP_VERSION=0.15.2 expect_install_failure missing-release
RVS_SETUP_TARGET=windows-amd64 expect_install_failure unsupported-target
RVS_SETUP_GITHUB_TOKEN=fixture-token MOCK_HTTP_ERROR=1 expect_install_failure token-http-error
test ! -e "${RUNNER_TEMP}/setup-ravenstash.token-http-error/github-auth"

# A dropped connection is retried; an HTTP error is not.
retry_root="${RUNNER_TEMP}/setup-ravenstash.retry"
mkdir -p "${retry_root}/dropped"
: > "$MOCK_CURL_LOG"
MOCK_DROP_ONCE_ROOT="${retry_root}/dropped" RVS_SETUP_WORK_ROOT="$retry_root" \
  bash "${root}/scripts/install.sh" 2>/dev/null
test "$(wc -l < "$MOCK_CURL_LOG")" -eq 6
: > "$MOCK_CURL_LOG"
MOCK_HTTP_ERROR=1 expect_install_failure http-error
test "$(wc -l < "$MOCK_CURL_LOG")" -eq 3

# Version checks are exact rather than substring matches.
printf '#!/usr/bin/env bash\nprintf "Ravenstash CLI 0.15.50\\n"\n' > "${version_directory}/rvs"
chmod 0755 "${version_directory}/rvs"
if GITHUB_OUTPUT="${temporary_directory}/wrong-version.out" \
  bash "${root}/scripts/activate.sh" 2>/dev/null; then
  fail_test "expected a mismatched executable version to fail"
fi

for invalid_version in "" latest 1.2 0.15 00.15.1 0.15.1.dev1 0.14.9 0.15.2rc0; do
  if INPUT_VERSION="$invalid_version" GITHUB_OUTPUT="${temporary_directory}/bad-version.out" \
    bash "${root}/scripts/prepare.sh" 2>/dev/null; then
    fail_test "expected version input ${invalid_version:-<empty>} to fail"
  fi
done

RVS_SETUP_WORK_ROOT="$work_root" bash "${root}/scripts/cleanup.sh"
test ! -e "$work_root"
outside_cleanup_root="${temporary_directory}/keep"
mkdir -p "$outside_cleanup_root"
if RVS_SETUP_WORK_ROOT="$outside_cleanup_root" bash "${root}/scripts/cleanup.sh" 2>/dev/null; then
  fail_test "expected cleanup outside its private prefix to fail"
fi
test -d "$outside_cleanup_root"

printf 'setup-ravenstash tests passed\n'
