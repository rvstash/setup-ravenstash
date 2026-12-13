#!/usr/bin/env bash
# Configure how rvs authenticates in later steps of the job.
#
# This script writes only non-secret settings to GITHUB_ENV. It never reads,
# prints, or exports a credential: RVS_TOKEN is set by the workflow on later
# steps, and the GitHub OIDC request variables are checked for presence only.
set -euo pipefail
export LC_ALL=C

# The first CLI release that supports CI federation (RVS_AUTH=oidc).
federation_minimum_version="0.22.0"

# Every environment variable this action may write. Keep this list in step
# with the boundary documented in AGENTS.md and README.md.
auth_variable="RVS_AUTH"
workload_variable="RVS_WORKLOAD"
audience_variable="RVS_OIDC_AUDIENCE"
api_url_variable="RVS_API_URL"

workload_pattern='^wk_[23456789abcdefghijkmnpqrstuvwxyz]{8}$'
# Visible ASCII only: no space, tab, newline, or control character.
audience_pattern='^[[:graph:]]{1,255}$'
# An https origin with an optional path, and no user information, query, or
# fragment.
api_url_pattern='^https://[A-Za-z0-9]([A-Za-z0-9.-]{0,251}[A-Za-z0-9])?(:[0-9]{1,5})?(/[A-Za-z0-9._~%/-]*)?$'

fail() {
  printf 'setup-ravenstash: error: %s\n' "$*" >&2
  exit 1
}

version="${RVS_SETUP_VERSION:?RVS_SETUP_VERSION is required}"
# An empty value, such as an unset repository variable, selects the default.
auth="${RVS_SETUP_AUTH:-token}"
workload="${RVS_SETUP_WORKLOAD:-}"
audience="${RVS_SETUP_AUDIENCE:-}"
api_url="${RVS_SETUP_API_URL:-}"
check="${RVS_SETUP_CHECK:-}"
env_file="${GITHUB_ENV:?GITHUB_ENV is required}"
output_file="${GITHUB_OUTPUT:?GITHUB_OUTPUT is required}"

# A value written to GITHUB_ENV or GITHUB_OUTPUT must fit on one line, or a
# later line could define another variable.
single_line() {
  [[ "$1" != *$'\n'* && "$1" != *$'\r'* ]]
}

for value in "$auth" "$workload" "$audience" "$api_url" "$check"; do
  single_line "$value" || fail "inputs must not contain line breaks"
done

case "$auth" in
  token | oidc) ;;
  *) fail "auth must be token or oidc, not ${auth}" ;;
esac

case "$check" in
  "" | true | false) ;;
  *) fail "check must be true or false" ;;
esac

if [[ -n "$api_url" ]]; then
  if (( ${#api_url} > 2048 )) || ! [[ "$api_url" =~ $api_url_pattern ]]; then
    fail "api-url must be an https:// URL without credentials, a query string, or a fragment"
  fi
fi

if [[ "$auth" == token ]]; then
  [[ -z "$workload" ]] || fail "workload is only used with auth: oidc"
  [[ -z "$audience" ]] || fail "audience is only used with auth: oidc"
  if [[ -n "$check" ]]; then
    printf 'setup-ravenstash: check is only used with auth: oidc; ignoring it\n'
  fi
else
  [[ -n "$workload" ]] || fail "workload is required with auth: oidc"
  [[ "$workload" =~ $workload_pattern ]] \
    || fail "workload must be a workload reference such as wk_7d2mq4xp"
  if [[ -n "$audience" ]]; then
    [[ "$audience" =~ $audience_pattern ]] \
      || fail "audience must be 1 to 255 visible ASCII characters without spaces"
  fi

  # prepare.sh has already validated the version's syntax.
  version_core="${version%%rc*}"
  IFS=. read -r major minor patch <<<"$version_core"
  IFS=. read -r minimum_major minimum_minor minimum_patch <<<"$federation_minimum_version"
  if (( major < minimum_major
    || (major == minimum_major && minor < minimum_minor)
    || (major == minimum_major && minor == minimum_minor && patch < minimum_patch) )); then
    fail "CI federation needs rvs ${federation_minimum_version} or later; version is ${version}"
  fi

  # Presence only: the values are credentials for GitHub's token service and
  # are never printed, copied, or exported by this action.
  if [[ -z "${ACTIONS_ID_TOKEN_REQUEST_URL:-}" || -z "${ACTIONS_ID_TOKEN_REQUEST_TOKEN:-}" ]]; then
    fail "this job cannot request a GitHub OIDC token: add \`permissions: id-token: write\` to this job; workflows triggered from forks never receive an OIDC token"
  fi
fi

{
  printf '%s=%s\n' "$auth_variable" "$auth"
  if [[ "$auth" == oidc ]]; then
    printf '%s=%s\n' "$workload_variable" "$workload"
    if [[ -n "$audience" ]]; then
      printf '%s=%s\n' "$audience_variable" "$audience"
    fi
  fi
  if [[ -n "$api_url" ]]; then
    printf '%s=%s\n' "$api_url_variable" "$api_url"
  fi
} >> "$env_file"
printf 'auth=%s\n' "$auth" >> "$output_file"

if [[ "$auth" == token ]]; then
  printf 'setup-ravenstash: rvs will authenticate with RVS_TOKEN (%s=token); set it on the steps that need it\n' \
    "$auth_variable"
else
  printf 'setup-ravenstash: rvs will authenticate with CI federation as workload %s\n' "$workload"
fi
if [[ -n "$api_url" ]]; then
  printf 'setup-ravenstash: rvs will use the control plane at %s\n' "$api_url"
fi
