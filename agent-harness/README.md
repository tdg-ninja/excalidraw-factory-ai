# Autonomous issue → PR harness

A self-contained harness that turns a GitHub issue into a **verified,
ready-for-review pull request** with no human in the loop until review.

The coding intelligence is Factory's headless agent (`droid exec`); everything
around it is deterministic orchestration so each run is reproducible and every
PR is backed by green checks.

## Pipeline

```
issue #N ─▶ preflight ─▶ fetch ─▶ branch ─▶ implement ─▶ verify ─▶ deliver ─▶ PR
                                            (droid exec)  (loop)   (commit+push)
```

| Step | What it does |
|------|--------------|
| **preflight** | Verifies `git`/`gh`/`node`/`yarn`/`droid`, gh auth, and a clean tree; resolves the base branch and the repo the issue lives in. |
| **fetch** | Pulls the issue title, body, and comments via `gh issue view`. |
| **branch** | Creates `fix/issue-<n>-<slug>` off the base branch. |
| **implement** | Hands a structured prompt (issue + repo conventions + constraints) to `droid exec --auto high`. |
| **verify** | Runs `yarn test:typecheck`, ESLint on changed files, and the full `vitest` suite. On failure the output is fed back to the agent and step 4/5 retries (bounded by `--max-attempts`). |
| **deliver** | Commits, pushes, and opens a PR that `Closes #N`. |

Delivery is gated: a PR is only opened after typecheck, lint, and the full test
suite pass.

## Usage

```bash
# Full autonomous run (agent implements the fix):
agent-harness/issue-to-pr.sh --issue 9281 --issue-repo excalidraw/excalidraw

# Verify + deliver a fix that already exists in the working tree:
agent-harness/issue-to-pr.sh --issue 9281 --issue-repo excalidraw/excalidraw --skip-agent

# Inspect the plan without mutating anything:
agent-harness/issue-to-pr.sh --issue 9281 --dry-run
```

### Options

| Flag | Default | Meaning |
|------|---------|---------|
| `--issue <n>` | — | Issue number (required) |
| `--issue-repo <o/r>` | origin's upstream, else origin | Repo the issue lives in |
| `--base <branch>` | repo default branch | PR base branch |
| `--branch <name>` | `fix/issue-<n>-<slug>` | Working branch name |
| `--max-attempts <n>` | `3` | Implement→verify retries |
| `--model <id>` | droid default | Model for `droid exec` |
| `--skip-agent` | off | Skip implementation; verify + deliver the current tree |
| `--no-pr` | off | Do everything except opening the PR |
| `--dry-run` | off | Print the plan and exit |

## Requirements

- `git`, `gh` (authenticated with `repo` + `workflow` scopes), `node`, `yarn`
- `droid` CLI on `PATH` (unless `--skip-agent`)

## Demonstration: issue #9281

Issue [#9281](https://github.com/excalidraw/excalidraw/issues/9281) — *"CTRL+S
opens browser 'save as html webpage' if a text field is selected instead of
saving as .excalidraw."*

Root cause: in `packages/excalidraw/components/App.tsx`, the `onKeyDown` handler
bails out early whenever the event target is a writable element (text editing),
returning **before** the action manager can handle the save shortcut and call
`preventDefault()`. The browser's native "save page" dialog fires instead.

Fix: add an exception to the writable-element bail-out so `Ctrl/Cmd+S` passes
through to the action manager while editing text. A regression test in
`packages/excalidraw/tests/shortcuts.test.tsx` asserts the shortcut is
intercepted (default prevented) and the scene is saved.

The harness produced this fix end-to-end: branch → verified checks → PR.
