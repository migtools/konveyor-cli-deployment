#!/usr/bin/env bash
# Slack finally params must report OS lane test results (PASSED/FAILED),
# which run-os-e2e writes even when the Task itself exits 0.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
YML="$ROOT/.tekton/integration-tests/mta-cli-e2e-pipeline.yaml"
SLACK="$ROOT/.tekton/tasks/slack-notification.yaml"
RUN_OS="$ROOT/.tekton/tasks/run-os-e2e.yaml"

extract_fn() {
  local name="$1"
  local src="$2"
  awk -v fn="$name" '
    $0 ~ "^        " fn "\\(\\) \\{" { capture = 1 }
    capture && /^        \}$/ {
      sub(/^        /, "")
      print
      exit
    }
    capture {
      sub(/^        /, "")
      print
    }
  ' "$src"
}

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

slack_section="$(awk '/^  finally:$/,0' "$YML")"
printf '%s\n' "$slack_section" | grep -q 'value: "$(tasks.linux-e2e.results.testStatus)"' \
  || fail "linux Slack status must use results.testStatus"
printf '%s\n' "$slack_section" | grep -q 'value: "$(tasks.windows-e2e.results.testStatus)"' \
  || fail "windows Slack status must use results.testStatus"
printf '%s\n' "$slack_section" | grep -q 'value: "$(tasks.darwin-e2e.results.testStatus)"' \
  || fail "darwin Slack status must use results.testStatus"
if printf '%s\n' "$slack_section" | grep -q 'tasks\.\(linux\|windows\|darwin\)-e2e\.status)'; then
  fail "Slack lane params must not use Tekton task .status"
fi

status_fn="$(extract_fn status_text "$SLACK")"
overall_fn="$(extract_fn overall_text "$SLACK")"
[ -n "$status_fn" ] || fail "status_text function missing from slack-notification.yaml"
[ -n "$overall_fn" ] || fail "overall_text function missing from slack-notification.yaml"
# shellcheck disable=SC1090
eval "$status_fn"
# shellcheck disable=SC1090
eval "$overall_fn"

[ "$(status_text PASSED)" = "PASSED" ] || fail "PASSED must stay PASSED"
[ "$(status_text FAILED)" = "FAILED" ] || fail "FAILED must stay FAILED (got $(status_text FAILED))"
[ "$(status_text Succeeded)" = "PASSED" ] || fail "Succeeded must map to PASSED"
[ "$(status_text Failed)" = "FAILED" ] || fail "Failed must map to FAILED"
[ "$(status_text Skipped)" = "SKIPPED" ] || fail "Skipped must map to SKIPPED"
[ "$(status_text None)" = "SKIPPED" ] || fail "None must map to SKIPPED"
[ "$(status_text "")" = "SKIPPED" ] || fail "empty status must map to SKIPPED"

# verify-results failed, Linux tests failed, other lanes passed.
# Task status would still be Succeeded because run-os-e2e exits 0.
[ "$(overall_text FAILED PASSED PASSED Failed)" = "FAILED" ] \
  || fail "failed lane must make overall FAILED"
[ "$(status_text FAILED)" = "FAILED" ] || fail "failed lane text must be FAILED"

[ "$(overall_text PASSED PASSED PASSED Succeeded)" = "PASSED" ] \
  || fail "all passed lanes and successful verify must be PASSED"
[ "$(overall_text PASSED PASSED PASSED Failed)" = "FAILED" ] \
  || fail "failed verify must be FAILED"
[ "$(overall_text PASSED FAILED PASSED None)" = "FAILED" ] \
  || fail "FAILED lane with verify skipped must be FAILED"
[ "$(overall_text PASSED PASSED PASSED None)" = "INCOMPLETE" ] \
  || fail "verify skipped must be INCOMPLETE"
[ "$(overall_text PASSED SKIPPED PASSED Succeeded)" = "INCOMPLETE" ] \
  || fail "skipped lane must be INCOMPLETE"

# Early lane failures must still emit testStatus. A missing result breaks finally.
if grep -q 'exit 1' "$RUN_OS"; then
  fail "run-os-e2e must write testStatus and exit 0 on early failure"
fi
# A timeout kills the container before the final copy. Record FAILED first.
awk '
  /ami and keyName are empty/ { exit (seen ? 0 : 1) }
  $1 == "write_failed" { seen = 1 }
' "$RUN_OS" || fail "run-os-e2e must record FAILED before the first early return"

echo "OK"
