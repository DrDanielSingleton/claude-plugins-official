#!/bin/bash

set -euo pipefail

PLUGIN_ROOT=$(cd "$(dirname "$0")/.." && pwd)
SETUP_SCRIPT="$PLUGIN_ROOT/scripts/setup-ralph-loop.sh"
STOP_HOOK="$PLUGIN_ROOT/hooks/stop-hook.sh"
HOOKS_FILE="$PLUGIN_ROOT/hooks/hooks.json"
COMMAND_FILE="$PLUGIN_ROOT/commands/ralph-loop.md"
PLUGIN_MANIFEST="$PLUGIN_ROOT/.claude-plugin/plugin.json"
TEST_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/ralph-loop-tests.XXXXXX")

cleanup() {
  rm -rf -- "$TEST_ROOT"
}
trap cleanup EXIT

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

assert_file_contains() {
  local file="$1"
  local expected="$2"
  grep -Fq -- "$expected" "$file" || fail "$file does not contain: $expected"
}

assert_no_setup_artifacts() {
  local fixture="$1"
  [[ ! -e "$fixture/.claude/ralph-loop.arguments" ]] || fail "shared argument file was created"
  if [[ -d "$fixture/.claude" ]] && find "$fixture/.claude" -name 'ralph-loop.local.md.tmp.*' -print | grep -q .; then
    fail "temporary state file was stranded"
  fi
}

hook_json() {
  local command_name="$1"
  local command_args="$2"
  local session_id="$3"
  jq -cn \
    --arg command_name "$command_name" \
    --arg command_args "$command_args" \
    --arg session_id "$session_id" \
    '{command_name: $command_name, command_source: "plugin", expansion_type: "slash_command", command_args: $command_args, session_id: $session_id}'
}

run_hook() {
  local fixture="$1"
  local input="$2"
  (
    cd "$fixture"
    printf '%s' "$input" | bash "$SETUP_SCRIPT" --user-prompt-expansion
  )
}

state_prompt() {
  awk 'frontmatter<2 && /^---$/{frontmatter++; if(frontmatter==2) {getline}; next} frontmatter==2' "$1"
}

test_hook_registration() {
  [[ $(jq -r '.name' "$PLUGIN_MANIFEST") == "ralph-loop" ]] || fail "plugin name changed"
  [[ $(jq -r '.hooks.UserPromptExpansion | length' "$HOOKS_FILE") == "1" ]] || fail "UserPromptExpansion hook is missing"
  [[ $(jq -r '.hooks.UserPromptExpansion[0].matcher' "$HOOKS_FILE") == '^ralph-loop:ralph-loop$' ]] || fail "hook matcher is not exact"
  [[ $(jq -r '.hooks.UserPromptExpansion[0].hooks[0].onFailure' "$HOOKS_FILE") == "block" ]] || fail "UserPromptExpansion failures do not block"
  assert_file_contains "$HOOKS_FILE" 'setup-ralph-loop.sh\" --user-prompt-expansion'
  [[ $(jq -r '.hooks.Stop | length' "$HOOKS_FILE") == "1" ]] || fail "Stop hook registration changed"
  ! grep -q '^allowed-tools:' "$COMMAND_FILE" || fail "command still grants tools"
  ! grep -q '^```!' "$COMMAND_FILE" || fail "command still contains executable shell"
}

test_literal_hook_arguments() {
  local fixture="$TEST_ROOT/literal"
  local marker="$fixture/should-not-exist"
  local args
  local input
  local expected
  mkdir -p "$fixture"
  args="Don't change the user's API; keep \"quoted words\"; touch $marker && printf \$HOME \$(id) \`id\` --max-iterations 3 --completion-promise \"TASK COMPLETE\""
  expected="Don't change the user's API; keep quoted words; touch $marker && printf \$HOME \$(id) \`id\`"
  input=$(hook_json 'ralph-loop:ralph-loop' "$args" 'session-literal')

  run_hook "$fixture" "$input"

  [[ ! -e "$marker" ]] || fail "literal shell text executed"
  [[ "$(state_prompt "$fixture/.claude/ralph-loop.local.md")" == "$expected" ]] || fail "literal prompt text changed"
  assert_file_contains "$fixture/.claude/ralph-loop.local.md" "session_id: session-literal"
  assert_file_contains "$fixture/.claude/ralph-loop.local.md" "max_iterations: 3"
  assert_file_contains "$fixture/.claude/ralph-loop.local.md" 'completion_promise: "TASK COMPLETE"'
  assert_no_setup_artifacts "$fixture"
}

test_multiline_and_quotes() {
  local fixture="$TEST_ROOT/multiline"
  local args
  local input
  local expected
  mkdir -p "$fixture"
  args=$'First line\nsecond  line --completion-promise \'ALL DONE\' --max-iterations 7'
  expected=$'First line\nsecond  line'
  input=$(hook_json 'ralph-loop:ralph-loop' "$args" 'session-multiline')

  run_hook "$fixture" "$input"

  [[ "$(state_prompt "$fixture/.claude/ralph-loop.local.md")" == "$expected" ]] || fail "multiline prompt layout changed"
  assert_file_contains "$fixture/.claude/ralph-loop.local.md" 'completion_promise: "ALL DONE"'
  assert_file_contains "$fixture/.claude/ralph-loop.local.md" "max_iterations: 7"
}

test_usage_errors_and_retry() {
  local fixture="$TEST_ROOT/retry"
  local value
  local input
  local error_file="$fixture/error"
  local status
  mkdir -p "$fixture"

  input='{"command_name":"ralph-loop:ralph-loop","command_source":"plugin","expansion_type":"slash_command","session_id":"session-missing"}'
  status=0
  run_hook "$fixture" "$input" >/dev/null 2>"$error_file" || status=$?
  [[ $status -eq 2 ]] || fail "missing prompt did not block with status 2"
  assert_file_contains "$error_file" "❌ Error: No prompt provided"
  [[ ! -e "$fixture/.claude/ralph-loop.local.md" ]] || fail "missing prompt created state"

  for value in "" "   " $'\n\t'; do
    input=$(hook_json 'ralph-loop:ralph-loop' "$value" 'session-empty')
    status=0
    run_hook "$fixture" "$input" >/dev/null 2>"$error_file" || status=$?
    [[ $status -eq 2 ]] || fail "empty prompt did not block with status 2"
    assert_file_contains "$error_file" "❌ Error: No prompt provided"
    [[ ! -e "$fixture/.claude/ralph-loop.local.md" ]] || fail "empty prompt created state"
    assert_no_setup_artifacts "$fixture"
  done

  input=$(hook_json 'ralph-loop:ralph-loop' 'Retry task --max-iterations nope' 'session-retry')
  status=0
  run_hook "$fixture" "$input" >/dev/null 2>&1 || status=$?
  [[ $status -eq 2 ]] || fail "invalid setup did not block with status 2"
  assert_no_setup_artifacts "$fixture"

  input=$(hook_json 'ralph-loop:ralph-loop' 'Retry task --max-iterations 2' 'session-retry')
  run_hook "$fixture" "$input"
  assert_file_contains "$fixture/.claude/ralph-loop.local.md" "max_iterations: 2"
}

test_unrelated_command() {
  local fixture="$TEST_ROOT/unrelated"
  local input
  mkdir -p "$fixture"
  input=$(hook_json 'other-plugin:other-command' 'Do not start Ralph' 'other-session')

  run_hook "$fixture" "$input"

  [[ ! -e "$fixture/.claude/ralph-loop.local.md" ]] || fail "unrelated command created Ralph state"
}

test_direct_argv_caller() {
  local fixture="$TEST_ROOT/direct"
  mkdir -p "$fixture"

  (
    cd "$fixture"
    CLAUDE_CODE_SESSION_ID='session-direct' bash "$SETUP_SCRIPT" "Direct caller's task" --completion-promise "DONE NOW" --max-iterations 4 >/dev/null
  )

  [[ "$(state_prompt "$fixture/.claude/ralph-loop.local.md")" == "Direct caller's task" ]] || fail "direct argv prompt changed"
  assert_file_contains "$fixture/.claude/ralph-loop.local.md" "session_id: session-direct"
  assert_file_contains "$fixture/.claude/ralph-loop.local.md" "max_iterations: 4"
  assert_file_contains "$fixture/.claude/ralph-loop.local.md" 'completion_promise: "DONE NOW"'
}

test_normal_stop_behavior() {
  local fixture="$TEST_ROOT/stop"
  mkdir -p "$fixture"
  (
    cd "$fixture"
    CLAUDE_CODE_SESSION_ID='session-stop' bash "$SETUP_SCRIPT" "Stop normally" --max-iterations 1 >/dev/null
    printf '%s' '{"session_id":"session-stop","transcript_path":"unused"}' | bash "$STOP_HOOK" >/dev/null
  )

  [[ ! -e "$fixture/.claude/ralph-loop.local.md" ]] || fail "Stop hook did not remove completed state"
}

test_hook_registration
test_literal_hook_arguments
test_multiline_and_quotes
test_usage_errors_and_retry
test_unrelated_command
test_direct_argv_caller
test_normal_stop_behavior

echo "Ralph Loop UserPromptExpansion regression tests passed"
