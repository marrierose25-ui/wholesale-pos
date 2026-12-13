# Task specs

One file per task: `TASK-XX-slug.md`, written by the architect, implemented by
the implementation agent. Start from `TEMPLATE.md`.

## The loop

1. Architect writes `TASK-XX-slug.md` and states the task id.
2. Implementation agent is told: `implement TASK-XX`.
3. The agent loads `.workbuddy-ai/skills/implementation-agent/SKILL.md`, reads
   the spec, writes the red test, shows it failing, implements the smallest
   change, runs the full verification list, and reports in the fixed format.
4. The owner reviews and commits that task's changes. Nothing is committed by
   the agent.
5. Questions the spec leaves open come back to the architect. The agent stops
   rather than choosing.

## Rules that live in the skill, not here

Production lockdown (Supabase `trcthxyyuapwavzeisvm`), red-test-first, minimal
diff, no git operations, local-only verification, and the report format are all
in the skill so they load for implementation work and stay out of the way for
ordinary questions about the codebase.

## Status

Tracked in `docs/PROGRESS.md` (phase level) and
`docs/architecture/verification-history.md` (evidence per change). A task is not
done until its evidence line is in `verification-history.md`.

The credit/multi-unit remediation (Phases 0–9) is complete; its finished task
specs and phase reports were removed on 2026-12-13 (git history keeps them).
The evidence stays in `verification-history.md`.
