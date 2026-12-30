#!/usr/bin/env bash
# Deterministic tests for the talview-core gates.
#
# These are shell tests, not `claude plugin eval` cases, and deliberately so: eval runs
# start in an empty working directory with no git repo, no pnpm and no eslint, where
# every one of these hooks correctly does nothing. Model-call evals cannot observe
# behaviour that only exists inside a real repository. They cost nothing to run and are
# safe in CI.
#
#   ./gates.test.sh            run against a synthetic fixture repo
#
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
export CLAUDE_PLUGIN_ROOT="$(dirname "$HERE")"

pass=0; fail=0
ok()   { printf '  \033[32mok\033[0m   %s\n' "$1"; pass=$((pass+1)); }
no()   { printf '  \033[31mFAIL\033[0m %s\n     %s\n' "$1" "${2:-}"; fail=$((fail+1)); }
check(){ [ "$2" = "$3" ] && ok "$1" || no "$1" "expected '$3', got '$2'"; }

FIX="$(mktemp -d)/fixture"
export TLV_HOME="$(mktemp -d)"
trap 'rm -rf "$FIX" "$TLV_HOME"' EXIT

setup_repo() {
  mkdir -p "$FIX"; cd "$FIX"
  git init -q -b develop .
  git config user.email t@t; git config user.name t
  mkdir -p modules/demo/features/Thing v8/src
  echo '{}' > package.json
  printf 'export const A = 1;\n' > modules/demo/features/Thing/index.ts
  git add -A && git commit -qm base
  # mimic `origin/develop` so merge-base resolves without a real remote
  git update-ref refs/remotes/origin/develop refs/heads/develop
  git checkout -qb feat/demo
}

# A clean pass emits nothing at all, so an empty body is "no decision", not a parse error.
decision() { [ -z "$HOOK_OUT" ] && { echo none; return; }; printf '%s' "$HOOK_OUT" | jq -r '.hookSpecificOutput.permissionDecision // "none"'; }

hook() { # hook <script> <json>   -> prints stdout, sets HOOK_RC
  local s="$1" j="$2"
  set +e; HOOK_OUT="$(printf '%s' "$j" | bash "$CLAUDE_PLUGIN_ROOT/scripts/$s" 2>/dev/null)"; HOOK_RC=$?; set -e
  printf '%s' "$HOOK_OUT"
}

echo "talview-core gates"
setup_repo

# ---------------------------------------------------------------- no run state
echo
echo "untracked branch (no run state)"
hook dod-gate.sh "{\"cwd\":\"$FIX\",\"hook_event_name\":\"Stop\",\"stop_hook_active\":false}" >/dev/null
check "Stop gate is silent"            "$HOOK_RC" "0"
hook pre-push-gate.sh "{\"cwd\":\"$FIX\",\"tool_name\":\"Bash\",\"tool_input\":{\"command\":\"git push\"}}" >/dev/null
check "push is not denied"             "$(decision)" "none"

# ---------------------------------------------------------------- protected branch
echo
echo "protected branches"
git -C "$FIX" checkout -q develop
hook pre-push-gate.sh "{\"cwd\":\"$FIX\",\"tool_name\":\"Bash\",\"tool_input\":{\"command\":\"git push origin develop\"}}" >/dev/null
check "push to develop denied"         "$(decision)" "deny"

# A gate with a known way around it is decoration. Global options sit between the
# binary and the subcommand, and `git -C <dir> push` used to slip past the matcher.
hook pre-push-gate.sh "{\"cwd\":\"$FIX\",\"tool_name\":\"Bash\",\"tool_input\":{\"command\":\"git -C $FIX push origin develop\"}}" >/dev/null
check "git -C ... push still caught"   "$(decision)" "deny"
hook pre-push-gate.sh "{\"cwd\":\"$FIX\",\"tool_name\":\"Bash\",\"tool_input\":{\"command\":\"git --no-pager push origin develop\"}}" >/dev/null
check "git --opt push still caught"    "$(decision)" "deny"
git -C "$FIX" checkout -q feat/demo

# ------------------------------------------------------------------- cross-repo push
# Pushing repo B from a session rooted in repo A is ordinary. The gate must judge the
# branch it is actually about to push, not the session's — denying a push it was never
# asked about is how people learn to ignore a gate.
echo
echo "cross-repo push"
OTHER="$(mktemp -d)/other"; mkdir -p "$OTHER"
git init -q -b develop "$OTHER"
git -C "$OTHER" config user.email t@t; git -C "$OTHER" config user.name t
echo x > "$OTHER/f.txt"; git -C "$OTHER" add -A; git -C "$OTHER" commit -qm base
git -C "$OTHER" checkout -qb feat/elsewhere
git -C "$FIX" checkout -q develop
hook pre-push-gate.sh "{\"cwd\":\"$FIX\",\"tool_name\":\"Bash\",\"tool_input\":{\"command\":\"cd $OTHER && git push -u origin feat/elsewhere\"}}" >/dev/null
check "judges the cd'd repo, not the session" "$(decision)" "none"
git -C "$OTHER" checkout -q develop
hook pre-push-gate.sh "{\"cwd\":\"$FIX\",\"tool_name\":\"Bash\",\"tool_input\":{\"command\":\"cd $OTHER && git push origin develop\"}}" >/dev/null
check "protected branch in the cd'd repo denied" "$(decision)" "deny"

# Half a fix is worse than none: if the branch check follows the cd'd repo but the
# evidence ledger does not, the gate reads another workspace's proof. The ledger for
# the target repo lives under its own name in the state dir.
git -C "$OTHER" checkout -q feat/elsewhere
mkdir -p "$TLV_HOME/.talview/other/runs"
echo '{"ticket":"X-1","track":"feature","phase":"ship","armed":true,"waivers":{},"gateBlocks":0}' \
  > "$TLV_HOME/.talview/other/runs/feat-elsewhere.json"
hook pre-push-gate.sh "{\"cwd\":\"$FIX\",\"tool_name\":\"Bash\",\"tool_input\":{\"command\":\"cd $OTHER && git push -u origin feat/elsewhere\"}}" >/dev/null
check "tracked target repo is denied on no evidence" "$(decision)" "deny"
printf '%s' "$HOOK_OUT" | jq -r '.hookSpecificOutput.permissionDecisionReason' | grep -q 'Never run on this branch' \
  && ok "reads the TARGET repo's ledger" || no "reads the TARGET repo's ledger"
git -C "$FIX" checkout -q feat/demo
rm -rf "$OTHER"

# ---------------------------------------------------------------- non-push bash
echo
echo "unrelated commands"
hook pre-push-gate.sh "{\"cwd\":\"$FIX\",\"tool_name\":\"Bash\",\"tool_input\":{\"command\":\"pnpm run test\"}}" >/dev/null
check "non-push command ignored"       "${HOOK_OUT:-empty}" "empty"
hook pre-push-gate.sh "{\"cwd\":\"$FIX\",\"tool_name\":\"Bash\",\"tool_input\":{\"command\":\"gh stack submit --auto\"}}" >/dev/null
check "gh stack passes through"        "${HOOK_OUT:-empty}" "empty"

# ---------------------------------------------------------------- armed gate
echo
echo "tracked run, gates armed"
RUNS="$TLV_HOME/.talview/fixture/runs"; mkdir -p "$RUNS"
echo '{"ticket":"T-1","track":"feature","phase":"test_unit","armed":true,"waivers":{},"gateBlocks":0}' > "$RUNS/feat-demo.json"
mkdir -p "$FIX/modules/demo/features/Widget"
printf 'export const W = (): null => null;\n' > "$FIX/modules/demo/features/Widget/index.tsx"

hook dod-gate.sh "{\"cwd\":\"$FIX\",\"hook_event_name\":\"Stop\",\"stop_hook_active\":false}" >/dev/null
check "missing test blocks Stop"       "$HOOK_RC" "2"

jq '.waivers.tests = "fixture"' "$RUNS/feat-demo.json" > "$RUNS/t" && mv "$RUNS/t" "$RUNS/feat-demo.json"
hook dod-gate.sh "{\"cwd\":\"$FIX\",\"hook_event_name\":\"Stop\",\"stop_hook_active\":false}" >/dev/null
check "waiver clears the block"        "$HOOK_RC" "0"

jq '.waivers = {} | .armed = false' "$RUNS/feat-demo.json" > "$RUNS/t" && mv "$RUNS/t" "$RUNS/feat-demo.json"
hook dod-gate.sh "{\"cwd\":\"$FIX\",\"hook_event_name\":\"Stop\",\"stop_hook_active\":false}" >/dev/null
check "disarmed run does not block"    "$HOOK_RC" "0"

jq '.armed = true' "$RUNS/feat-demo.json" > "$RUNS/t" && mv "$RUNS/t" "$RUNS/feat-demo.json"
hook dod-gate.sh "{\"cwd\":\"$FIX\",\"hook_event_name\":\"Stop\",\"stop_hook_active\":true}" >/dev/null
check "stop_hook_active short-circuits" "$HOOK_RC" "0"

# ---------------------------------------------------------------- loop breaker
echo
echo "loop breaker"
jq '.gateBlocks = 3' "$RUNS/feat-demo.json" > "$RUNS/t" && mv "$RUNS/t" "$RUNS/feat-demo.json"
hook dod-gate.sh "{\"cwd\":\"$FIX\",\"hook_event_name\":\"Stop\",\"stop_hook_active\":false}" >/dev/null
check "releases at maxGateBlocks"      "$HOOK_RC" "0"
check "counter recorded"               "$(jq -r .gateBlocks "$RUNS/feat-demo.json")" "4"

# ---------------------------------------------------------------- evidence staleness
echo
echo "evidence staleness"
jq '.gateBlocks = 0 | .waivers.tests = "fixture"' "$RUNS/feat-demo.json" > "$RUNS/t" && mv "$RUNS/t" "$RUNS/feat-demo.json"
cd "$FIX"
for c in lint typecheck test; do bash "$CLAUDE_PLUGIN_ROOT/scripts/evidence.sh" record "$c" pass "fixture" >/dev/null; done
hook pre-push-gate.sh "{\"cwd\":\"$FIX\",\"tool_name\":\"Bash\",\"tool_input\":{\"command\":\"git push\"}}" >/dev/null
check "fresh evidence allows push"     "$(decision)" "none"

sleep 1; printf 'export const W2 = 2;\n' >> "$FIX/modules/demo/features/Widget/index.tsx"
hook pre-push-gate.sh "{\"cwd\":\"$FIX\",\"tool_name\":\"Bash\",\"tool_input\":{\"command\":\"git push\"}}" >/dev/null
check "edit after pass -> stale -> deny" "$(decision)" "deny"
printf '%s' "$HOOK_OUT" | jq -r '.hookSpecificOutput.permissionDecisionReason' | grep -q "source changed since" \
  && ok "reason names staleness" || no "reason names staleness" "got: $(printf '%s' "$HOOK_OUT" | jq -r '.hookSpecificOutput.permissionDecisionReason' | tr '\n' ' ')"

# ---------------------------------------------------------------- fail-open
echo
echo "fail-open outside a git repo"
NOGIT="$(mktemp -d)"
hook dod-gate.sh "{\"cwd\":\"$NOGIT\",\"hook_event_name\":\"Stop\",\"stop_hook_active\":false}" >/dev/null
check "no repo -> silent"              "$HOOK_RC" "0"
hook post-edit-lint.sh "{\"cwd\":\"$NOGIT\",\"tool_input\":{\"file_path\":\"$NOGIT/x.tsx\"},\"hook_event_name\":\"PostToolUse\"}" >/dev/null
check "no eslint -> silent"            "${HOOK_OUT:-empty}" "empty"
rm -rf "$NOGIT"

# ------------------------------------------------------------------- stack hold
# "Wait for me before the next PR" is L2 and gets forgotten mid-run. This is the L1
# version: the hold is state, and only a person's command clears it.
echo
echo "stack hold"
RUN="$(dirname "$CLAUDE_PLUGIN_ROOT")/tlv/scripts/run.sh"
if [ -f "$RUN" ]; then
  TLVROOT="$(dirname "$(dirname "$RUN")")"
  TMPL="$TLV_HOME/lessons-under-test"
  # A run already exists on this fixture branch from the armed-gates section, and
  # run.sh correctly refuses a second one — so tolerate it rather than fighting it.
  rg() { ( cd "$FIX" && CLAUDE_PLUGIN_ROOT="$TLVROOT" TLV_LESSONS_DIR="$TMPL" "$RUN" "$@" >/dev/null 2>&1 ) || true; }
  rg start T-9 feature; rg stack init 3
  hook stack-gate.sh "{\"cwd\":\"$FIX\",\"tool_input\":{\"command\":\"gh pr create -t x\"}}" >/dev/null
  check "no hold -> next PR allowed"      "$(decision)" "none"
  rg stack pushed "https://x/pull/1"
  hook stack-gate.sh "{\"cwd\":\"$FIX\",\"tool_input\":{\"command\":\"gh pr create -t x\"}}" >/dev/null
  check "hold -> gh pr create denied"     "$(decision)" "deny"
  hook stack-gate.sh "{\"cwd\":\"$FIX\",\"tool_input\":{\"command\":\"git checkout -b next-one\"}}" >/dev/null
  check "hold -> new branch denied"       "$(decision)" "deny"
  hook stack-gate.sh "{\"cwd\":\"$FIX\",\"tool_input\":{\"command\":\"git push\"}}" >/dev/null
  check "hold -> fixing this PR allowed"  "$(decision)" "none"
  # Someone else's PR can be reviewed during a hold; your own next PR still cannot start,
  # including when it is tucked in beside a review checkout.
  hold() { # hold <label> <expected> <command>
    hook stack-gate.sh "$(jq -n --arg d "$FIX" --arg c "$3" '{cwd:$d, tool_input:{command:$c}}')" >/dev/null
    check "$1" "$(decision)" "$2"
  }
  hold "hold -> review checkout allowed"        none $'git fetch origin\ngit worktree add "$PROJECT_ROOT/.project/pr-42" feat/theirs 2>&1 | tail -3'
  hold "hold -> relative review path allowed"   none 'git worktree add .project/pr-42 feat/theirs'
  hold "hold -> other worktree denied"          deny 'git worktree add ../next feat/next'
  hold "hold -> -b before review path denied"   deny 'git worktree add -b next .project/pr-42 develop'
  hold "hold -> -b after review path denied"    deny 'git worktree add .project/pr-42 develop -b next'
  hold "hold -> review path with no ref denied" deny 'git worktree add .project/pr-42'
  hold "hold -> chained gh pr create denied"    deny 'git worktree add .project/pr-42 feat/theirs && gh pr create -t x'
  hold "hold -> substituted create denied"      deny 'git worktree add .project/pr-42 "$(gh pr create -t x)"'
  # Releasing the hold is where a review round is unambiguously over, so it is where
  # "did this teach us anything" is asked. Nothing recorded -> refuse, with an explicit
  # escape hatch rather than a silent pass.
  rc=0; ( cd "$FIX" && CLAUDE_PLUGIN_ROOT="$TLVROOT" TLV_LESSONS_DIR="$TMPL" "$RUN" stack next >/dev/null 2>&1 ) || rc=$?
  check "empty round refuses to release"  "$rc" "1"
  rg stack next --nothing-learned
  hook stack-gate.sh "{\"cwd\":\"$FIX\",\"tool_input\":{\"command\":\"gh pr create -t x\"}}" >/dev/null
  check "released -> next PR allowed"     "$(decision)" "none"

  # ...and a round that did record something releases without the flag.
  rg stack pushed "https://x/pull/2"
  mkdir -p "$TMPL" && sleep 1 && printf -- '---\nslug: x\nstatus: draft\n---\n' > "$TMPL/x.md"
  rc=0; ( cd "$FIX" && CLAUDE_PLUGIN_ROOT="$TLVROOT" TLV_LESSONS_DIR="$TMPL" "$RUN" stack next >/dev/null 2>&1 ) || rc=$?
  check "round with a lesson releases"    "$rc" "0"
else
  ok "stack hold (tlv plugin not alongside; skipped)"
fi

# ------------------------------------------------------------------- skill map
# Devcontainers move the plugin cache with CLAUDE_CONFIG_DIR. Looking only under $HOME
# reported every installed skill as missing there.
echo
echo "skill map"
SM="$(dirname "$CLAUDE_PLUGIN_ROOT")/tlv/scripts/skill-map.sh"
if [ -f "$SM" ]; then
  SMT="$(mktemp -d)"; mkdir -p "$SMT/tlv/config" "$SMT/home" "$SMT/cfg/plugins/cache/mkt/ext/1.0.0/skills/here"
  touch "$SMT/cfg/plugins/cache/mkt/ext/1.0.0/skills/here/SKILL.md"
  sm() { ( cd "$FIX" && HOME="$SMT/home" CLAUDE_CONFIG_DIR="${CFG-$SMT/cfg}" CLAUDE_PLUGIN_ROOT="$SMT/tlv" bash "$SM" "$@" ) 2>&1; }
  has() { printf '%s' "$2" | grep -qF -- "$3" && ok "$1" || no "$1" "got: $2"; }

  echo '{"phases":{"p":{"plugin":["ext:here"],"optionalPlugin":["ext:gone"]}}}' > "$SMT/tlv/config/skill-map.json"
  has "finds plugins under CLAUDE_CONFIG_DIR"  "$(sm check)"   "All mapped skills and agents resolve."
  has "absent optional skill is stated"        "$(sm check)"   "optional, not installed: /ext:gone"
  has "phase says to skip an absent optional"  "$(sm phase p)" "optional   /ext:gone (not installed, skip it)"
  echo '{"phases":{"p":{"plugin":["ext:gone"],"optionalPlugin":["ext:here"]}}}' > "$SMT/tlv/config/skill-map.json"
  has "absent required skill still counts"     "$(sm check)"   "1 unresolved reference(s)"
  has "installed optional skill is offered"    "$(sm phase p)" "plugin     /ext:here"
  echo '{"optionalNotes":{"ext:here":"only this far"},"phases":{"p":{"optionalPlugin":["ext:here"]}}}' > "$SMT/tlv/config/skill-map.json"
  has "optional skill comes with its limits"   "$(sm phase p)" "note     only this far"
  mkdir -p "$SMT/home/.claude"; mv "$SMT/cfg/plugins" "$SMT/home/.claude/plugins"
  has "falls back to HOME when it is unset"    "$(CFG='' sm phase p)" "plugin     /ext:here"
  rm -rf "$SMT"
else
  ok "skill map (tlv plugin not alongside; skipped)"
fi

# ------------------------------------------------------------------- installed layout
# The install cache puts a version directory between plugin and scripts. Paths written for
# a checkout pass every test here and then point at nothing once installed, so this section
# runs the plugins from a copy laid out the way the cache lays them out.
echo
echo "installed layout"
PLUGINS="$(dirname "$CLAUDE_PLUGIN_ROOT")"
if [ -f "$PLUGINS/tlv/scripts/sibling.sh" ] && [ -d "$PLUGINS/talview-learn" ]; then
  INST="$(mktemp -d)"; C="$INST/cache/talview"
  mkdir -p "$C/tlv" "$C/talview-learn"
  cp -R "$PLUGINS/tlv" "$C/tlv/0.10.0"
  cp -R "$PLUGINS/talview-learn" "$C/talview-learn/0.9.0"; cp -R "$PLUGINS/talview-learn" "$C/talview-learn/0.10.0"
  sib() { CLAUDE_PLUGIN_ROOT="$1" bash "$PLUGINS/tlv/scripts/sibling.sh" "$2" 2>/dev/null; }

  check "checkout: finds the sibling plugin"     "$(sib "$PLUGINS/tlv" talview-learn)" "$PLUGINS/talview-learn/scripts"
  check "installed: finds the highest version"   "$(sib "$C/tlv/0.10.0" talview-learn)" "$C/talview-learn/0.10.0/scripts"
  rc=0; sib "$C/tlv/0.10.0" talview-gone >/dev/null || rc=$?
  check "absent plugin fails instead of guessing" "$rc" "1"

  git -C "$FIX" checkout -qb feat/installed
  ( cd "$FIX" && CLAUDE_PLUGIN_ROOT="$C/tlv/0.10.0" TLV_LESSONS_DIR="$INST/state/lessons" TLV_STATE_ROOT="$INST/state" \
      bash "$C/tlv/0.10.0/scripts/run.sh" start T-7 feature >/dev/null 2>&1 ) || true
  jq -e '.journalEntry // empty' "$RUNS/feat-installed.json" >/dev/null 2>&1 \
    && ok "installed: starting a run seeds the journal" || no "installed: starting a run seeds the journal" "no journalEntry in run state"

  bad="$(grep -rnE 'dirname "\$\{?CLAUDE_PLUGIN_ROOT\}?"\)"?/(\.\./)?talview-' "$PLUGINS"/*/skills "$PLUGINS"/*/scripts || true)"
  [ -z "$bad" ] && ok "no checkout-only plugin paths" || no "no checkout-only plugin paths" "$bad"
  rm -rf "$INST"
else
  ok "installed layout (tlv or talview-learn not alongside; skipped)"
fi

# ------------------------------------------------------------------- ponytail opt-in
# A third-party plugin that is on everywhere by default. It must never arrive unasked, and
# must be off before it is installed.
echo
echo "ponytail opt-in"
BOOT="$(cd "$CLAUDE_PLUGIN_ROOT/../.." && pwd)/bootstrap.sh"
if [ -f "$BOOT" ]; then
  B="$(mktemp -d)"; mkdir -p "$B/bin" "$B/cfg"
  cat > "$B/bin/claude" <<'SH'
#!/usr/bin/env bash
echo "$* mode=$(jq -r '.env.PONYTAIL_DEFAULT_MODE // "unset"' "$CLAUDE_CONFIG_DIR/settings.json" 2>/dev/null)" >> "$CLAUDE_CONFIG_DIR/calls"
[ "$*" = "plugin list" ] && cat "$CLAUDE_CONFIG_DIR/installed" 2>/dev/null
exit 0
SH
  chmod +x "$B/bin/claude"
  boot() { : > "$B/cfg/calls"; HOME="$B" CLAUDE_CONFIG_DIR="$B/cfg" PATH="$B/bin:$PATH" bash "$BOOT" "$@" >/dev/null 2>&1; }
  calls() { grep -c "$1" "$B/cfg/calls"; }
  S="$B/cfg/settings.json"

  boot
  check "plain bootstrap never mentions it"     "$(calls ponytail)" "0"
  echo '{"model":"x","env":{"A":"1"}}' > "$S"; boot --with-ponytail
  check "off before it is installed"            "$(calls 'install ponytail@ponytail --config ledger=false mode=off')" "1"
  check "other settings survive"                "$(jq -c '[.model,.env.A]' "$S")" '["x","1"]'
  echo '{"env":{"PONYTAIL_DEFAULT_MODE":"lite"}}' > "$S"; boot --with-ponytail
  check "a mode already chosen is kept"         "$(jq -r .env.PONYTAIL_DEFAULT_MODE "$S")" "lite"
  echo '{broken' > "$S"; boot --with-ponytail
  check "invalid settings are left untouched"   "$(cat "$S")" "{broken"
  check "...and it is not installed"            "$(calls 'install ponytail')" "0"
  echo '{}' > "$S"; echo 'ponytail@ponytail' > "$B/cfg/installed"; boot --with-ponytail
  check "already installed: settings not touched" "$(cat "$S")" "{}"

  doc() { ( cd "$FIX" && unset PONYTAIL_DEFAULT_MODE XDG_CONFIG_HOME; HOME="$B" CLAUDE_CONFIG_DIR="$B/cfg" PATH="$B/bin:$PATH" bash "$CLAUDE_PLUGIN_ROOT/scripts/doctor.sh" 2>/dev/null ) | grep ponytail || true; }
  case "$(doc)" in *"on in every session (full)"*) ok "doctor flags it when left on" ;; *) no "doctor flags it when left on" "got: $(doc)" ;; esac
  echo '{"env":{"PONYTAIL_DEFAULT_MODE":"off"}}' > "$S"
  case "$(doc)" in *"off by default"*) ok "doctor accepts it when off" ;; *) no "doctor accepts it when off" "got: $(doc)" ;; esac
  rm "$B/cfg/installed"
  case "$(doc)" in *"not installed"*) ok "doctor does not treat absence as a gap" ;; *) no "doctor does not treat absence as a gap" "got: $(doc)" ;; esac
  rm -rf "$B"
else
  ok "ponytail opt-in (bootstrap.sh not alongside; skipped)"
fi

# ------------------------------------------------------------- portable mtime
# These scripts run on macOS laptops and Linux CI. `stat -f %m FILE` on GNU prints
# filesystem info to STDOUT and exits non-zero, so a `-f`-first fallback chain appends
# the epoch to that text and every numeric comparison then fails — silently, which is
# why it survived until CI. A shim pins the ordering on both platforms.
echo
echo "portable mtime"
SHIM="$(mktemp -d)"; mkdir -p "$SHIM/bin"
cat > "$SHIM/bin/stat" <<'SH'
#!/usr/bin/env bash
# absolute path, not `command stat`: the shim is first on PATH and would re-enter itself
if [ "$1" = "-c" ]; then /usr/bin/stat -c "$2" "$3" 2>/dev/null || /usr/bin/stat -f "${2/\%Y/%m}" "$3"; exit 0; fi
if [ "$1" = "-f" ]; then
  echo "  File: "$3""; echo "    ID: 0 Namelen: 255 Type: ext2/ext3"
  echo "stat: cannot read file system information for '$2'" >&2; exit 1
fi
exit 1
SH
chmod +x "$SHIM/bin/stat"; touch "$SHIM/probe"
MT="$(PATH="$SHIM/bin:$PATH" bash -c "stat -c %Y '$SHIM/probe' 2>/dev/null || stat -f %m '$SHIM/probe' 2>/dev/null || echo 0")"
if [ "$MT" -gt 0 ] 2>/dev/null; then ok "mtime chain yields one integer under GNU-style stat"; else no "mtime chain yields one integer under GNU-style stat" "got '$MT'"; fi
if grep -q 'stat -f %m .* || stat -c %Y' "$CLAUDE_PLUGIN_ROOT/scripts/pre-push-gate.sh" "$CLAUDE_PLUGIN_ROOT/scripts/evidence.sh" 2>/dev/null; then
  no "no -f-first stat chains remain" "a -f-first fallback is back in core"
else ok "no -f-first stat chains remain"; fi
rm -rf "$SHIM"

echo
echo "$pass passed, $fail failed"
[ "$fail" -eq 0 ]
