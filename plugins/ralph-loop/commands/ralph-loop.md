---
description: "Start Ralph Loop in current session"
argument-hint: "PROMPT [--max-iterations N] [--completion-promise TEXT]"
hide-from-slash-command-tool: "true"
---

# Ralph Loop Command

The Ralph Loop plugin's synchronous `UserPromptExpansion` hook initializes the loop before this command expands. Setup failures block the command and report an error; no model action or tool call should perform setup.

This requires a Claude Code version that supports `UserPromptExpansion` and has plugin hooks enabled. If Claude Code reports that the hook is unsupported or disabled, update Claude Code or enable plugin hooks, then invoke `/ralph-loop` again.

Please work on this task:

$ARGUMENTS

When you try to exit, the Ralph loop will feed the SAME PROMPT back to you for the next iteration. You'll see your previous work in files and git history, allowing you to iterate and improve.

CRITICAL RULE: If a completion promise is set, you may ONLY output it when the statement is completely and unequivocally TRUE. Do not output false promises to escape the loop, even if you think you're stuck or should exit for other reasons. The loop is designed to continue until genuine completion.
