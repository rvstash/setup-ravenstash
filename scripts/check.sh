#!/usr/bin/env bash
# Run one CI federation exchange so a misconfigured workload or trust fails in
# the setup step. The session the check obtains lives only in the rvs process.
#
# With --json, rvs prints the result as JSON on standard output and its
# messages, an error included, as JSON lines on standard error. An error line is
# {"level": "error", "message", "code", "details": {"denial_ref", ...}, ...}.
# This script prints each message as one sanitized line, then the validated
# code and denial reference; it never prints either stream as-is. rvs messages
# never contain a credential.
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
messages_file="${result_directory}/messages.json"

status=0
"$rvs_path" auth ci check --json > "$result_file" 2> "$messages_file" || status=$?

# "messages" prints what rvs said on standard error, one sanitized line per
# message. "failure" and "success" print one line of validated, space-free
# fields, or nothing when the output does not have the expected shape. No mode
# prints the raw output.
read_result() {
  python3 -I - "$1" "$result_file" "$messages_file" "$expected_workload" <<'PYTHON'
import json
import re
import sys
from datetime import datetime, timezone

mode, path, messages_path, expected_workload = sys.argv[1:5]
REFERENCE = {
    "account": re.compile(r"ac_[0-9A-Za-z]{1,64}"),
    "workload": re.compile(r"wk_[23456789abcdefghijkmnpqrstuvwxyz]{8}"),
    "denial": re.compile(r"dn_[0-9A-Za-z]{1,64}"),
    # Ravenstash error codes, such as WorkloadTrustDenied.
    "code": re.compile(r"[A-Za-z][A-Za-z0-9_]{0,63}"),
}
ACCESS = {"read", "read_publish", "read_publish_delete"}
LEVELS = {"error": "error: ", "warning": "warning: "}
MAX_LINES = 50
MAX_LINE_LENGTH = 2000
CONTROL = re.compile(r"[\x00-\x1f\x7f-\x9f\u2028\u2029]+")
# Defense in depth: rvs never prints a credential, but a line that looks like a
# JWT (an OIDC token) or a Ravenstash token is redacted anyway.
CREDENTIAL = re.compile(
    r"eyJ[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+\.[A-Za-z0-9_-]*|rvs_[a-z]{3}[A-Za-z0-9_-]{16,}"
)


def load(file_path):
    try:
        with open(file_path, encoding="utf-8") as stream:
            return json.load(stream)
    except (OSError, ValueError):
        return None


def message_lines():
    """Yield each line rvs printed on standard error, parsed when it is JSON."""
    try:
        with open(messages_path, encoding="utf-8", errors="replace") as stream:
            lines = stream.read().splitlines()
    except OSError:
        return
    for line in lines:
        if not line.strip():
            continue
        try:
            yield json.loads(line), line
        except ValueError:
            yield None, line


def clean(text):
    text = CREDENTIAL.sub("[redacted]", CONTROL.sub(" ", text)).strip()
    if len(text) > MAX_LINE_LENGTH:
        text = text[:MAX_LINE_LENGTH] + "..."
    return text


if mode == "messages":
    # Every line starts with "rvs: ", so none can be read as a workflow command.
    printed = 0
    for parsed, line in message_lines():
        if printed == MAX_LINES:
            print("rvs: (more messages omitted)")
            break
        if isinstance(parsed, dict) and isinstance(parsed.get("message"), str):
            text = LEVELS.get(parsed.get("level"), "") + parsed["message"]
        elif parsed is None:
            text = line
        else:
            continue
        text = clean(text)
        if text:
            print("rvs:", text)
            printed += 1
    sys.exit(0)

data = load(path)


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
    # The last error line rvs printed; standard output only if there is none.
    errors = [
        parsed
        for parsed, _ in message_lines()
        if isinstance(parsed, dict) and parsed.get("level") == "error"
    ]
    data = errors[-1] if errors else data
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

read_result messages >&2 || true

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
