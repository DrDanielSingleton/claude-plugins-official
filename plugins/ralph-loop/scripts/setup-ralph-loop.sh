#!/bin/bash

# Ralph Loop Setup Script
# Creates state file for in-session Ralph loop

set -euo pipefail

HOOK_MODE=0
SESSION_ID="${CLAUDE_CODE_SESSION_ID:-}"
STATE_TEMP_FILE=""
SETUP_ARG_COUNT=0
SETUP_ARGS=()
SETUP_SEPARATORS=()

cleanup() {
  local status=$?

  if [[ -n "$STATE_TEMP_FILE" ]] && [[ -f "$STATE_TEMP_FILE" ]]; then
    rm -f -- "$STATE_TEMP_FILE"
  fi

  trap - EXIT
  if [[ $HOOK_MODE -eq 1 ]] && [[ $status -ne 0 ]]; then
    # Claude Code blocks a UserPromptExpansion when a command hook exits 2.
    exit 2
  fi
  exit "$status"
}
trap cleanup EXIT

# Capture a JSON string without losing trailing newlines to command
# substitution. The record-separator sentinel is removed after jq succeeds.
capture_json_string() {
  local json_input="$1"
  local jq_filter="$2"
  local destination="$3"
  local captured

  if ! captured=$(printf '%s' "$json_input" | jq -erj \
    "($jq_filter | if type == \"string\" then . else error(\"expected string\") end), \"\\u001e\""); then
    return 1
  fi

  captured="${captured%$'\036'}"
  printf -v "$destination" '%s' "$captured"
}

quote_has_closer() {
  local input="$1"
  local start="$2"
  local quote="$3"
  local i

  for ((i = start + 1; i < ${#input}; i++)); do
    if [[ "${input:i:1}" == "$quote" ]]; then
      return 0
    fi
  done
  return 1
}

# Tokenize slash-command arguments as data, never as shell source. Quotes at
# the beginning of a token group multiword values. Apostrophes within words,
# backslashes, substitutions, redirects, and operators remain literal text.
parse_command_arguments() {
  local input="$1"
  local token=""
  local separator=""
  local token_separator=""
  local quote=""
  local char
  local token_started=0
  local i

  SETUP_ARG_COUNT=0

  for ((i = 0; i < ${#input}; i++)); do
    char="${input:i:1}"

    if [[ -n "$quote" ]]; then
      if [[ "$char" == "$quote" ]]; then
        quote=""
      else
        token+="$char"
      fi
      continue
    fi

    if [[ "$char" =~ [[:space:]] ]]; then
      if [[ $token_started -eq 1 ]]; then
        SETUP_ARGS[$SETUP_ARG_COUNT]="$token"
        SETUP_SEPARATORS[$SETUP_ARG_COUNT]="$token_separator"
        SETUP_ARG_COUNT=$((SETUP_ARG_COUNT + 1))
        token=""
        token_started=0
        token_separator=""
      fi
      separator+="$char"
      continue
    fi

    if [[ $token_started -eq 0 ]]; then
      token_separator="$separator"
      separator=""
      token_started=1
      if { [[ "$char" == "'" ]] || [[ "$char" == '"' ]]; } && quote_has_closer "$input" "$i" "$char"; then
        quote="$char"
        continue
      fi
    fi

    token+="$char"
  done

  if [[ $token_started -eq 1 ]]; then
    SETUP_ARGS[$SETUP_ARG_COUNT]="$token"
    SETUP_SEPARATORS[$SETUP_ARG_COUNT]="$token_separator"
    SETUP_ARG_COUNT=$((SETUP_ARG_COUNT + 1))
  fi
}

if [[ "${1:-}" == "--user-prompt-expansion" ]]; then
  HOOK_MODE=1
  if [[ $# -ne 1 ]]; then
    echo "❌ Ralph Loop hook error: --user-prompt-expansion does not accept arguments" >&2
    exit 1
  fi
  if ! command -v jq >/dev/null 2>&1; then
    echo "❌ Ralph Loop requires jq to process UserPromptExpansion input" >&2
    echo "   Install jq, then invoke /ralph-loop again." >&2
    exit 1
  fi

  HOOK_INPUT=$(cat)
  if ! capture_json_string "$HOOK_INPUT" '.command_name' COMMAND_NAME; then
    echo "❌ Ralph Loop received invalid UserPromptExpansion JSON: command_name must be a string" >&2
    exit 1
  fi

  # The hooks.json matcher is exact; this second check prevents accidental
  # setup if a host invokes the script for another command.
  if [[ "$COMMAND_NAME" != "ralph-loop:ralph-loop" ]]; then
    exit 0
  fi

  if ! capture_json_string "$HOOK_INPUT" '.command_source' COMMAND_SOURCE || \
     ! capture_json_string "$HOOK_INPUT" '.expansion_type' EXPANSION_TYPE || \
     ! capture_json_string "$HOOK_INPUT" '(.command_args // "")' COMMAND_ARGS || \
     ! capture_json_string "$HOOK_INPUT" '(.session_id // "")' SESSION_ID; then
    echo "❌ Ralph Loop received incomplete UserPromptExpansion input" >&2
    exit 1
  fi

  if [[ "$COMMAND_SOURCE" != "plugin" ]] || [[ "$EXPANSION_TYPE" != "slash_command" ]]; then
    echo "❌ Ralph Loop requires a plugin command UserPromptExpansion event" >&2
    echo "   Update Claude Code or enable plugin hooks, then invoke /ralph-loop again." >&2
    exit 1
  fi
  if [[ -z "$SESSION_ID" ]] || [[ ! "$SESSION_ID" =~ ^[A-Za-z0-9._:-]+$ ]]; then
    echo "❌ Ralph Loop received an invalid session_id from UserPromptExpansion" >&2
    exit 1
  fi
  if [[ -z "${COMMAND_ARGS//[[:space:]]/}" ]]; then
    SETUP_ARG_COUNT=0
  else
    parse_command_arguments "$COMMAND_ARGS"
  fi
else
  SETUP_ARG_COUNT=$#
  if [[ $SETUP_ARG_COUNT -gt 0 ]]; then
    SETUP_ARGS=("$@")
    for ((i = 0; i < SETUP_ARG_COUNT; i++)); do
      if [[ $i -eq 0 ]]; then
        SETUP_SEPARATORS[$i]=""
      else
        SETUP_SEPARATORS[$i]=" "
      fi
    done
  fi
fi

# Parse arguments
MAX_ITERATIONS=0
COMPLETION_PROMISE="null"
PROMPT=""
PROMPT_STARTED=0

# Parse options and positional arguments
i=0
while [[ $i -lt $SETUP_ARG_COUNT ]]; do
  ARGUMENT="${SETUP_ARGS[$i]}"
  case "$ARGUMENT" in
    -h|--help)
      cat << 'HELP_EOF'
Ralph Loop - Interactive self-referential development loop

USAGE:
  /ralph-loop [PROMPT...] [OPTIONS]

ARGUMENTS:
  PROMPT...    Initial prompt to start the loop (can be multiple words without quotes)

OPTIONS:
  --max-iterations <n>           Maximum iterations before auto-stop (default: unlimited)
  --completion-promise '<text>'  Promise phrase (USE QUOTES for multi-word)
  -h, --help                     Show this help message

DESCRIPTION:
  Starts a Ralph Loop in your CURRENT session. The stop hook prevents
  exit and feeds your output back as input until completion or iteration limit.

  To signal completion, you must output: <promise>YOUR_PHRASE</promise>

  Use this for:
  - Interactive iteration where you want to see progress
  - Tasks requiring self-correction and refinement
  - Learning how Ralph works

EXAMPLES:
  /ralph-loop Build a todo API --completion-promise 'DONE' --max-iterations 20
  /ralph-loop --max-iterations 10 Fix the auth bug
  /ralph-loop Refactor cache layer  (runs forever)
  /ralph-loop --completion-promise 'TASK COMPLETE' Create a REST API

STOPPING:
  Only by reaching --max-iterations or detecting --completion-promise
  No manual stop - Ralph runs infinitely by default!

MONITORING:
  # View current iteration:
  grep '^iteration:' .claude/ralph-loop.local.md

  # View full state:
  head -10 .claude/ralph-loop.local.md
HELP_EOF
      exit 0
      ;;
    --max-iterations)
      if [[ $((i + 1)) -ge $SETUP_ARG_COUNT ]] || [[ -z "${SETUP_ARGS[$((i + 1))]}" ]]; then
        echo "❌ Error: --max-iterations requires a number argument" >&2
        echo "" >&2
        echo "   Valid examples:" >&2
        echo "     --max-iterations 10" >&2
        echo "     --max-iterations 50" >&2
        echo "     --max-iterations 0  (unlimited)" >&2
        echo "" >&2
        echo "   You provided: --max-iterations (with no number)" >&2
        exit 1
      fi
      OPTION_VALUE="${SETUP_ARGS[$((i + 1))]}"
      if ! [[ "$OPTION_VALUE" =~ ^[0-9]+$ ]]; then
        echo "❌ Error: --max-iterations must be a positive integer or 0, got: $OPTION_VALUE" >&2
        echo "" >&2
        echo "   Valid examples:" >&2
        echo "     --max-iterations 10" >&2
        echo "     --max-iterations 50" >&2
        echo "     --max-iterations 0  (unlimited)" >&2
        echo "" >&2
        echo "   Invalid: decimals (10.5), negative numbers (-5), text" >&2
        exit 1
      fi
      MAX_ITERATIONS="$OPTION_VALUE"
      i=$((i + 2))
      ;;
    --completion-promise)
      if [[ $((i + 1)) -ge $SETUP_ARG_COUNT ]] || [[ -z "${SETUP_ARGS[$((i + 1))]}" ]]; then
        echo "❌ Error: --completion-promise requires a text argument" >&2
        echo "" >&2
        echo "   Valid examples:" >&2
        echo "     --completion-promise 'DONE'" >&2
        echo "     --completion-promise 'TASK COMPLETE'" >&2
        echo "     --completion-promise 'All tests passing'" >&2
        echo "" >&2
        echo "   You provided: --completion-promise (with no text)" >&2
        echo "" >&2
        echo "   Note: Multi-word promises must be quoted!" >&2
        exit 1
      fi
      COMPLETION_PROMISE="${SETUP_ARGS[$((i + 1))]}"
      i=$((i + 2))
      ;;
    *)
      # Preserve whitespace between prompt tokens from command_args. Direct
      # argv callers retain their existing single-space joining behavior.
      if [[ $PROMPT_STARTED -eq 0 ]]; then
        PROMPT="$ARGUMENT"
        PROMPT_STARTED=1
      else
        PROMPT+="${SETUP_SEPARATORS[$i]}$ARGUMENT"
      fi
      i=$((i + 1))
      ;;
  esac
done

# Validate missing, empty, and whitespace-only prompts without expanding an
# empty array under nounset (including macOS Bash 3.2).
if [[ -z "${PROMPT//[[:space:]]/}" ]]; then
  echo "❌ Error: No prompt provided" >&2
  echo "" >&2
  echo "   Ralph needs a task description to work on." >&2
  echo "" >&2
  echo "   Examples:" >&2
  echo "     /ralph-loop Build a REST API for todos" >&2
  echo "     /ralph-loop Fix the auth bug --max-iterations 20" >&2
  echo "     /ralph-loop --completion-promise 'DONE' Refactor code" >&2
  echo "" >&2
  echo "   For all options: /ralph-loop --help" >&2
  exit 1
fi

# Create state file for stop hook (markdown with YAML frontmatter)
mkdir -p .claude

# Quote completion promise for YAML if it contains special chars or is not null
if [[ -n "$COMPLETION_PROMISE" ]] && [[ "$COMPLETION_PROMISE" != "null" ]]; then
  COMPLETION_PROMISE_YAML="\"$COMPLETION_PROMISE\""
else
  COMPLETION_PROMISE_YAML="null"
fi

if ! STATE_TEMP_FILE=$(mktemp ".claude/ralph-loop.local.md.tmp.XXXXXX"); then
  echo "❌ Error: Could not create Ralph loop state" >&2
  exit 1
fi
chmod 600 "$STATE_TEMP_FILE"

cat > "$STATE_TEMP_FILE" <<EOF
---
active: true
iteration: 1
session_id: $SESSION_ID
max_iterations: $MAX_ITERATIONS
completion_promise: $COMPLETION_PROMISE_YAML
started_at: "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
---

$PROMPT
EOF

mv -f "$STATE_TEMP_FILE" .claude/ralph-loop.local.md
STATE_TEMP_FILE=""

# UserPromptExpansion only performs deterministic setup. The expanded command
# below supplies the task to the model; hook stdout must not alter that prompt.
if [[ $HOOK_MODE -eq 1 ]]; then
  exit 0
fi

# Output setup message
cat <<EOF
🔄 Ralph loop activated in this session!

Iteration: 1
Max iterations: $(if [[ $MAX_ITERATIONS -gt 0 ]]; then echo $MAX_ITERATIONS; else echo "unlimited"; fi)
Completion promise: $(if [[ "$COMPLETION_PROMISE" != "null" ]]; then echo "${COMPLETION_PROMISE//\"/} (ONLY output when TRUE - do not lie!)"; else echo "none (runs forever)"; fi)

The stop hook is now active. When you try to exit, the SAME PROMPT will be
fed back to you. You'll see your previous work in files, creating a
self-referential loop where you iteratively improve on the same task.

To monitor: head -10 .claude/ralph-loop.local.md

⚠️  WARNING: This loop cannot be stopped manually! It will run infinitely
    unless you set --max-iterations or --completion-promise.

🔄
EOF

# Output the initial prompt if provided
if [[ -n "$PROMPT" ]]; then
  echo ""
  echo "$PROMPT"
fi

# Display completion promise requirements if set
if [[ "$COMPLETION_PROMISE" != "null" ]]; then
  echo ""
  echo "═══════════════════════════════════════════════════════════"
  echo "CRITICAL - Ralph Loop Completion Promise"
  echo "═══════════════════════════════════════════════════════════"
  echo ""
  echo "To complete this loop, output this EXACT text:"
  echo "  <promise>$COMPLETION_PROMISE</promise>"
  echo ""
  echo "STRICT REQUIREMENTS (DO NOT VIOLATE):"
  echo "  ✓ Use <promise> XML tags EXACTLY as shown above"
  echo "  ✓ The statement MUST be completely and unequivocally TRUE"
  echo "  ✓ Do NOT output false statements to exit the loop"
  echo "  ✓ Do NOT lie even if you think you should exit"
  echo ""
  echo "IMPORTANT - Do not circumvent the loop:"
  echo "  Even if you believe you're stuck, the task is impossible,"
  echo "  or you've been running too long - you MUST NOT output a"
  echo "  false promise statement. The loop is designed to continue"
  echo "  until the promise is GENUINELY TRUE. Trust the process."
  echo ""
  echo "  If the loop should stop, the promise statement will become"
  echo "  true naturally. Do not force it by lying."
  echo "═══════════════════════════════════════════════════════════"
fi
