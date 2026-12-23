#!/bin/bash

# Ralph Loop Setup Script
# Creates state file for in-session Ralph loop

set -euo pipefail

ARGUMENTS_FILE=".claude/ralph-loop.arguments"

# Parse command text without evaluating it as shell syntax. Quotes and
# backslashes only group or escape characters; expansions and operators stay
# literal prompt text.
parse_argument_string() {
  local input="$1"
  local token=""
  local quote=""
  local char
  local token_started=0
  local escaped=0
  local i

  PARSED_ARGUMENTS=()

  for ((i = 0; i < ${#input}; i++)); do
    char="${input:i:1}"

    if [[ $escaped -eq 1 ]]; then
      token+="$char"
      token_started=1
      escaped=0
      continue
    fi

    if [[ "$quote" == "'" ]]; then
      if [[ "$char" == "'" ]]; then
        quote=""
      else
        token+="$char"
      fi
      continue
    fi

    if [[ "$quote" == '"' ]]; then
      case "$char" in
        '"') quote="" ;;
        \\)
          case "${input:i+1:1}" in
            '"'|'$'|'`'|\\) escaped=1 ;;
            *) token+="\\" ;;
          esac
          ;;
        *) token+="$char" ;;
      esac
      continue
    fi

    case "$char" in
      "'")
        quote="'"
        token_started=1
        ;;
      '"')
        quote='"'
        token_started=1
        ;;
      \\)
        escaped=1
        token_started=1
        ;;
      *)
        if [[ "$char" =~ [[:space:]] ]]; then
          if [[ $token_started -eq 1 ]]; then
            PARSED_ARGUMENTS+=("$token")
            token=""
            token_started=0
          fi
        else
          token+="$char"
          token_started=1
        fi
        ;;
    esac
  done

  if [[ $escaped -eq 1 ]]; then
    echo "❌ Error: trailing backslash in Ralph loop arguments" >&2
    return 1
  fi

  if [[ -n "$quote" ]]; then
    echo "❌ Error: unmatched $quote quote in Ralph loop arguments" >&2
    return 1
  fi

  if [[ $token_started -eq 1 ]]; then
    PARSED_ARGUMENTS+=("$token")
  fi
}

# The slash command uses a structured file write so raw command arguments are
# never substituted into executable shell text.
if [[ "${1:-}" == "--prepare-arguments-file" ]]; then
  if [[ $# -ne 1 ]]; then
    echo "❌ Error: --prepare-arguments-file does not accept arguments" >&2
    exit 1
  fi

  mkdir -p .claude
  if [[ -e "$ARGUMENTS_FILE" ]] || [[ -L "$ARGUMENTS_FILE" ]]; then
    echo "❌ Error: Ralph loop argument staging file already exists: $ARGUMENTS_FILE" >&2
    echo "   Remove it only if no other Ralph setup is in progress." >&2
    exit 1
  fi

  if ! (umask 077; set -o noclobber; : > "$ARGUMENTS_FILE") 2>/dev/null; then
    echo "❌ Error: Could not securely create Ralph loop argument staging file" >&2
    exit 1
  fi

  echo "Ralph loop argument staging file is ready."
  exit 0
fi

if [[ "${1:-}" == "--consume-arguments-file" ]]; then
  if [[ $# -ne 1 ]]; then
    echo "❌ Error: --consume-arguments-file does not accept arguments" >&2
    exit 1
  fi

  if [[ ! -f "$ARGUMENTS_FILE" ]] || [[ -L "$ARGUMENTS_FILE" ]] || [[ ! -O "$ARGUMENTS_FILE" ]]; then
    echo "❌ Error: Ralph loop argument staging file is missing or unsafe" >&2
    exit 1
  fi

  RAW_ARGUMENTS=$(<"$ARGUMENTS_FILE")
  rm -- "$ARGUMENTS_FILE"
  parse_argument_string "$RAW_ARGUMENTS"
  set -- "${PARSED_ARGUMENTS[@]}"
fi

# Parse arguments
PROMPT_PARTS=()
MAX_ITERATIONS=0
COMPLETION_PROMISE="null"

# Parse options and positional arguments
while [[ $# -gt 0 ]]; do
  case $1 in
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
      if [[ -z "${2:-}" ]]; then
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
      if ! [[ "$2" =~ ^[0-9]+$ ]]; then
        echo "❌ Error: --max-iterations must be a positive integer or 0, got: $2" >&2
        echo "" >&2
        echo "   Valid examples:" >&2
        echo "     --max-iterations 10" >&2
        echo "     --max-iterations 50" >&2
        echo "     --max-iterations 0  (unlimited)" >&2
        echo "" >&2
        echo "   Invalid: decimals (10.5), negative numbers (-5), text" >&2
        exit 1
      fi
      MAX_ITERATIONS="$2"
      shift 2
      ;;
    --completion-promise)
      if [[ -z "${2:-}" ]]; then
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
      COMPLETION_PROMISE="$2"
      shift 2
      ;;
    *)
      # Non-option argument - collect all as prompt parts
      PROMPT_PARTS+=("$1")
      shift
      ;;
  esac
done

# Join all prompt parts with spaces
PROMPT="${PROMPT_PARTS[*]:-}"

# Validate prompt is non-empty
if [[ -z "$PROMPT" ]]; then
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

cat > .claude/ralph-loop.local.md <<EOF
---
active: true
iteration: 1
session_id: ${CLAUDE_CODE_SESSION_ID:-}
max_iterations: $MAX_ITERATIONS
completion_promise: $COMPLETION_PROMISE_YAML
started_at: "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
---

$PROMPT
EOF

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
