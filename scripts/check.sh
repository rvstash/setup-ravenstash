#!/usr/bin/env bash
# Run one CI federation exchange so a misconfigured workload or trust fails in
# the setup step. The session the check obtains lives only in the rvs process.
#
# rvs prints its own error message, which never contains a credential, on
# standard error. Standard output carries JSON; this script reads only fields
# it validates and never prints that output as-is.
set -euo pipefail
export LC_ALL=C

fail() {
  printf 'setup-ravenstash: error: %s\n' "$*" >&2
  exit 1
}

rvs_path="${RVS_SETUP_RVS_PATH:?RVS_SETUP_RVS_PATH is required}"
expected_workload="${RVS_SETUP_WORKLOAD:?RVS_SETUP_WORKLOAD is required}"
output_file="${GITHUB_OUTPUT:?GITHUB_OUTPUT is required}"
[[ -x "$rvs_path" ]] || fail "rvs is not installed at ${rvs_path}"

# Without Python the check still runs and fails the step on error, but the
# account and access outputs stay empty.
if ! command -v python3 >/dev/null 2>&1; then
  printf 'setup-ravenstash: warning: python3 is not available, so the account and access outputs stay empty\n' >&2
  "$rvs_path" auth ci check \
    || fail "the CI federation check failed; see the rvs message above"
  exit 0
fi

result_directory="$(mktemp -d "${RUNNER_TEMP:-${TMPDIR:-/tmp}}/setup-ravenstash-check.XXXXXX")"
trap 'rm -rf -- "$result_directory"' EXIT
chmod 0700 "$result_directory"
result_file="${result_directory}/result.json"

status=0
"$rvs_path" auth ci check --json > "$result_file" || status=$?

# Prints one line of validated, space-free fields, or nothing when the output
# does not have the expected shape. It never prints the raw output.
read_result() {
  python3 -I - "$1" "$result_file" "$expected_workload" <<'PYTHON'
import json
import re
import sys
from datetime import datetime, timezone

mode, path, expected_workload = sys.argv[1:4]
REFERENCE = {
    "account": re.compile(r"ac_[0-9A-Za-z]{1,64}"),
    "workload": re.compile(r"wk_[23456789abcdefghijkmnpqrstuvwxyz]{8}"),
    "denial": re.compile(r"dn_[0-9A-Za-z]{1,64}"),
    "code": re.compile(r"[a-z][a-z0-9_]{0,63}"),
}
ACCESS = {"read", "read_publish", "read_publish_delete"}

try:
    with open(path, encoding="utf-8") as stream:
        data = json.load(stream)
except (OSError, ValueError):
    sys.exit(0)


def text(value, kind):
    if isinstance(value, str) and REFERENCE[kind].fullmatch(value):
        return value
    return None


def find(value, key):
    """Return the first value stored under *key* anywhere in *value*."""
    if isinstance(value, dict):
        if key in value:
            return value[key]
        children = value.values()
    elif isinstance(value, list):
        children = value
    else:
        return None
    for child in children:
        found = find(child, key)
        if found is not None:
            return found
    return None


if mode == "failure":
    code = find(data, "code")
    if code is None and isinstance(data, dict):
        code = data.get("error")
    code = text(code, "code")
    denial = text(find(data, "denial_ref"), "denial")
    if code or denial:
        print(code or "-", denial or "-")
    sys.exit(0)

if not isinstance(data, dict):
    sys.exit(0)
account = data.get("account") or {}
workload = data.get("workload") or {}
trust = data.get("trust") or {}
if not all(isinstance(part, dict) for part in (account, workload, trust)):
    sys.exit(0)
account_ref = text(account.get("ref"), "account")
workload_ref = text(workload.get("ref"), "workload")
access = trust.get("access_ceiling")
expiry = data.get("authorization_expires_at")
if not account_ref or workload_ref != expected_workload or access not in ACCESS:
    sys.exit(0)
if not isinstance(expiry, str):
    sys.exit(0)
try:
    moment = datetime.fromisoformat(expiry.replace("Z", "+00:00"))
except ValueError:
    sys.exit(0)
if moment.tzinfo is None:
    moment = moment.replace(tzinfo=timezone.utc)
print(account_ref, workload_ref, access, moment.astimezone(timezone.utc).strftime("%H:%M"))
PYTHON
}

if (( status != 0 )); then
  details="$(read_result failure || true)"
  if [[ -n "$details" ]]; then
    read -r code denial_ref <<<"$details"
    message="the CI federation check failed"
    if [[ "$code" != - ]]; then
      message+=" (${code})"
    fi
    if [[ "$denial_ref" != - ]]; then
      message+="; denial reference ${denial_ref}"
    fi
    fail "${message}; see the rvs message above"
  fi
  fail "the CI federation check failed; see the rvs message above"
fi

summary="$(read_result success || true)"
[[ -n "$summary" ]] \
  || fail "rvs auth ci check succeeded but its output did not describe workload ${expected_workload}"
read -r account workload access until <<<"$summary"

case "$access" in
  read) access_label="read" ;;
  read_publish) access_label="read + publish" ;;
  read_publish_delete) access_label="read + publish + delete" ;;
esac

{
  printf 'account=%s\n' "$account"
  printf 'access=%s\n' "$access"
} >> "$output_file"
printf 'Ravenstash CI federation: workload %s acts for %s (%s) until %s UTC\n' \
  "$workload" "$account" "$access_label" "$until"
