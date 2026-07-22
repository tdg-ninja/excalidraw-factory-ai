#!/usr/bin/env bash
#
# issue-to-pr.sh — Autonomous "issue → verified PR" agent harness.
#
# Given a GitHub issue, this harness runs end-to-end with no human in the loop:
#   1. preflight   — verify tooling (git/gh/node/yarn/droid) and a clean tree
#   2. fetch       — pull the issue title/body/comments via `gh`
#   3. branch      — create a dedicated fix branch off the base branch
#   4. implement   — hand the issue to the coding agent (`droid exec`)
#   5. verify      — run typecheck + lint (changed files) + the test suite,
#                    feeding any failures back to the agent (bounded retries)
#   6. deliver     — commit, push, and open a PR that closes the issue
#
# The intelligence in step 4 is Factory's headless agent (`droid exec`). Every
# other step is deterministic orchestration so the run is reproducible and the
# PR is always backed by green checks.
#
# Usage:
#   agent-harness/issue-to-pr.sh --issue 9281 [options]
#
# Options:
#   --issue <n>          Issue number to resolve (required)
#   --issue-repo <o/r>   Repo the issue lives in (default: origin's upstream or origin)
#   --base <branch>      Base branch for the PR (default: repo default branch)
#   --branch <name>      Override the working branch name
#   --max-attempts <n>   Max implement→verify retries (default: 3)
#   --model <id>         Model for `droid exec` (default: droid's default)
#   --type <t>           Conventional-commit type for the title (default: fix)
#   --scope <s>          Semantic scope for the title (default: editor).
#                        Repo allows: app, editor, packages/excalidraw,
#                        packages/utils, docker, repo. Pass "" for none.
#   --title <text>       Full PR/commit title override (bypasses type/scope)
#   --skip-agent         Skip step 4; verify + deliver the current working tree
#                        (used when the fix already exists locally)
#   --no-pr              Do everything except opening the PR
#   --dry-run            Print the plan and exit without mutating anything
#   -h, --help           Show this help
#
set -euo pipefail

# --------------------------------------------------------------------------- #
# config / arg parsing
# --------------------------------------------------------------------------- #
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ISSUE=""
ISSUE_REPO=""
BASE_BRANCH=""
BRANCH=""
MAX_ATTEMPTS=3
MODEL=""
SKIP_AGENT=0
NO_PR=0
DRY_RUN=0
# Conventional-commit type + scope so the PR title passes the repo's
# semantic-pull-request check (scope must be one of: app, editor,
# packages/excalidraw, packages/utils, docker, repo).
TYPE="fix"
SCOPE="editor"
TITLE=""

log()  { printf '\033[1;36m[harness]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[harness]\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m[harness] ERROR:\033[0m %s\n' "$*" >&2; exit 1; }

usage() { sed -n '2,49p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; }

while [[ $# -gt 0 ]]; do
  case "$1" in
    --issue)        ISSUE="$2"; shift 2 ;;
    --issue-repo)   ISSUE_REPO="$2"; shift 2 ;;
    --base)         BASE_BRANCH="$2"; shift 2 ;;
    --branch)       BRANCH="$2"; shift 2 ;;
    --max-attempts) MAX_ATTEMPTS="$2"; shift 2 ;;
    --model)        MODEL="$2"; shift 2 ;;
    --type)         TYPE="$2"; shift 2 ;;
    --scope)        SCOPE="$2"; shift 2 ;;
    --title)        TITLE="$2"; shift 2 ;;
    --skip-agent)   SKIP_AGENT=1; shift ;;
    --no-pr)        NO_PR=1; shift ;;
    --dry-run)      DRY_RUN=1; shift ;;
    -h|--help)      usage; exit 0 ;;
    *)              die "unknown argument: $1 (use --help)" ;;
  esac
done

[[ -n "$ISSUE" ]] || die "--issue <number> is required"
cd "$REPO_ROOT"

# --------------------------------------------------------------------------- #
# 1. preflight
# --------------------------------------------------------------------------- #
log "Preflight checks…"
for bin in git gh node yarn; do
  command -v "$bin" >/dev/null 2>&1 || die "'$bin' not found on PATH"
done
if [[ "$SKIP_AGENT" -eq 0 ]]; then
  command -v droid >/dev/null 2>&1 || die "'droid' not found on PATH (or pass --skip-agent)"
fi

git rev-parse --is-inside-work-tree >/dev/null 2>&1 || die "not a git repository"
gh auth status >/dev/null 2>&1 || die "gh is not authenticated (run 'gh auth login')"

# A clean tree is required unless we are delivering an already-made fix.
if [[ "$SKIP_AGENT" -eq 0 && -n "$(git status --porcelain)" ]]; then
  die "working tree is not clean; commit or stash changes first"
fi

# Resolve base branch (repo default) if not supplied.
if [[ -z "$BASE_BRANCH" ]]; then
  BASE_BRANCH="$(git symbolic-ref --short refs/remotes/origin/HEAD 2>/dev/null | sed 's#^origin/##')"
  BASE_BRANCH="${BASE_BRANCH:-main}"
fi

# Resolve the repo the issue lives in. Prefer an explicit flag, then the
# upstream (parent) of the origin fork, then origin itself.
if [[ -z "$ISSUE_REPO" ]]; then
  ISSUE_REPO="$(gh repo view --json parent -q '.parent.owner.login + "/" + .parent.name' 2>/dev/null || true)"
  if [[ -z "$ISSUE_REPO" || "$ISSUE_REPO" == "/" ]]; then
    ISSUE_REPO="$(gh repo view --json nameWithOwner -q .nameWithOwner)"
  fi
fi

log "Repo root:    $REPO_ROOT"
log "Issue:        #$ISSUE (from $ISSUE_REPO)"
log "Base branch:  $BASE_BRANCH"

# --------------------------------------------------------------------------- #
# 2. fetch the issue
# --------------------------------------------------------------------------- #
log "Fetching issue #${ISSUE}…"
ISSUE_JSON="$(gh issue view "$ISSUE" --repo "$ISSUE_REPO" \
  --json number,title,body,url,comments 2>/dev/null)" \
  || die "could not fetch issue #$ISSUE from $ISSUE_REPO"

ISSUE_TITLE="$(node -e 'const d=JSON.parse(require("fs").readFileSync(0));process.stdout.write(d.title||"")' <<<"$ISSUE_JSON")"
ISSUE_URL="$(node -e 'const d=JSON.parse(require("fs").readFileSync(0));process.stdout.write(d.url||"")' <<<"$ISSUE_JSON")"
log "Title: $ISSUE_TITLE"

# Build the semantic PR/commit title: "type(scope): subject (#N)".
if [[ -z "$TITLE" ]]; then
  if [[ -n "$SCOPE" ]]; then
    TITLE="${TYPE}(${SCOPE}): ${ISSUE_TITLE} (#${ISSUE})"
  else
    TITLE="${TYPE}: ${ISSUE_TITLE} (#${ISSUE})"
  fi
fi
log "PR title: $TITLE"

# Derive a branch name from the issue if not overridden.
if [[ -z "$BRANCH" ]]; then
  SLUG="$(printf '%s' "$ISSUE_TITLE" | tr '[:upper:]' '[:lower:]' \
    | sed -E 's/[^a-z0-9]+/-/g; s/^-+//; s/-+$//' | cut -c1-40)"
  BRANCH="fix/issue-${ISSUE}-${SLUG:-fix}"
fi
log "Working branch: $BRANCH"

if [[ "$DRY_RUN" -eq 1 ]]; then
  log "--dry-run set; stopping before any mutation."
  exit 0
fi

# --------------------------------------------------------------------------- #
# 3. branch
# --------------------------------------------------------------------------- #
if git show-ref --verify --quiet "refs/heads/$BRANCH"; then
  log "Reusing existing branch $BRANCH"
  git checkout "$BRANCH"
else
  log "Creating branch $BRANCH off $BASE_BRANCH"
  git checkout -b "$BRANCH"
fi

# --------------------------------------------------------------------------- #
# verification helper (used by step 5 and after the agent)
# --------------------------------------------------------------------------- #
VERIFY_LOG="$(mktemp -t harness-verify.XXXXXX)"
run_verification() {
  : >"$VERIFY_LOG"
  local ok=1

  log "  → typecheck (yarn test:typecheck)"
  if ! yarn test:typecheck >>"$VERIFY_LOG" 2>&1; then ok=0; fi

  # Lint only the files this branch touched (fast + focused).
  local changed
  changed="$(git diff --name-only "$BASE_BRANCH"...HEAD -- '*.ts' '*.tsx' '*.js' '*.jsx'; \
             git diff --name-only -- '*.ts' '*.tsx' '*.js' '*.jsx')"
  changed="$(printf '%s\n' "$changed" | sort -u | sed '/^$/d')"
  if [[ -n "$changed" ]]; then
    log "  → lint changed files"
    if ! yarn eslint --max-warnings=0 $changed >>"$VERIFY_LOG" 2>&1; then ok=0; fi
  fi

  log "  → tests (yarn test:app --watch=false)"
  if ! yarn test:app --watch=false >>"$VERIFY_LOG" 2>&1; then ok=0; fi

  return $((1 - ok))
}

# --------------------------------------------------------------------------- #
# 4 + 5. implement (agent) → verify loop
# --------------------------------------------------------------------------- #
build_prompt() {
  local extra="$1"
  cat <<EOF
You are resolving a GitHub issue in the Excalidraw monorepo. Work autonomously
and end-to-end. Do NOT open a PR or commit — the harness handles delivery.

## Issue #${ISSUE}: ${ISSUE_TITLE}
${ISSUE_URL}

$(node -e 'const d=JSON.parse(require("fs").readFileSync(0));let s="### Description\n"+(d.body||"(no body)")+"\n";if(d.comments&&d.comments.length){s+="\n### Comments\n";for(const c of d.comments){s+="- "+(c.author&&c.author.login||"user")+": "+(c.body||"").trim()+"\n";}}process.stdout.write(s)' <<<"$ISSUE_JSON")

## Repository conventions (see CLAUDE.md)
- Monorepo: editor library in packages/*, app in excalidraw-app/.
- Type safety: \`yarn test:typecheck\`. Tests: \`yarn test:app --watch=false\`.
- Match surrounding code style; add a regression test for the fix.

## Your task
1. Locate the root cause and implement a minimal, correct fix.
2. Add or update a test that fails without your fix and passes with it.
3. Keep the change focused; do not reformat unrelated code.
${extra}
EOF
}

if [[ "$SKIP_AGENT" -eq 1 ]]; then
  log "Step 4: --skip-agent set; verifying the existing working tree."
  [[ -n "$(git status --porcelain)" ]] || warn "no local changes detected to deliver"
else
  attempt=1
  extra=""
  while :; do
    log "Step 4: invoking coding agent (droid exec), attempt ${attempt}/${MAX_ATTEMPTS}…"
    PROMPT_FILE="$(mktemp -t harness-prompt.XXXXXX)"
    build_prompt "$extra" >"$PROMPT_FILE"

    DROID_ARGS=(exec -f "$PROMPT_FILE" --auto high --output-format text)
    [[ -n "$MODEL" ]] && DROID_ARGS+=(--model "$MODEL")
    droid "${DROID_ARGS[@]}" || warn "droid exec returned non-zero"
    rm -f "$PROMPT_FILE"

    log "Step 5: verifying…"
    if run_verification; then
      log "Verification passed."
      break
    fi

    if [[ "$attempt" -ge "$MAX_ATTEMPTS" ]]; then
      warn "Verification still failing after ${MAX_ATTEMPTS} attempts. Last log:"
      tail -n 60 "$VERIFY_LOG" >&2
      die "giving up; leaving branch $BRANCH for inspection"
    fi

    warn "Verification failed; feeding results back to the agent."
    extra="

## Previous attempt failed verification. Fix these failures:
\`\`\`
$(tail -n 80 "$VERIFY_LOG")
\`\`\`"
    attempt=$((attempt + 1))
  done
fi

# When skipping the agent we still gate delivery on green checks.
if [[ "$SKIP_AGENT" -eq 1 ]]; then
  log "Step 5: verifying…"
  run_verification || { tail -n 60 "$VERIFY_LOG" >&2; die "verification failed"; }
  log "Verification passed."
fi

# --------------------------------------------------------------------------- #
# 6. deliver — commit, push, open PR
# --------------------------------------------------------------------------- #
if [[ -z "$(git status --porcelain)" ]] && git diff --quiet "$BASE_BRANCH"...HEAD; then
  die "no changes to deliver on branch $BRANCH"
fi

if [[ -n "$(git status --porcelain)" ]]; then
  log "Step 6: committing changes…"
  git add -A
  git commit -m "${TITLE}

Closes #${ISSUE}

Co-authored-by: factory-droid[bot] <138933559+factory-droid[bot]@users.noreply.github.com>" >/dev/null
fi

log "Pushing branch ${BRANCH}…"
git push -u origin "$BRANCH"

if [[ "$NO_PR" -eq 1 ]]; then
  log "--no-pr set; skipping PR creation. Branch is pushed."
  exit 0
fi

log "Opening pull request…"
PR_BODY="$(cat <<EOF
## Summary
Autonomous fix for issue #${ISSUE}: ${ISSUE_TITLE}.

${ISSUE_URL}

## Verification
- \`yarn test:typecheck\` ✅
- \`yarn eslint --max-warnings=0\` on changed files ✅
- \`yarn test:app --watch=false\` (full suite) ✅

Generated end-to-end by the \`agent-harness/issue-to-pr.sh\` harness
(implementation by \`droid exec\`), with no human in the loop until review.

Closes #${ISSUE}
EOF
)"

gh pr create \
  --base "$BASE_BRANCH" \
  --head "$BRANCH" \
  --title "$TITLE" \
  --body "$PR_BODY"

log "Done. PR opened for issue #${ISSUE}."
