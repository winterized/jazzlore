#!/bin/sh
# Saves the reviewer's final report, word for word, as the review record for
# the commit it reviewed. Neither the reviewer (which has no write tools) nor
# the implementing session writes this file.
#
# .claude/settings.json registers it for two events:
#   - PostToolUse on SubagentHandback. In auto mode a subagent delivers its
#     report with that tool, and the report is the call's tool_input.message.
#     Only the reviewer's own call counts (agent_type "reviewer").
#   - SubagentStop for the reviewer. Outside auto mode the report is the
#     reviewer's last message. In auto mode this event is ignored: the
#     reviewer also stops while it waits for background work, mid-review,
#     and its report arrives through the handback anyway. Outside auto mode,
#     a last message without a VERDICT line is treated the same way.
#
# Records go to <main checkout>/.claude/reviews/<branch>/, which is git-ignored
# and shared by every worktree, so a record outlives the task's worktree.
# Records older than 30 days are deleted each time a new one is written.
#
# Always exits 0. If anything here fails there is no valid record, and
# land.sh refuses to land without one, so failure is safe.

input=$(cat)
field() { printf '%s' "$input" | jq -r "$1 // empty" 2>/dev/null; }
has_verdict() { printf '%s\n' "$1" | grep -Eq 'VERDICT:[[:space:]*_`]*(PASS|BLOCK)'; }

cwd=$(field .cwd)
mode=$(field .permission_mode)
event=$(field .hook_event_name)

case $event in
  PostToolUse)
    [ "$(field .tool_name)" = SubagentHandback ] || exit 0
    [ "$(field .agent_type)" = reviewer ] || exit 0
    report=$(field .tool_input.message); from="handback" ;;
  *)
    [ "$mode" = auto ] && exit 0
    report=$(field .last_assistant_message); from="last message"
    has_verdict "$report" || exit 0 ;;
esac

top=$(git -C "${cwd:-.}" rev-parse --show-toplevel 2>/dev/null) || exit 0
common=$(cd "$top" && cd "$(git rev-parse --git-common-dir)" && pwd -P) || exit 0
main_root=$(dirname "$common")

head=$(git -C "$top" rev-parse HEAD 2>/dev/null) || exit 0
branch=$(git -C "$top" symbolic-ref --quiet --short HEAD 2>/dev/null || echo detached)
default=$(git -C "$top" symbolic-ref --quiet --short refs/remotes/origin/HEAD 2>/dev/null | sed 's|^origin/||')
[ -n "$default" ] || default=main

verdict=$(printf '%s\n' "$report" | grep -Eo 'VERDICT:[[:space:]*_`]*(PASS|BLOCK)' | tail -n 1 | grep -Eo '(PASS|BLOCK)$')
reviewed=$(printf '%s\n' "$report" | grep -Eo 'REVIEWED:[[:space:]*_`]*[0-9a-f]{40}' | tail -n 1 | grep -Eo '[0-9a-f]{40}$')

# A record counts only if it is a complete review of exactly the commit the
# branch is at, made with the reviewer definition and hooks the branch started
# from, and with no second agent file calling itself "reviewer".
reason=""
if [ -z "$report" ]; then
  reason="the reviewer handed back an empty report"
elif [ -z "$verdict" ]; then
  reason="the report has no VERDICT line"
elif [ -z "$reviewed" ]; then
  reason="the report has no REVIEWED line"
elif [ "$reviewed" != "$head" ]; then
  reason="the report covers $reviewed but the branch is at $head"
elif [ -n "$(git -C "$top" status --porcelain 2>/dev/null)" ]; then
  reason="the working tree had uncommitted changes when the review ended"
else
  base=$(git -C "$top" merge-base "origin/$default" "$head" 2>/dev/null)
  other=$(git -C "$top" ls-files -- '*.md' | grep -E '(^|/)\.claude/agents/' |
          grep -vx '.claude/agents/reviewer.md' |
          while IFS= read -r f; do
            if grep -Eq "^name:[[:space:]]*[\"']?reviewer[\"']?[[:space:]]*\$" "$top/$f" 2>/dev/null; then
              echo "$f"; break
            fi
          done)
  if [ -n "$base" ] && ! git -C "$top" diff --quiet "$base" -- \
       .claude/settings.json .claude/hooks .claude/agents/reviewer.md 2>/dev/null; then
    reason="the branch changes .claude/settings.json, .claude/hooks or .claude/agents/reviewer.md"
  elif [ -n "$other" ]; then
    reason="$other also defines an agent called reviewer"
  fi
fi

dir="$main_root/.claude/reviews/$(printf '%s' "$branch" | tr '/ ' '--')"
mkdir -p "$dir" || exit 0
stamp=$(date -u +%Y%m%dT%H%M%SZ)
file="$dir/$stamp-$(printf '%s' "$head" | cut -c1-10).md"

{
  echo "<!-- Review record, written by $0 from the reviewer's report. -->"
  echo "branch: $branch"
  echo "commit: $head"
  echo "date: $stamp"
  echo "verdict: ${verdict:-NONE}"
  echo "source: ${from:-none}"
  if [ -z "$reason" ]; then echo "valid: yes"; else echo "valid: no ($reason)"; fi
  echo
  echo "---"
  echo
  printf '%s\n' "$report"
} > "$file" || exit 0

# Tidy up: drop records older than 30 days, then empty folders.
find "$main_root/.claude/reviews" -type f -name '*.md' -mtime +30 -exec rm -f {} + 2>/dev/null
find "$main_root/.claude/reviews" -mindepth 1 -type d -empty -exec rmdir {} + 2>/dev/null

# One line for the person at the terminal.
state="valid"; [ -z "$reason" ] || state="not valid: $reason"
jq -cn --arg m "Review record saved: $file (${verdict:-no verdict}, $state)" '{systemMessage: $m}' 2>/dev/null
exit 0
