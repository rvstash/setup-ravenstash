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

# The OpenSSL check that macOS targets use, against real release signatures
# and with the platform's own OpenSSL: LibreSSL in /usr/bin/openssl on macOS.
openssl_command="$(command -v openssl)" || fail_test "these tests need openssl"
[[ "$(uname -s)" != Darwin ]] || openssl_command=/usr/bin/openssl
# shellcheck source=scripts/openpgp.sh
source "${root}/scripts/openpgp.sh"
fixtures="${root}/tests/fixtures"
verify_check=0
openssl_verifies() {
  verify_check=$((verify_check + 1))
  verify_signature_with_openssl "$openssl_command" "$1" "$2" "$3" \
    "${temporary_directory}/openssl-${verify_check}"
}
for release in 0.15.0 0.22.0; do
  inventory="${fixtures}/ravenstash-cli-v${release}-checksums.txt"
  openssl_verifies "${root}/keys/ravenstash-cli.pem" "$inventory" "${inventory}.asc" \
    || fail_test "the ${release} release signature did not verify with OpenSSL"
done
inventory="${fixtures}/ravenstash-cli-v0.22.0-checksums.txt"
cp "$inventory" "${temporary_directory}/changed-inventory"
printf '\n' >> "${temporary_directory}/changed-inventory"
head -c 300 "${inventory}.asc" > "${temporary_directory}/truncated.asc"
printf -- '-----END PGP SIGNATURE-----\n' >> "${temporary_directory}/truncated.asc"
printf '\377\376 not armor\n' > "${temporary_directory}/binary.asc"
"$openssl_command" genrsa -out "${temporary_directory}/other.key" 2048 2>/dev/null
"$openssl_command" rsa -in "${temporary_directory}/other.key" -pubout \
  -out "${temporary_directory}/other.pem" 2>/dev/null
for case_name in changed-inventory other-release truncated binary other-key; do
  key="${root}/keys/ravenstash-cli.pem"
  document="$inventory"
  signature="${inventory}.asc"
  case "$case_name" in
    changed-inventory) document="${temporary_directory}/changed-inventory" ;;
    other-release) signature="${fixtures}/ravenstash-cli-v0.15.0-checksums.txt.asc" ;;
    truncated) signature="${temporary_directory}/truncated.asc" ;;
    binary) signature="${temporary_directory}/binary.asc" ;;
    other-key) key="${temporary_directory}/other.pem" ;;
  esac
  if openssl_verifies "$key" "$document" "$signature" 2>"${temporary_directory}/openssl.err"; then
    fail_test "OpenSSL accepted the ${case_name} signature"
  fi
  [[ ! -s "${temporary_directory}/openssl.err" ]] \
    || fail_test "the ${case_name} check wrote to stderr: $(<"${temporary_directory}/openssl.err")"
done

# The OpenSSL key is the pinned OpenPGP key.
command -v gpg >/dev/null 2>&1 || fail_test "the key pin check needs gpg"
install -d -m 0700 "${temporary_directory}/key-check"
pinned_modulus="$(
  gpg --no-options --homedir "${temporary_directory}/key-check" --batch --with-colons --with-key-data \
    --show-keys "${root}/keys/ravenstash-cli.asc" 2>/dev/null \
    | awk -F: '$1 == "pkd" && $2 == 0 { print $4; exit }'
)"
pem_modulus="$("$openssl_command" rsa -pubin -in "${root}/keys/ravenstash-cli.pem" -noout -modulus)"
[[ -n "$pinned_modulus" && "Modulus=${pinned_modulus}" == "$pem_modulus" ]] \
  || fail_test "keys/ravenstash-cli.pem is not the pinned release-signing key"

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
# The mock releases below are authenticated by the mock gpg, which only Linux
# targets use; macOS targets use the OpenSSL check tested above.
target="linux-${expected_architecture}"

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

# Authentication settings. Every run sees planted credential markers; none may
# reach GITHUB_ENV, GITHUB_OUTPUT, or a log.
secret_markers=(
  marker-oidc-request-url-5c1e
  marker-oidc-request-token-9a7d
  marker-rvs-token-3f08
  marker-unexpected-field-b2c4
)
export ACTIONS_ID_TOKEN_REQUEST_URL="https://token.invalid/${secret_markers[0]}?api-version=2.0"
export ACTIONS_ID_TOKEN_REQUEST_TOKEN="${secret_markers[1]}"
export RVS_TOKEN="${secret_markers[2]}"
auth_root="${temporary_directory}/auth"
mkdir -p "$auth_root"
auth_case=0

# Runs configure.sh with the given input variables. Leaves the case's files in
# case_env, case_output, and case_log, and returns the script's status.
run_configure() {
  auth_case=$((auth_case + 1))
  case_env="${auth_root}/configure-${auth_case}.env"
  case_output="${auth_root}/configure-${auth_case}.output"
  case_log="${auth_root}/configure-${auth_case}.log"
  : > "$case_env"
  : > "$case_output"
  # env options such as -u must come before every assignment.
  env "$@" RVS_SETUP_VERSION="${CASE_VERSION:-0.22.0}" GITHUB_ENV="$case_env" \
    GITHUB_OUTPUT="$case_output" "$BASH" "${root}/scripts/configure.sh" > "$case_log" 2>&1
}

expect_configure_failure() {
  local message="$1"
  shift
  if run_configure "$@"; then
    fail_test "expected configure to fail with: ${message} ($*)"
  fi
  grep -Fq -- "setup-ravenstash: error: ${message}" "$case_log" \
    || fail_test "expected configure to print: ${message}; got: $(cat "$case_log")"
  test ! -s "$case_env" || fail_test "a failed configure wrote GITHUB_ENV ($*)"
  test ! -s "$case_output" || fail_test "a failed configure wrote GITHUB_OUTPUT ($*)"
}

expect_env() {
  local expected
  expected="$(printf '%s\n' "$@")"
  test "$(cat "$case_env")" = "$expected" \
    || fail_test "unexpected GITHUB_ENV: $(cat "$case_env"); expected: ${expected}"
}

valid_workload=wk_7d2mq4xp

# Token mode is the default and pins rvs to RVS_TOKEN on every CLI version.
run_configure || fail_test "default token mode failed"
expect_env RVS_AUTH=token
grep -Fqx auth=token "$case_output"
grep -Fq 'authenticate with RVS_TOKEN' "$case_log"
for version in 0.15.0 0.21.0 0.22.0rc1; do
  CASE_VERSION="$version" run_configure RVS_SETUP_AUTH=token \
    || fail_test "token mode failed with ${version}"
  expect_env RVS_AUTH=token
done
run_configure RVS_SETUP_AUTH= || fail_test "an empty auth input did not select token mode"
expect_env RVS_AUTH=token
run_configure RVS_SETUP_AUTH=token RVS_SETUP_API_URL=https://api.example.test \
  || fail_test "token mode with api-url failed"
expect_env RVS_AUTH=token RVS_API_URL=https://api.example.test
for check_value in true false; do
  run_configure RVS_SETUP_AUTH=token RVS_SETUP_CHECK="$check_value" \
    || fail_test "token mode with check ${check_value} failed"
  grep -Fq 'check is only used with auth: oidc; ignoring it' "$case_log"
  expect_env RVS_AUTH=token
done
expect_configure_failure 'workload is only used with auth: oidc' \
  RVS_SETUP_AUTH=token RVS_SETUP_WORKLOAD="$valid_workload"
expect_configure_failure 'audience is only used with auth: oidc' \
  RVS_SETUP_AUTH=token RVS_SETUP_AUDIENCE=https://api.example.test
for invalid_auth in OIDC Token none oidc2 ' token'; do
  expect_configure_failure 'auth must be token or oidc' RVS_SETUP_AUTH="$invalid_auth"
done
for invalid_check in yes 1 TRUE no; do
  expect_configure_failure 'check must be true or false' \
    RVS_SETUP_AUTH=oidc RVS_SETUP_WORKLOAD="$valid_workload" RVS_SETUP_CHECK="$invalid_check"
done

# OIDC mode exports the workload settings and never the GitHub request variables.
run_configure RVS_SETUP_AUTH=oidc RVS_SETUP_WORKLOAD="$valid_workload" \
  || fail_test "oidc mode failed: $(cat "$case_log")"
expect_env RVS_AUTH=oidc "RVS_WORKLOAD=${valid_workload}"
grep -Fqx auth=oidc "$case_output"
run_configure RVS_SETUP_AUTH=oidc RVS_SETUP_WORKLOAD="$valid_workload" RVS_SETUP_CHECK=false \
  RVS_SETUP_AUDIENCE=https://api.example.test RVS_SETUP_API_URL=https://api.example.test:8443/base/ \
  || fail_test "oidc mode with audience and api-url failed: $(cat "$case_log")"
expect_env RVS_AUTH=oidc "RVS_WORKLOAD=${valid_workload}" \
  RVS_OIDC_AUDIENCE=https://api.example.test RVS_API_URL=https://api.example.test:8443/base/
expect_configure_failure 'workload is required with auth: oidc' RVS_SETUP_AUTH=oidc
for invalid_workload in wk_7d2mq4x wk_7d2mq4xpp WK_7d2mq4xp wk_7D2MQ4XP wk_1d2mq4xp \
  wk_ld2mq4xp wk_od2mq4xp wk_0d2mq4xp ac_7d2mq4xp " ${valid_workload}" "${valid_workload} "; do
  expect_configure_failure 'workload must be a workload reference' \
    RVS_SETUP_AUTH=oidc RVS_SETUP_WORKLOAD="$invalid_workload"
done
for invalid_audience in 'https://api.example.test x' $'https://api.example.test\t' \
  "$(printf 'a%.0s' {1..256})"; do
  expect_configure_failure 'audience must be 1 to 255 visible ASCII characters' \
    RVS_SETUP_AUTH=oidc RVS_SETUP_WORKLOAD="$valid_workload" RVS_SETUP_AUDIENCE="$invalid_audience"
done
for invalid_api_url in http://api.example.test https://user:secret@api.example.test \
  https://user@api.example.test 'https://api.example.test/?debug=1' 'https://api.example.test#x' \
  'https://api.example.test/a b' https:// https://-api.example.test ftp://api.example.test \
  'https://api.example.test;x' "https://api.example.test/$(printf 'a%.0s' {1..2048})"; do
  expect_configure_failure 'api-url must be an https:// URL' \
    RVS_SETUP_AUTH=token RVS_SETUP_API_URL="$invalid_api_url"
done

# A line break in any input could add a variable to GITHUB_ENV.
injection=$'\nRVS_TOKEN=injected\nNODE_OPTIONS=--require=/tmp/x'
for input_name in RVS_SETUP_AUTH RVS_SETUP_WORKLOAD RVS_SETUP_AUDIENCE RVS_SETUP_API_URL RVS_SETUP_CHECK; do
  case "$input_name" in
    RVS_SETUP_AUTH) value="oidc${injection}" ;;
    RVS_SETUP_WORKLOAD) value="${valid_workload}${injection}" ;;
    RVS_SETUP_AUDIENCE) value="https://api.example.test${injection}" ;;
    RVS_SETUP_API_URL) value="https://api.example.test${injection}" ;;
    RVS_SETUP_CHECK) value="true${injection}" ;;
  esac
  expect_configure_failure 'inputs must not contain line breaks' \
    RVS_SETUP_AUTH=oidc RVS_SETUP_WORKLOAD="$valid_workload" "${input_name}=${value}"
  expect_configure_failure 'inputs must not contain line breaks' \
    RVS_SETUP_AUTH=oidc RVS_SETUP_WORKLOAD="$valid_workload" "${input_name}=${value//$'\n'/$'\r'}"
done

# OIDC needs a CLI release with CI federation.
for old_version in 0.15.0 0.21.0 0.21.9 0.21.9rc2; do
  CASE_VERSION="$old_version" expect_configure_failure \
    "CI federation needs rvs 0.22.0 or later; version is ${old_version}" \
    RVS_SETUP_AUTH=oidc RVS_SETUP_WORKLOAD="$valid_workload"
done
for new_version in 0.22.0rc1 0.22.0 0.22.1 0.23.0 1.0.0 10.0.0; do
  CASE_VERSION="$new_version" run_configure RVS_SETUP_AUTH=oidc RVS_SETUP_WORKLOAD="$valid_workload" \
    || fail_test "oidc mode failed with ${new_version}: $(cat "$case_log")"
done

# OIDC needs the job's id-token permission, which GitHub signals with two variables.
# shellcheck disable=SC2016 # The backticks are part of the message.
permission_message='this job cannot request a GitHub OIDC token: add `permissions: id-token: write` to this job; workflows triggered from forks never receive an OIDC token'
expect_configure_failure "$permission_message" -u ACTIONS_ID_TOKEN_REQUEST_URL -u ACTIONS_ID_TOKEN_REQUEST_TOKEN \
  RVS_SETUP_AUTH=oidc RVS_SETUP_WORKLOAD="$valid_workload"
expect_configure_failure "$permission_message" -u ACTIONS_ID_TOKEN_REQUEST_TOKEN \
  RVS_SETUP_AUTH=oidc RVS_SETUP_WORKLOAD="$valid_workload"
expect_configure_failure "$permission_message" ACTIONS_ID_TOKEN_REQUEST_URL= \
  RVS_SETUP_AUTH=oidc RVS_SETUP_WORKLOAD="$valid_workload"
run_configure -u ACTIONS_ID_TOKEN_REQUEST_URL -u ACTIONS_ID_TOKEN_REQUEST_TOKEN \
  || fail_test "token mode needs no OIDC permission"

# The scripts expand RVS_TOKEN nowhere and the GitHub request variables only
# in configure.sh's presence test.
if grep -nE '\$\{?RVS_TOKEN' "${root}"/scripts/*.sh; then
  fail_test "a script expands RVS_TOKEN"
fi
request_references="$(grep -hoE '.{0,6}ACTIONS_ID_TOKEN_REQUEST_[A-Z]+.{0,4}' "${root}"/scripts/*.sh)"
# shellcheck disable=SC2016 # The expected lines are literal source text.
test "$request_references" = "$(printf '%s\n' \
  '-z "${ACTIONS_ID_TOKEN_REQUEST_URL:-}"' \
  '-z "${ACTIONS_ID_TOKEN_REQUEST_TOKEN:-}"')" \
  || fail_test "unexpected GitHub request variable use: ${request_references}"

# check.sh runs one exchange through a mocked rvs.
mock_rvs="${mock_bin}/rvs"
cat > "$mock_rvs" <<MOCK_RVS
#!$(command -v bash)
printf '%s\n' "\$*" >> "\${MOCK_RVS_LOG:?}"
expected="auth ci check --json"
[[ "\${MOCK_RVS_SCENARIO:-}" != no-python ]] || expected="auth ci check"
[[ "\$*" == "\$expected" ]] || { printf 'unexpected rvs arguments: %s\n' "\$*" >&2; exit 99; }
[[ "\${RVS_AUTH:-}" == oidc && "\${RVS_WORKLOAD:-}" == wk_7d2mq4xp ]] || exit 98
success='{"account": {"ref": "ac_k3n8q2mz", "kind": "organization", "handle": "example"},
 "workload": {"ref": "wk_7d2mq4xp", "name": "release", "scenario": "organization_workload"},
 "trust": {"ref": "ft_4hd9x2kq", "provider": "github_actions", "access_ceiling": "ACCESS_VALUE"},
 "expires_at": "2026-12-11T13:20:00Z", "authorization_expires_at": "EXPIRY_VALUE",
 "audience": "https://api.example.test", "assertion_source": "github_actions",
 "debug": "marker-unexpected-field-b2c4"}'
success="\${success/ACCESS_VALUE/\${MOCK_ACCESS:-read_publish}}"
success="\${success/EXPIRY_VALUE/\${MOCK_EXPIRY:-2026-12-11T14:05:30Z}}"
case "\${MOCK_RVS_SCENARIO:-success}" in
  success) printf '%s\n' "\$success" ;;
  other-workload) printf '%s\n' "\${success//wk_7d2mq4xp/wk_9d2mq4xp}" ;;
  not-json) printf 'Workload wk_7d2mq4xp acts for marker-unexpected-field-b2c4\n' ;;
  no-python) printf 'Workload wk_7d2mq4xp acts for ac_k3n8q2mz (read + publish)\n' ;;
  success-warning)
    printf '%s\n' '{"level": "warning", "message": "A newer rvs release is available."}' >&2
    printf '%s\n' "\$success"
    ;;
  denied)
    printf '%s\n' '{"level": "warning", "message": "The Ravenstash API route is deprecated."}' >&2
    printf '%s\n' '{"level": "error", "message": "No trust rule of workload wk_7d2mq4xp matches this job (denial dn_q8v3m2xk).", "code": "WorkloadTrustDenied", "http_status": 403, "details": {"denial_ref": "dn_q8v3m2xk"}, "request_id": "req_4k2m", "retryable": false, "debug": "marker-unexpected-field-b2c4"}' >&2
    exit 78
    ;;
  api-envelope)
    printf '%s\n' '{"error": {"code": "WorkloadTrustDenied", "message": "marker-unexpected-field-b2c4", "details": {"reason": null, "denial_ref": "dn_q8v3m2xk", "retry_after": null}}, "request_id": "req_4k2m"}'
    exit 78
    ;;
  no-permission)
    printf '%s\n' '{"level": "error", "message": "CI federation (RVS_WORKLOAD) needs this job OIDC identity token, and there is none. Add permissions: id-token: write to this job.", "code": "OidcTokenMissing", "retryable": false}' >&2
    exit 78
    ;;
  hostile-error)
    printf '%s\n' '::warning::plain-text-line' >&2
    printf '%s\n' '{"level": "error", "message": "something failed\n::error::injected eyJhbGciOiJSUzI1NiJ9.eyJhdWQiOiJ4In0.c2lnbmF0dXJl rvs_wisAAAAAAAAAAAAAAAAAAAAAAAA", "code": "bad\nRVS_TOKEN=x", "details": {"denial_ref": "dn_x marker-unexpected-field-b2c4"}}' >&2
    exit 1
    ;;
  silent-failure) exit 1 ;;
esac
MOCK_RVS
chmod 0755 "$mock_rvs"
export MOCK_RVS_LOG="${auth_root}/rvs.log"

run_check() {
  auth_case=$((auth_case + 1))
  case_output="${auth_root}/check-${auth_case}.output"
  case_log="${auth_root}/check-${auth_case}.log"
  : > "$case_output"
  : > "$MOCK_RVS_LOG"
  env RVS_AUTH=oidc RVS_WORKLOAD="$valid_workload" RVS_SETUP_RVS_PATH="$mock_rvs" \
    RVS_SETUP_WORKLOAD="$valid_workload" GITHUB_OUTPUT="$case_output" "$@" \
    "$BASH" "${root}/scripts/check.sh" > "$case_log" 2>&1
}

expect_check_failure() {
  local message="$1"
  shift
  if run_check "$@"; then
    fail_test "expected check to fail with: ${message} ($*)"
  fi
  grep -Fq -- "$message" "$case_log" \
    || fail_test "expected check to print: ${message}; got: $(cat "$case_log")"
  test ! -s "$case_output" || fail_test "a failed check wrote GITHUB_OUTPUT ($*)"
}

run_check || fail_test "check failed: $(cat "$case_log")"
test "$(cat "$case_output")" = "$(printf '%s\n' account=ac_k3n8q2mz access=read_publish)"
test "$(cat "$case_log")" = \
  'Ravenstash CI federation: workload wk_7d2mq4xp acts for ac_k3n8q2mz (read + publish) until 14:05 UTC'
test "$(cat "$MOCK_RVS_LOG")" = "auth ci check --json"
test -z "$(find "$RUNNER_TEMP" -maxdepth 1 -name 'setup-ravenstash-check.*')"
run_check MOCK_ACCESS=read MOCK_EXPIRY=2026-12-11T16:45:00.123456+02:00
grep -Fqx access=read "$case_output"
grep -Fq '(read) until 14:45 UTC' "$case_log"
run_check MOCK_ACCESS=read_publish_delete MOCK_EXPIRY=2026-12-11T23:59:00
grep -Fq '(read + publish + delete) until 23:59 UTC' "$case_log"

expect_check_failure 'did not describe workload wk_7d2mq4xp' MOCK_ACCESS=admin
expect_check_failure 'did not describe workload wk_7d2mq4xp' MOCK_EXPIRY=soon
expect_check_failure 'did not describe workload wk_7d2mq4xp' MOCK_RVS_SCENARIO=other-workload
expect_check_failure 'did not describe workload wk_7d2mq4xp' MOCK_RVS_SCENARIO=not-json
run_check MOCK_RVS_SCENARIO=success-warning \
  || fail_test "check with a warning failed: $(cat "$case_log")"
test "$(cat "$case_log")" = "$(printf '%s\n' \
  'rvs: warning: A newer rvs release is available.' \
  'Ravenstash CI federation: workload wk_7d2mq4xp acts for ac_k3n8q2mz (read + publish) until 14:05 UTC')" \
  || fail_test "unexpected check output with a warning: $(cat "$case_log")"
expect_check_failure \
  'the CI federation check failed (WorkloadTrustDenied); denial reference dn_q8v3m2xk; see the rvs message above' \
  MOCK_RVS_SCENARIO=denied
test "$(cat "$case_log")" = "$(printf '%s\n' \
  'rvs: warning: The Ravenstash API route is deprecated.' \
  'rvs: error: No trust rule of workload wk_7d2mq4xp matches this job (denial dn_q8v3m2xk).' \
  'setup-ravenstash: error: the CI federation check failed (WorkloadTrustDenied); denial reference dn_q8v3m2xk; see the rvs message above')" \
  || fail_test "unexpected denied output: $(cat "$case_log")"
expect_check_failure \
  'the CI federation check failed (WorkloadTrustDenied); denial reference dn_q8v3m2xk; see the rvs message above' \
  MOCK_RVS_SCENARIO=api-envelope
expect_check_failure \
  'the CI federation check failed (OidcTokenMissing); see the rvs message above' \
  MOCK_RVS_SCENARIO=no-permission
grep -Fq 'rvs: error: CI federation (RVS_WORKLOAD) needs this job OIDC identity token' "$case_log"
grep -Fq 'Add permissions: id-token: write to this job.' "$case_log"
expect_check_failure 'setup-ravenstash: error: the CI federation check failed; see the rvs message above' \
  MOCK_RVS_SCENARIO=hostile-error
grep -Fqx 'rvs: ::warning::plain-text-line' "$case_log" \
  || fail_test "check did not show a plain rvs line: $(cat "$case_log")"
grep -Fq 'rvs: error: something failed ::error::injected [redacted] [redacted]' "$case_log" \
  || fail_test "check did not sanitize the rvs message: $(cat "$case_log")"
if grep -E 'RVS_TOKEN=x|^::|eyJhbGci|rvs_wisAAAA' "$case_log"; then
  fail_test "check printed an unvalidated error field, a workflow command, or a credential"
fi
expect_check_failure 'setup-ravenstash: error: the CI federation check failed; see the rvs message above' \
  MOCK_RVS_SCENARIO=silent-failure
test -z "$(find "$RUNNER_TEMP" -maxdepth 1 -name 'setup-ravenstash-check.*')"

# Without python3 the check still gates the step but sets no outputs.
empty_path="${auth_root}/empty-path"
mkdir -p "$empty_path"
run_check PATH="$empty_path" MOCK_RVS_SCENARIO=no-python \
  || fail_test "check without python3 failed: $(cat "$case_log")"
test "$(cat "$MOCK_RVS_LOG")" = "auth ci check"
grep -Fq 'python3 is not available' "$case_log"
test ! -s "$case_output"
expect_check_failure 'the CI federation check failed; see the rvs message above' \
  PATH="$empty_path" MOCK_RVS_SCENARIO=no-python RVS_WORKLOAD=wk_9d2mq4xp

for marker in "${secret_markers[@]}"; do
  marker_status=0
  grep -rF -- "$marker" "$auth_root" || marker_status=$?
  test "$marker_status" -eq 1 \
    || fail_test "a credential marker reached GITHUB_ENV, GITHUB_OUTPUT, or a log: ${marker}"
done
unset ACTIONS_ID_TOKEN_REQUEST_URL ACTIONS_ID_TOKEN_REQUEST_TOKEN RVS_TOKEN

printf 'setup-ravenstash tests passed\n'
