#!/usr/bin/env bash
set -euo pipefail

# Download, authenticate, and unpack the requested portable CLI release.
# Every run verifies the release's signed checksum inventory with the pinned
# key and the archive's SHA-256 against it; nothing installed by an earlier job
# is trusted. The result has the layout the CLI's portable installer creates.

fail() {
  printf 'setup-ravenstash: error: %s\n' "$*" >&2
  exit 1
}

version="${RVS_SETUP_VERSION:?RVS_SETUP_VERSION is required}"
target="${RVS_SETUP_TARGET:?RVS_SETUP_TARGET is required}"
work_root="${RVS_SETUP_WORK_ROOT:?RVS_SETUP_WORK_ROOT is required}"
install_root="${RVS_SETUP_INSTALL_ROOT:?RVS_SETUP_INSTALL_ROOT is required}"
github_token="${RVS_SETUP_GITHUB_TOKEN:-}"
action_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

[[ "$version" =~ ^([0-9]+)\.[0-9]+\.[0-9]+(rc[1-9][0-9]*)?$ ]] \
  || fail "the requested Ravenstash CLI version is invalid"
channel="v${BASH_REMATCH[1]}"
case "$target" in
  linux-amd64 | linux-arm64 | linux-musl-amd64 | linux-musl-arm64 | macos-amd64 | macos-arm64) ;;
  *) fail "unsupported release target: ${target}" ;;
esac
[[ -d "$work_root" ]] || fail "the work directory does not exist"
[[ "$install_root" == /* && "$install_root" != / ]] \
  || fail "the install root must be an absolute directory other than /"
key="${action_root}/keys/ravenstash-cli.asc"
key_pem="${action_root}/keys/ravenstash-cli.pem"
[[ -f "$key" && -f "$key_pem" ]] || fail "the pinned Ravenstash release-signing key is missing"
# macOS ships no GnuPG, so there the signature is checked with the system
# OpenSSL. Linux uses GnuPG when the runner has it and OpenSSL otherwise.
openssl_command=""
case "$target" in
  macos-*) openssl_command=/usr/bin/openssl ;;
  *)
    if ! command -v gpg >/dev/null 2>&1; then
      openssl_command="$(command -v openssl)" \
        || fail "GnuPG or OpenSSL is required to authenticate the release"
    fi
    ;;
esac
if [[ -n "$openssl_command" ]]; then
  required_commands=(awk curl dd install mv od tar tr "$openssl_command")
else
  required_commands=(awk curl gpg install mv tar)
fi
for command in "${required_commands[@]}"; do
  command -v "$command" >/dev/null 2>&1 || fail "required command not found: ${command}"
done
if command -v sha256sum >/dev/null 2>&1; then
  sha256() { sha256sum "$1" | awk '{ print $1 }'; }
elif command -v shasum >/dev/null 2>&1; then
  sha256() { shasum -a 256 "$1" | awk '{ print $1 }'; }
else
  fail "sha256sum or shasum is required to authenticate the release"
fi

repository="rvstash/ravenstash-cli"
archive_prefix="ravenstash-cli-v${version}-${target}"
archive_name="${archive_prefix}.tar.gz"
checksums_name="ravenstash-cli-v${version}-checksums.txt"
signature_name="${checksums_name}.asc"
downloads="${work_root}/downloads"
install -d -m 0700 "$downloads"
auth_header=""
extracted=""
remove_temporary_files() {
  if [[ -n "$auth_header" ]]; then
    rm -f -- "$auth_header"
  fi
  if [[ -n "$extracted" ]]; then
    rm -rf -- "$extracted"
  fi
}
# Asynchronous downloads run in subshells, which do not inherit this trap.
trap remove_temporary_files EXIT

# curl's --retry covers timeouts and transient HTTP statuses but not a reset or
# dropped connection, so connection failures are retried here. Exit status 22
# is an HTTP error that curl has already retried when it was transient.
download() {
  local url="$1" output="$2" name="$3" attempt status
  shift 3
  for attempt in 1 2 3; do
    status=0
    curl --proto '=https' --proto-redir '=https' --tlsv1.2 -fsSL --retry 2 "$@" \
      "$url" --output "$output" || status=$?
    if (( status == 0 )); then
      return
    fi
    if (( status == 22 || attempt == 3 )); then
      fail "could not download ${name} for Ravenstash CLI ${version}"
    fi
    printf 'setup-ravenstash: download of %s interrupted (curl exit %s); retrying\n' \
      "$name" "$status" >&2
    sleep "$((attempt * 2))"
  done
}

asset_names=("$archive_name" "$checksums_name" "$signature_name")
asset_urls=()
curl_headers=()
if [[ -z "$github_token" ]]; then
  for name in "${asset_names[@]}"; do
    asset_urls+=("https://github.com/${repository}/releases/download/v${version}/${name}")
  done
else
  # Private or rate-limited access goes through the release API. The header
  # file keeps the token out of the process list; curl drops it on the
  # redirect to the asset storage host.
  auth_header="${work_root}/github-auth"
  (umask 077; printf 'Authorization: Bearer %s\n' "$github_token" > "$auth_header")
  release_json="${work_root}/release.json"
  download "https://api.github.com/repos/${repository}/releases/tags/v${version}" \
    "$release_json" "the release description" \
    -H "@${auth_header}" -H 'Accept: application/vnd.github+json'
  for name in "${asset_names[@]}"; do
    url="$(
      awk -v expected="\"name\": \"${name}\"" '
        /"url": "https:\/\/api.github.com\/repos\/.*\/releases\/assets\// {
          url = $2; gsub(/[",]/, "", url)
        }
        index($0, expected) { print url; exit }
      ' "$release_json"
    )"
    [[ "$url" == "https://api.github.com/repos/${repository}/releases/assets/"* ]] \
      || fail "release v${version} does not contain ${name}"
    asset_urls+=("$url")
  done
  curl_headers=(-H "@${auth_header}" -H 'Accept: application/octet-stream')
fi

# The archive dominates the transfer, so fetch the three assets concurrently.
pids=()
for index in "${!asset_names[@]}"; do
  download "${asset_urls[$index]}" "${downloads}/${asset_names[$index]}" \
    "${asset_names[$index]}" ${curl_headers[@]+"${curl_headers[@]}"} &
  pids+=("$!")
done
download_failed=0
for pid in "${pids[@]}"; do
  wait "$pid" || download_failed=1
done
if [[ -n "$auth_header" ]]; then
  rm -f -- "$auth_header"
  auth_header=""
fi
(( download_failed == 0 )) || exit 1

if [[ -n "$openssl_command" ]]; then
  # shellcheck source=scripts/openpgp.sh
  source "${action_root}/scripts/openpgp.sh"
  verify_signature_with_openssl "$openssl_command" "$key_pem" \
    "${downloads}/${checksums_name}" "${downloads}/${signature_name}" "${work_root}/openssl" \
    || fail "the Ravenstash release checksum signature is invalid"
else
  gnupg_home="${work_root}/gnupg"
  install -d -m 0700 "$gnupg_home"
  fingerprint="$(
    gpg --no-options --homedir "$gnupg_home" --batch --with-colons \
      --import-options show-only --import "$key" 2>/dev/null \
      | awk -F: '$1 == "fpr" { print $10; exit }'
  )"
  [[ "$fingerprint" == "3B7C20FC370D1A7C813DF3A2E9679F951AD8BAA0" ]] \
    || fail "the bundled release-signing key has an unexpected fingerprint"
  gpg --no-options --homedir "$gnupg_home" --batch --import "$key" >/dev/null 2>&1 \
    || fail "the Ravenstash release-signing key could not be imported"
  gpg --no-options --homedir "$gnupg_home" --batch \
    --verify "${downloads}/${signature_name}" "${downloads}/${checksums_name}" >/dev/null 2>&1 \
    || fail "the Ravenstash release checksum signature is invalid"
fi

expected="$(
  awk -v name="$archive_name" \
    '$2 == name { print $1; matches += 1 } END { if (matches != 1) exit 1 }' \
    "${downloads}/${checksums_name}"
)" || fail "the signed release inventory must contain exactly one ${archive_name}"
[[ "$expected" =~ ^[[:xdigit:]]{64}$ ]] || fail "the signed archive checksum is invalid"
[[ "$(sha256 "${downloads}/${archive_name}")" == "$expected" ]] \
  || fail "the Ravenstash CLI archive checksum is invalid"

# Unpack beside the final directory so activation is a rename, not a copy
# from the runner's temporary filesystem.
versions_directory="${install_root}/versions"
bin_directory="${install_root}/bin"
install -d -m 0755 "$versions_directory" "$bin_directory"
extracted="$(mktemp -d "${versions_directory}/.unpack.XXXXXX")"
while IFS= read -r member; do
  case "$member" in
    "$archive_prefix" | "$archive_prefix"/*) ;;
    *) fail "the release archive contains a path outside its release directory" ;;
  esac
  case "/${member}/" in
    */../* | */./*) fail "the release archive contains an unsafe path" ;;
  esac
done < <(tar -tzf "${downloads}/${archive_name}")
tar -xzf "${downloads}/${archive_name}" -C "$extracted"
archive_root="${extracted}/${archive_prefix}"
for launcher in rvs ravenstash docker-credential-rvs; do
  [[ -f "${archive_root}/${launcher}" && ! -L "${archive_root}/${launcher}" \
    && -x "${archive_root}/${launcher}" ]] \
    || fail "the release archive is missing its ${launcher} launcher"
done

# Same receipt the portable installer writes, so rvs recognizes its install.
"${archive_root}/rvs" _record-install \
  --output "${archive_root}/ravenstash-cli-install.json" \
  --scope user \
  --version "$version" \
  --channel "$channel" \
  --target "$target" \
  --install-root "$versions_directory" \
  --bin-directory "$bin_directory" \
  || fail "rvs could not record its installation"

version_directory="${versions_directory}/${version}"
if [[ -e "$version_directory" || -L "$version_directory" ]]; then
  rm -rf -- "$version_directory"
fi
mv "$archive_root" "$version_directory"
printf 'setup-ravenstash: verified and unpacked %s\n' "$archive_name"
