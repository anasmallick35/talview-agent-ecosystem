---
name: review-pr
description: Review someone else's pull request — runs the workspace code-review pipeline, adds the React quality rubric and the rules learned from past review, and posts only the comments the human picks. Use when given a colleague's PR number or URL to review, or "review this PR". Not for comments left on your own PRs (that is /tlv:review-round).
argument-hint: "<pr-number | pr-url> [more PRs]"
---

# Review someone else's PR

The workspace `code-review` skill owns the pipeline: worktree, preflight, analysis,
review file, posting, cleanup. This skill adds one independent pass and a stricter filter.
Do not re-implement any of its steps here.

`$ARGUMENTS` is one or more PRs. Empty: ask which PR. Several: finish one, including its
confirmation, before starting the next.

## 1. Check it is theirs

```bash
gh pr view <PR> --json author,title,state,isDraft,baseRefName,headRefName,url
gh api user -q .login
```

| Result | Do |
| --- | --- |
| Author is someone else, open, not a draft | Continue |
| Author is you | Stop. Offer `/tlv:review-round` for comments on it, or `code-review` for a self-review |
| Draft, merged or closed | Say so and stop |

No `/tlv:start` run is created: a review has no phases and nothing to ship.

## 2. Run code-review, with these additions

Read `.claude/skills/code-review/SKILL.md` in the PR's repository and follow it. If the
repository has no such skill, do section 3 over the PR's diff, report in the conversation
and post nothing.

- **Base branch.** `AGENT_PROMPT.md` names `origin/develop`. When the PR targets another
  branch, replace it with `origin/<baseRefName>` before sending the prompt. Otherwise a
  stacked PR is blamed for its parent's code.
- **Ticket.** Read it with whichever Linear tool is connected; the tool name written in
  the skill may be out of date. If the ticket cannot be read, its stop rule still holds.
- **Before B8**, add the quality pass below.

## 3. The quality pass

Launch one more `general-purpose` sub-agent, in parallel with the B4 one. Do not show
either the other's findings. Give it:

- the worktree path, the base ref and every changed `.ts`/`.tsx` file (the 10-file cap in
  `code-review` applies here too)
- the PR's goal in one sentence, from the ticket
- the path of `../react-code-quality/SKILL.md`, to read with the reference files that
  match the diff
- the text of the learned rules. A sub-agent does not get SessionStart context, so paste
  them in:

  ```bash
  L="$(ls "${CLAUDE_PLUGIN_ROOT}"/../{,../}talview-learn/{,*/}scripts/lesson.sh 2>/dev/null | sort -V | tail -1)"
  [ -n "$L" ] && cat "$("$L" path)/active-rules.md" 2>/dev/null
  ```

- the output format from `AGENT_PROMPT.md`, so `validate-findings.sh` can check it
- this brief: *try to show the change is wrong or larger than it needs to be. For each new
  helper, hook, component or option, search the repository for one that already does the
  job, and name its path.*
- if `ponytail:ponytail-review` is installed, its "Lean" list as extra things to look for.
  Only that list: its other checks, groups and output format do not apply, and required
  tests, stories, translations and accessibility code are never lean findings

Severity follows the `code-review` ladder, not the rubric's. A learned rule is this
reviewer's experience, not a team rule the author agreed to: state what goes wrong, never
"we have a rule". It is P2 unless the failure it causes is worse.

## 4. Filter before showing anything

Merge both sets into `criticalFindings`, then drop a finding when:

- another finding, or a human comment already on the PR, makes the same point
- it names no input, state or maintenance cost that goes wrong
- you re-read the line in the worktree and the claim does not hold
- it is about code this PR did not add or change

"Could be smaller" is P2. It is P1 only when the PR duplicates something that exists, and
the comment names the existing path.

## 5. Show, then post what they pick

In the conversation, in this order:

1. What the PR does, in two sentences
2. The findings, each with `file:line` and the exact comment
3. What was not checked
4. Your verdict: ready, or what to fix first. This is for the human and is never posted

Then hand over to `post-to-github` as `code-review` Phase D says. It asks which comments
to post, and posts only those.

- Post nothing without an explicit yes for this PR.
- Never approve, request changes, merge, or push to the author's branch.
- No findings: say so and post nothing. Do not invent one to look thorough.
