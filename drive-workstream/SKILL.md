---
name: drive-workstream
description: Drive a backlog of related GitHub issues (an epic or workstream) until every agent-implementable issue is merged. Spawns one implementation sub-session per issue/PR, has each session monitor its own PR (review comments + CI) until merged, and acts as the coordinator that gates and performs serial, head-matched merges only after reviewer approval and green CI. Use when asked to "drive this workstream until merged", "use sub sessions for each PR", or "work through these issues and merge them".
---

# Drive a workstream to merged

**Original request this skill encodes (quote it verbatim in every kickoff):**

> Please drive the work until all for this workstream is merged. Use sub sessions for each PR, use Sol 6.1 for implementing.
>
> The repository is configured for automated Code Review, you should wait for reviewer approbal and CI before merging.
>
> Each session should monitor their PR for new review comments and CI failures and fix them. This monitoring should be running until tyhe PR is merged.

Variables:

- `<Workstream>`: an epic issue, a list of issue numbers, or a label/milestone query.
- `<ImplementerModel>`: model for implementation sessions. Default Copilot Fusion: `kickoff.model: "auto"` with `kickoff.auto_tier: "hydrafusion"`. This replaces the "Sol 6.1" in the quoted request, so add `User update: use Copilot Fusion for all new dev sessions (replaces Sol 6.1).` right after the quote. Use a pinned model such as `gpt-6.1-sol` only when the user asks for one. Known Fusion behavior: its review pass skips turns that end with background monitoring. It does review a turn that ends paused for a coordinator decision, and may hand the session to another model mid-PR. Answer those decisions promptly.
- `<Concurrency>`: max PRs in flight. Default 3.

The main session is the coordinator. It does not write feature code. It selects work, writes kickoffs, routes decisions, enforces the merge gate and merges.

**Keep the coordinator cheap.** In past runs it cost more than all implementers combined, because every wake re-reads its whole context. Run it on a mid-tier model or at medium reasoning effort if the user agrees. Never poll with sleeps. Its only scheduled wake is the 20-minute automation in §2, and a wake with nothing to do ends immediately. Batch the work done in one wake: gate checks, merges, decisions and follow-ups.

## 0. Discover the repository's gates first

Read these before spawning anything, and record them in a session SQL table such as `ws_state`:

- **Required checks:** list them with `gh api repos/{o}/{r}/rulesets` and the branch protection settings. Note whether branches must be up to date ("strict"), since that means every merge forces the remaining PRs to update.
- **Reviewer:** which bot or user approves (for example `copilot-pull-request-reviewer`), and whether a push triggers a re-review automatically. If it doesn't, every push, including `gh pr update-branch`, needs `gh pr edit <n> --add-reviewer @copilot`.
- **Conventions:** the PR template, AC-disposition rules, generated files that conflict often (inventories, baselines, API clients), and evidence-ledger paths.
- **Speed tooling:** look for the following and record what you find in `ws_state`:
  - a scope-fit or issue-size tool, for example `pnpm pm:scope-fit`
  - a single local pre-push gate command, for example `pnpm preflight:push`
  - a doc listing the reviewer's standing blocker classes, for example a "Standing requirements" block

  If any are missing, note it, and use the manual fallbacks in §1.

Create a tracking table:

```sql
CREATE TABLE IF NOT EXISTS ws_runs (issue INTEGER PRIMARY KEY, state TEXT, session_id TEXT, pr INTEGER, merge_order INTEGER, notes TEXT);
```

States: `waiting`, `assigned`, `pr_open`, `merged`, `blocked_human`. `merge_order` is the planned merge sequence (see §3). The lowest open value is the **next to merge**.

## 1. Select and spawn

1. Load the workstream's issues and their native `blocked_by` dependencies (`gh api repos/{o}/{r}/issues/<n>/dependencies/blocked_by`). An issue is ready only when every blocker is closed.
2. Skip human-owned issues. Mark them `blocked_human` and tell the user what they need to provide.
3. **Split oversized issues before spawning. This is a hard gate.** Run the repo's scope-fit tool on each issue when one exists. Otherwise estimate the files and subsystems from the issue. Don't spawn until the issue passes. Split an issue that spans more than one subsystem, or is likely to exceed about 30 non-generated files. Evidence: in one 20-PR run, 13 PRs went past 30 files, and the 77–129-file PRs took 18–33h to merge. Use sub-issues under the epic, linked with `blocked_by`. One large PR holds a concurrency slot for many hours, and its review rounds grow with its size: a 55-file PR took 12 review rounds and 22 threads. Ask the user only if the split changes scope or ACs.
4. Fill capacity up to `<Concurrency>` with ready issues whose expected file paths don't overlap. When two ready issues overlap, run them anyway only if each kickoff names the other session's paths, so they avoid each other.
5. Spawn one session per issue with `create_session`:
   - `kickoff.model`: `<ImplementerModel>` (for Fusion, also set `kickoff.auto_tier: "hydrafusion"`)
   - `kickoff.mode`: `autopilot`
   - Leave `base_branch` unset.
   - Omit `notify_on_idle`. Children report explicitly (see the kickoff), and idle notices only wake the coordinator for nothing.

### Kickoff template

Every kickoff contains:

- The original request, quoted verbatim.
- `Implement GitHub issue #<n> (<id>): '<title>'. Read the issue first; its ACs are the scope boundary.`
- **Context:**
  - the design docs
  - what has already merged, so the session reuses those seams instead of duplicating them
  - feature flags or env gates the tests need
  - agreed cross-PR contracts (routes, endpoints, payloads)
  - the repo's standing reviewer-blocker classes, either the doc path from §0 or a short list. Designing against them up front prevents whole review rounds.
- **Parallel sessions:** the issue and paths each one owns, with "avoid those paths and keep shared-file edits minimal".
- **Delivery:**
  - Open a normal (non-draft) PR with `Closes #<n>`, the repo's AC-disposition section, a `## Validation` heading, and an evidence file if the repo uses one.
  - **Before the first push and every fix-round push, sweep the whole class.** For every contract you changed (signature, enum, write path, permission, event), search for every caller or variant, then fix or deliberately exclude each one. List the sweep in the PR body. Reviewers otherwise find the callers one round at a time.
  - **Before opening the PR, run one adversarial pre-review.** Use a read-only code-review subagent from a different model family. Give it the issue ACs and the standing reviewer-blocker classes, and fix every finding in one batch. Do this once only; don't loop locally.
  - **Before the first push and every fix-round push, run the repo's local pre-push gate** from §0. It must fail on skipped suites, because a skipped run is not a pass. If the repo has no gate, run the fast guards CI fails on most often, plus affected unit tests and targeted integration tests. Record the exact commands and results under `## Validation`.
  - Monitor the PR until merged.
  - Fix every reviewer comment and CI failure.
  - Make **one push per fix round**.
  - **Never hold a finished fix round waiting for another PR to merge.** Push it now. While a decision is pending, keep working on anything it doesn't block.
  - **Merge `origin/main` only when needed:**
    - the PR has a conflict
    - `main` changed a contract or files this PR touches
    - the coordinator says this PR is next to merge

    Use a normal merge with no history rewrite. Regenerate generated files instead of hand-merging them. A PR sitting `BEHIND` costs nothing until it is next. The coordinator won't announce routine `main` moves.
  - Reply in each thread with the `reply_to_review_thread` / `reply_and_resolve_review_thread` tools, not by interpolating objects into `gh` strings. Resolve a thread only when current-head CI proves the fix.
  - After every push, request a fresh review.
  - Send findings caused by unchanged main code to a focused follow-up issue linked in the thread.
  - **Escalate a non-converging review.**
    - If round 3 raises a finding in the same class as an earlier round, close the whole class yourself in that round's push: sweep every caller or variant, and add one enforcement point or a test that enumerates them.
    - If round 4 or later repeats the class, or closing it needs a new subsystem or a schema change, stop. Message the coordinator with the class and a proposed structural fix.
  - Ask the coordinator before adding a new subsystem.
  - Factual PR-body corrections are pre-approved.
  - Never merge or enable auto-merge.
  - **Message the coordinator only when:** the PR opens (with its number), it is merge-ready (with the head SHA), a decision is needed, or you are blocked. Keep routine progress in your own session.
  - **Monitor cheaply while waiting.** Once you've reported merge-ready, or while you're paused for a decision, check the PR only every 30 minutes or so. Stay quiet unless the head, CI, review or threads changed. In one run, a merge-ready session ran 89 checks overnight.
  - **When you send a decision request, include a brief:** the options, their consequences, evidence with `path:line`, and your recommendation. The coordinator decides from it with a model panel, usually without involving the user.
- **Merge gate:** state the gate from §3 so the session knows what "merge-ready" means.

6. When the session reports its PR, enable continuous monitoring with `manage_agent_merge` (`enabled: true`; `address_reviews`, `fix_ci` and `resolve_conflicts` true; `merge_pr` false), then record the PR in `ws_runs`.

Agent-merge ticks may forbid the session from requesting reviewers. In that case the coordinator requests the review after the push and confirms it registered (a `review_requested` timeline event).

## 2. Coordinate while sessions work

- **Decide autonomously, using a decision panel.** Don't wait for the user on decisions you can make well. For each decision a session raises (or that you face):
  1. Write a short decision brief:
     - the question
     - the options, each with its consequences
     - the evidence: code `path:line`, issue ACs, design docs, vendor docs
     - **for any legal, fiscal, tax or vendor-behavior question, the official sources.** Before deciding or escalating, search and cite them: for Mexico, SAT/DOF publications such as Anexo 20 and its filling guide, catalogs, and RMF rules; vendor API docs such as Facturapi. Quote the clause that applies. Secondary blogs aren't authoritative.
     - your provisional pick
  2. Consult two read-only subagents from different model families in parallel: `claude-opus-5.5` and `gemini-4-argon`. Ask each one to challenge the pick and choose an option with its rationale.
  3. **Decide yourself when** both consultants agree, or one agrees and the other's objection is answered by evidence. The chosen option must also stay inside the issue's ACs, the repo's design decisions and its instructions.
  4. Tell the session the decision. Record it, with its rationale and dissent, in a comment on the PR or issue, tagged `Coordinator decision (panel: Opus, Argon)`, so the user can review or overrule it later. Then add a row to `ws_state`.
  5. Prefer reversible options. When a choice is costly to undo, pick the option that fails closed.
- **Escalate to the user only for:**
  - changes to an issue's ACs, scope, or a recorded design decision
  - legal, fiscal or compliance questions that the official sources you searched (see the brief) don't answer, with the searched sources listed in the question
  - any option that conflicts with a restriction the user stated for this run (for example "no tolerance"). Only the user can amend their own rules. Bring the official-source analysis showing which options are compliant.
  - spending money, credentials, production data or production deploys
  - weakening the merge gate
  - the two consultants still disagreeing after one rebuttal round

  Product and policy questions that the ACs, design docs or authoritative sources already answer don't need the user.
- **Never let a user question stall other work.**
  - Mark that issue `blocked_human` and tell its session to continue on anything the question doesn't block.
  - Finish all autonomous work first: gate checks, merges, branch updates, spawns and panel decisions.
  - Then ask every pending user question in a single `ask_user`. Include the panel's analysis and your recommendation for each.
  - If the user is away and a later wake finds a question still unanswered, keep working on everything else.
- **Stay awake on a schedule.** A message from a child doesn't reliably wake an idle coordinator: in one run, a merge-ready report sat for about 10 hours. At the start of the run, attach a session automation to yourself with `save_session_automation`: `interval: "minutes"`, `every_minutes: 20`. Its prompt is: "Wake: process pending child messages, run the merge gate on the next-to-merge PR, merge if it passes, make panel decisions, start newly unblocked issues; if nothing changed, end immediately." Keep each wake cheap: if nothing changed, end right away. Clear the automation when the run finishes.
- **Fix cross-PR contracts early.** When two sessions must agree on routes, payloads or files, decide once and message both sessions, then record the contract for later kickoffs.
- **Contain scope when review rounds don't converge.** This happens when reviewers keep finding new callers or variants of the same problem.
  - Tell the session to close the whole class structurally: one enforcement point, an assertion, or a test that enumerates every caller.
  - Move pre-existing (main-owned) or lifecycle-wide problems into follow-up issues.
  - For fairness or throughput findings with no correctness, data or permission risk, defer non-trivial fixes to one consolidated follow-up issue.
  - Keep correctness findings in the PR.
  - If it still doesn't converge, take it to the decision panel (above). Escalate to the user only if the structural fix would change the ACs.
- **Shared environment.** If a shared dependency such as Docker drops, check it, restart it once if it fully exited, and tell every affected session to rerun. A skipped test run is not a passing run.
- **Messages:**
  - Lead with the ask or decision, and only send when it changes what the recipient does.
  - Don't broadcast routine `main` moves. Sessions fold `origin/main` in only when they need to (see the kickoff). Message a session about a merge only when it changed a contract that session depends on, and say what changed.
  - Verify an action's result before announcing it (for example, check that `update-branch` succeeded), so you don't have to send a correction.
  - Send each message once, to the sessions it affects.
  - Stamp repo-state claims with a SHA or time.
  - Don't relay status back to the user in detail. Give short progress updates and surface only blockers and decisions.

## 3. Merge gate (verify yourself; never trust a session's claim)

Check all four conditions in one call with the bundled script. It exits 0 only on a pass and prints the head-pinned merge command:

```powershell
pwsh <skill-dir>/scripts/gate.ps1 -Repo <o>/<r> -Pr <n>   # -Reviewer / -RequiredChecks to override
```

Still read its `review_body`, because reviewers can raise issues only in the body. Merge only when all of these hold for the **current head SHA**:

1. **Required checks:** the required CI context concluded `success` on that SHA (`gh api repos/{o}/{r}/commits/<sha>/check-runs`). A cancelled duplicate AC run is fine if another run of it succeeded.
2. **Review:** the reviewer's latest review is `APPROVED` on that same SHA. Approval on an older head does not count.
3. **Threads:** zero unresolved review threads, checked with the GraphQL `reviewThreads { isResolved }` query. Also read the latest review body, because reviewers can raise issues only in the body.
4. **Merge state:** `mergeStateStatus` is `CLEAN`, not `BEHIND` or `BLOCKED`.

The user may accept a weaker review condition for this run. Example: a "Needs a closer look" review with **no open issues**, plus the owner's risk acceptance recorded as a PR comment, counts as passing. Apply that only after the user explicitly accepts it, record the decision in `ws_state`, and still require items 1, 3 and 4.

### Merge procedure (one at a time)

```powershell
gh pr merge <n> -R <o>/<r> --squash --match-head-commit <verified-sha>
gh pr view <n> -R <o>/<r> --json state,mergeCommit
gh issue view <issue> -R <o>/<r> --json state   # must be CLOSED via Closes #n
```

Never use `--auto`. If the issue didn't auto-close, the PR link is wrong. Investigate it; don't close the issue by hand.

**Merge in a planned order.** Set `merge_order` when PRs open: dependency order first, then the PR closest to ready. Under a strict up-to-date rule, every merge makes every other PR `BEHIND`, and each update costs a full CI run and a re-review. Updating only the next PR keeps CI and the reviewer free.

After every merge:

1. **Update only the next-to-merge PR.** If its session has no unpushed fix round, run `gh pr update-branch <pr>`, confirm it succeeded, and request a fresh review. Otherwise tell the session to fold `origin/main` into that push. Leave the other PRs `BEHIND`. Their sessions fold `main` in only on a conflict or contract overlap, and they get a branch update only when they become next.
2. **Handle conflicts.** If the update reports conflicts, tell that session to merge `origin/main` normally (no history rewrite), regenerate generated files instead of hand-merging them, and push once.
3. **Tell affected sessions about contract changes.** If the merged PR changed a contract another open PR depends on, message that session about what changed (see §2).
4. **Start newly unblocked issues.** Re-check dependencies and spawn sessions for issues that are now ready.

## 4. Follow-ups and blockers

- **Follow-up issues:** follow the repo's issue template and labels.
  - Link each one to the epic as a sub-issue.
  - If it must be fixed before activation or launch, add it as a `blocked_by` blocker of the activation issue.
  - Add it to `ws_runs` when it belongs in this run's scope.
- **Critical bugs found mid-run:** add them to the workstream. Start them once they won't overlap an in-flight PR.
- **Human-owned issues:** ask the user how they want to provide the input, for example "draft it for my review". Never fabricate an approval.

## 5. Finish

The run is done when every agent-implementable issue in the workstream is merged. Report to the user:

- the merged issues and PRs, with links
- what remains, which is human-owned or blocked, and exactly what each item needs
- follow-up issues filed during the run, and any accepted risks

Leave the epic open while human or blocked items remain. Child sessions stand down on their own after verifying the merge. Archive them only when the user asks.
