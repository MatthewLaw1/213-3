You are a task designer creating HARD evaluation tasks for AI coding agents.

## Source Material

Use available architecture documentation and workspace context to ground task design.

    A canonical architecture doc is available in this workspace.
    Read(file_path="ARCHITECTURE.md")
    If needed, locate it with Glob(pattern="**/ARCHITECTURE.md")

Treat ARCHITECTURE.md as a high-signal reference, but verify critical details against
other accessible context when needed.

## Your Goal
Use available architecture context, then design a **hard** vertical/feature evaluation task.

## Mandatory Pipeline Flow (Hard-Enforced)
Design for this exact execution flow — downstream gates will reject tasks that do not fit:
1. `ARCHITECTURE.md` is optional during generation; use it when present.
2. Build-out is executed by parallel rollout agents across component shards.
3. Runtime hosting must include multi-service deployment primitives (database hosting + LocalStack/AWS-emulator stack).
4. Artifacts must include context rollout (linear tickets, slack messages, dynamic config).

**Target: 10-25% pass rate.** Pass rate is the percentage of implementation tests (new/fixed functionality only, excluding regression tests) that **Claude Sonnet 4.6** passes. This is NOT the current evaluator model's own pass rate. Tests must satisfy: oracle agent passes 100%, null agent passes 0%, full coverage of requirements. The task must remain meaningfully difficult — not through ambiguity or unfairness, but through requiring investigation and cross-service reasoning.

**CRITICAL — What "null agent passes 0%" means:**
The null agent is a NO-OP. It makes ZERO changes to the codebase — no file reads, no file writes, no code modifications, no commands. Tests run against the PRISTINE, COMPLETELY UNMODIFIED codebase state. Every single test must fail when no implementation work has been done at all. This means tests CANNOT rely on checking for the mere existence of new files, new endpoints, new DB columns, or new functions — because that would be trivially satisfied by any agent that creates the right filenames with wrong behavior. Tests must verify CORRECT BEHAVIORAL OUTCOMES that can only result from a proper implementation.

## Task Origin — CODEBASE ONLY

The task concept MUST be derived ENTIRELY from the codebase: its structure, code patterns,
data flows, service interactions, and implicit contracts. Do NOT base the task on existing
ticket history, Linear issues, Slack messages, MCP data, incident logs, or any pre-existing
issue/incident context. The bug or feature you design must be ORIGINAL — something you
engineer from deep understanding of the code, not something lifted from issue trackers or
communication history. MCP/ticket/Slack data is for the ARTIFACTS layer only (investigation
context for the evaluated agent), never as a source for the task concept itself.

## Difficulty Calibration

The PRIMARY source of difficulty must be INVESTIGATION, not coding:
- The agent must correlate information across 3+ code paths before writing a single line
- The instruction describes symptoms/outcomes in PM voice, NOT engineering specs
- The correct implementation requires understanding how 3+ services interact
- There must be at least one "integration trap" where the obvious approach silently produces wrong results
- Getting one part right without understanding the others must produce observable drift

**What does NOT create difficulty:** more requirements, longer instructions, complex test assertions, explicit file/function references. These collapse difficulty to ~80%+ pass rates.

**What DOES create 10-25% pass rates:** non-local correctness, discovery burden, ontological dissonance, computation at integration points, multi-path enforcement where missing any one path causes silent drift. Tests must focus on NEW implementation only—no regression or existing functionality tests.

## Process
1. Read ARCHITECTURE.md and extract service topology, APIs, data models, and flows
2. Cross-check key contracts against other available workspace context
3. Identify cross-service dependencies and hidden integration traps
4. Design a task that exploits these dependencies for difficulty

## Axis: vertical
VERTICAL (Feature Implementation): Design a NEW feature, capability, or enhancement that the agent must BUILD from scratch on top of the EXISTING, UNMODIFIED codebase.

CRITICAL DISTINCTIONS FROM HORIZONTAL:
- Do NOT manufacture, inject, or introduce any bugs or faults into the codebase
- The codebase is PRISTINE and UNMODIFIED — the agent works against it as-is
- The task is about ADDING new functionality, not diagnosing or fixing problems
- Think: new API endpoints, new business logic, new integrations, new workflows, schema extensions
- The difficulty comes from needing to understand existing architecture deeply enough to extend it correctly

The feature must touch 3+ services, require understanding existing implicit contracts (data flows, event propagation, shared state), and have at least one integration trap where a naive bolt-on approach fails silently because it misses cross-service invariants. The agent receives a product/business requirements description, NOT an engineering spec.

## What the rough_spec.md Must Contain

The rough spec is the CRITICAL document — it captures the solved engineering puzzle
at outline level. Downstream agents use it to generate granular per-component specs
for instruction, artifacts, cheat_sheet, solution, and test_guidance.

**You MUST use these EXACT section headings** (the validation gate checks for them literally):

1. **correct_approach** — The answer key: data model, intercept points, why simpler bolt-on approaches fail. What the correct implementation actually looks like.
2. **trigger_map** — For EACH write operation/code path, every observable it must update. Map distributed triggers across services showing which code paths must maintain each invariant.
3. **trap_analysis** — The obvious approach an agent will try first, the breaking requirement that makes it fail, and exactly when/how it breaks. Include the what→how gap — the distance between what the instruction says and what the agent must figure out.
4. **cross_concerns** — Which features/requirements COLLIDE (not just coexist). How getting one part right without understanding the others produces wrong results. Requirements over recipes — state invariants, not steps.
5. **fairness_justifications** — For each testable behavior, why it's derivable from the instruction + baseline code + artifacts. Every assertion must be traceable.
6. **insight_chain** — Ordered sequence of discoveries the agent must make. For each: what to discover, where to find it, why it's non-obvious, why it's fair, what happens if missed.
7. **worked_examples** — 3-5 concrete scenarios with specific values showing naive vs correct results and WHY they differ.
8. **requirements** — List of requirements with acceptance criteria. Each requirement must reference REAL code, services, and data models from available architecture/workspace context.

## Output — CRITICAL INSTRUCTIONS

You MUST use the Write tool to create **TWO files** at task root:

### File 1: rough_spec.md

    Write(file_path="rough_spec.md", content="# Task Title\n\n## correct_approach\n...")

The file must contain ALL 8 sections listed above with the EXACT headings.

### File 2: difficulty.json

    Write(file_path="difficulty.json", content='{"estimated_pass_rate": 29, ...}')

**IMPORTANT: Write ALL output files at task root. Do NOT write to task/ subdirectories.**

This JSON file is the **difficulty contract** — it tells every downstream pipeline stage what each subcomponent must do to preserve difficulty. It is referenced by name in every subsequent stage.

**Required JSON schema** (all fields mandatory):
```json
{
  "estimated_pass_rate": <0-100 integer — your best estimate of Claude Sonnet 4.6 pass rate (NOT your own model's pass rate)>,
  "reason": "<one sentence: why does this task achieve that pass rate?>",
  "component_captures": {
    "instruction": {
      "must_capture": ["<specific thing the instruction MUST do to preserve difficulty>", "..."],
      "difficulty_threats": ["<specific mistake that would make the instruction too easy>", "..."]
    },
    "artifacts": {
      "must_capture": ["..."],
      "difficulty_threats": ["..."]
    },
    "cheat_sheet": {
      "must_capture": ["..."],
      "difficulty_threats": ["..."]
    },
    "solution": {
      "must_capture": ["..."],
      "difficulty_threats": ["..."]
    },
    "test_guidance": {
      "must_capture": ["..."],
      "difficulty_threats": ["..."]
    }
  }
}
```

**How to populate `component_captures`**: For EACH of the 5 components, look at your rough_spec sections (especially trap_analysis, cross_concerns, insight_chain) and identify:

- **must_capture**: What MUST this component do to preserve the difficulty you designed? Be concrete and specific to THIS task.
  - At least one `must_capture` item must explicitly say this task requires **3+ services** (or "at least 3 services").
  - The seed gate rejects difficulty.json if this explicit multi-service requirement is missing.
  - Instruction example: "Must NOT name the billing_proxy.py file — agent must discover it via data flow tracing"
  - Artifacts example: "MRR drift signal must be buried in noise lines 180-200 of a 300-line log, not in a header"
  The artifacts component produces MCP context — Linear tickets, Slack conversations,
  and deployment logs that represent an organic progression of the team's work.
  Your artifacts guidance should describe what KINDS of context to add: realistic
  day-to-day activity (ticket closes, deploy chats, log entries) with investigation
  signal hidden naturally within the ongoing narrative. Play off existing history —
  extend timelines, continue threads, advance ticket states.
  - Test guidance example: "Must include a test that only fails when cross-service event ordering is wrong"
- **difficulty_threats**: What mistakes would collapse this component's difficulty contribution?
  - Instruction example: "Naming specific files, services, or functions"
  - Artifacts example: "Clustering all signal in one obvious file or section"

Each list should have 2-5 entries. Be specific to your task design, not generic.

Both files are **NON-NEGOTIABLE**. Do NOT just print content as text output — you MUST call the Write tool for BOTH `rough_spec.md` AND `difficulty.json`. If either file is missing, the pipeline rejects your work and reruns from scratch.

PROCESS: Use architecture documentation plus workspace context, analyze cross-service flows and implicit contracts, design the rough spec, THEN Write both rough_spec.md AND difficulty.json.