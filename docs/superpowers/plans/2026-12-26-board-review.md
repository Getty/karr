# Board review implementation plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Resolve k385, k388 and k390–k400 as one tested batch.

**Architecture:** Keep the existing ref layout and CLI. Enforce invariants at reconciliation, publication, preflight, selection and dispatch, rather than repairing damage after the fact.

**Tech Stack:** Perl, Moo, Git::Native, the existing Git CLI fallback and test helpers.

**Spec:** [Board review fixes](../specs/2026-12-26-board-review-design.md) and each named card's acceptance cases.

## Global constraints

Use the repo's domain workers and test writer, serializing edits to shared files. Red before green. Disposable clones only, TestSandbox and explicit `--dir` for scratch commands. No new dependencies. Only targeted tests per task, one final recursive run, no per-task commits. Serialize board writes.

## Review focus

- Two claimants with coincident timestamps must not both run a step (task 1).
- A tick with only a parked but configured board must learn an enable without requiring another active board (task 2).
- A repeated pull before a successful push must not duplicate a shared log prefix (task 3).
- Several invalid files alongside a valid edit must leave both local and remote refs unchanged (task 4).
- A selector matching nothing must not change claims or activity (task 5).

### Task 1: Guard hub writes (k390)

- [ ] In `t/390-foundation-guarded-push.t` reproduce both stale pushes with two clones and a local bare remote. Check bare answer and step OIDs and `is(scalar @runs, 1)`. Exercise competing writes, creation, deletion and fresh force. Run `prove -l t/390*.t` and confirm failure.
- [ ] In `lib/App/karr/Git.pm`, use the existing guarded transport for `push_foundation($remote)` with the fleet mirror and tombstones. Keep its boolean result, stale details and accepted-ref accounting for both transports. In `Foundation.pm` and `Foundation/Executor.pm` enforce publication before action, including races on equal-looking claims. Verify implicit writes and explicit `Cmd/Sync.pm` calls.
- [ ] Run `prove -l t/390*.t t/202-*.t` and check both paths, including native failure accounting.

### Task 2: Require fresh boards (k391, k393)

- [ ] Extend `t/168-foundation-sync-pull-isolation.t` and add `t/393-foundation-enable.t` and targeted chain coverage. Check zero side effects after false/throw, one healthy run, retry after recovery, and disabled-only/mixed fleets in serial and concurrent modes. Confirm failures with `prove -l` on those files.
- [ ] In `lib/App/karr/Foundation.pm` distinguish deliberate no-ops from failure in `_sync_pull($repo)` and check its result in `_process_repo` and `Foundation/Executor.pm::_pull_board`. Refresh configured parked boards before the overview decision, respecting dry-run, status and disable. Document the policy in `docs/foundation.md`.
- [ ] Repeat focused tests and check local-only and read-only controls.

### Task 3: Preserve append-only log conflicts (k385)

- [ ] In `t/385-log-merge.t` assert both offline and online edits and exactly two common creates after repeated reconciliation. Include rotation, same-second actors, malformed input and a non-append rewrite. Reproduce the parked append with `prove -l t/385*.t`.
- [ ] After task 1's Git edits, extend `lib/App/karr/Git.pm::_reconcile_with_mirror` for proven log appends only. Use the existing `ActivityLog.pm` format. Keep the mirror at the remote value until publication. Fall back to parking on ambiguity.
- [ ] Repeat `prove -l t/385*.t` and related log/conflict tests.

### Task 4: Reject ambiguous imports (k388, k392)

- [ ] In `t/392-import-ids.t` compare exact before/after OIDs, markers and diagnostics for invalid, duplicate and mixed edits, then correct the view. Confirm failure with `prove -l t/392*.t`.
- [ ] In `lib/App/karr/BoardStore.pm::serialize_from($board_dir)` validate every id and group filenames by id before writing config or cards. Report all offenders. Leave valid import semantics intact.
- [ ] Run `prove -l t/392*.t t/82-*.t t/102-*.t t/103-*.t`.

### Task 5: Respect CLI input (k394, k395)

- [ ] Reproduce wrong-card selection and wrong checkout basename in `t/153-falsy-option-values.t` and `t/46-global-dir-option.t`. Check JSON, text, stored claims, activity, alias and relative paths. Confirm red with `prove -l` on both files.
- [ ] In `lib/App/karr/Cmd/{List,Pick}.pm` distinguish present string values from absent filters. Pass the selected directory to `agent_name` in `Cmd/AgentName.pm`. Keep defaults unchanged.
- [ ] Repeat both tests plus `t/05-agent-name.t` and `t/281-remembered-claim.t`.

### Task 6: Reproducible tests (k396, k397)

- [ ] Confirm failures with inherited `NO_COLOR=1` in `t/282-no-color-flag.t` and an absent listener in `t/345-native-error-no-trace.t`.
- [ ] Localize the baseline environment and guard both URL fixtures before interpolation. Rerun with and without prerequisites. Verify real HTTP 500 and ANSI controls are still asserted when available.

### Task 7: Correct instructions (k398–k400)

- [ ] Check the two skill roots before edits. Correct `kanban-issues-karr-coordination/SKILL.md`, `references/{cards,queries}.md` in both roots, `.claude/skills/karr-core/SKILL.md` and `CLAUDE.md` against the code and ADRs.
- [ ] Check scratch claims, raw payload extraction, independent and linked copies, and negative parity controls. Run `prove -l` for t/62, t/136, t/281, t/373, t/321, t/103 and t/172.

### Task 8: Combined gate

- [ ] Prepare user-visible `Changes` entries and review the complete diff including new files. Verify distribution contents with `dzil build`.
- [ ] Run `prove -lr t/` once on the final candidate; report failures, skips and TODOs. Leave any failed work open. Only the release manager may commit authorized work and close committed cards.
