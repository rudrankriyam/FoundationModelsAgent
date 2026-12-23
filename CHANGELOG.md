# Changelog

## 0.7.0 - Unreleased

- After a stop or timeout, the session continues on a fresh native session. A
  half answer is no longer saved as a finished turn, and the next message no
  longer fails because the old request is still running. In profile mode the
  profile closure runs again.
- Stopping `respond` no longer waits for a tool that ignores cancellation,
  beyond 250 ms. The tool's late result is dropped.
- When a request times out and is retried, a late tool call from the timed-out
  attempt no longer runs, even if its approval arrives during the retry. A child
  agent that is still running makes no more tool calls once its parent is
  stopped or times out.
- In profile mode, a checkpoint saved by 0.6.0 still loads as it was, repeated
  instructions included. At the first message that triggers compaction,
  `transcript()` and the checkpoint shrink to the instructions, the summary
  with your new prompt, and the reply, so older messages are no longer in
  `transcript()`. As before, details from early turns can be lost when history
  is summarized. Keep facts that must last in memory or in the instructions.
- Memory search finds the current value even when many replaced, expired or
  restricted records match better.
- The background task queue still loads after the device clock moved back.
  `startRecoveringReadableTasks()` keeps the readable tasks of a damaged file,
  and `removeSettledTasks(settledBefore:)` removes finished ones.
- `maximumAttempts` now gives as many attempts as it says: 1 never ran the
  task, and 3 gave two. `maximumWallClock` counts only the time spent in
  attempts, not the time the app was closed.
- `.transient` also retries 429 and 5xx from Chat Completions when the
  `AppleUtilities` trait is enabled.
- Provider dependencies use version ranges instead of exact versions. Claude
  moves to 0.2.4.

## 0.6.0 - 2026-11-28

- Cancelled responses stop before sending another model request, including
  cancellation during a retry decision. This applies to streaming and ordinary
  responses.
- Restored compatibility with current Xcode 27 SDKs. Agent request metadata
  still accepts Codable values.
- Breaking change for dynamic-profile tool authorizers. Authorization request
  metadata now uses `[String: GeneratedContent]`. Read individual values with
  `GeneratedContent.value(_:)`.
- Updated the optional provider traits to released versions. The Gemini helper
  now accepts only the Firebase client and model name, matching Firebase's
  released Foundation Models API.
- Default checkpoints preserve native provider metadata. History transforms
  and custom retention reject stale Claude replay records. Automatic summaries
  refuse opaque Claude tool evidence, and trajectory export marks omitted
  replay records without exposing their contents.
- Default file checkpoints preserve portable native transcript data entries on
  iOS, macOS, and visionOS 27.2 or later.

## 0.5.0 - 2026-07-31

- Renamed the primary runtime APIs to `AgentSession`, `AgentSessionPlugin`, and
  `AgentSessionMode`. This is a source-breaking change with no compatibility
  aliases.
- Added the optional `FoundationModelsAgentBackgroundTasks` product with a
  versioned atomic file store, priority-aware scheduling, hierarchy and budget
  bounds, cooperative cancellation, and deterministic terminal settlement.
- Added crash recovery that replays only read-only or explicitly idempotent
  work and marks a possibly completed non-idempotent mutation as
  `ambiguousAfterCrash`.
- Serialized coordinator snapshot writes so concurrent submission, execution,
  cancellation, and settlement cannot overwrite newer durable state.
- Linked each durable task to canonical `AgentTaskID`, `AgentRunLineage`, and
  `AgentTaskResult` evidence, with a separate persisted lineage and stop reason
  for every retry attempt.
- Added exclusive file ownership, semantic snapshot validation, overflow-safe
  usage accounting, cancellation-aware waiters, and fail-closed mutation
  recovery for timeout, cancellation, persistence failure, and restart.
- Added stable native-transcript trajectories projected from verified
  `AgentReceiptBundle` graphs, including child/task lineage, terminal
  settlements, and routing/context/tool evidence links; deterministic redacted
  fixture export; and an optional Xcode 27 `FoundationModelsAgentEvaluations`
  product with `ToolCallEvaluator`, `TrajectoryExpectation`, `ModelSample`, and
  `ModelSubject` helpers.
- Added opt-in OSLog signposts and a deterministic injectable event projection
  for canonically correlated run, routing, context, checkpoint, approval,
  governed-tool, retry, cancellation, and dynamic-profile observability.
- Added stable hierarchical run/task identifiers, parent-child lineage on runs,
  observer events and tamper-evident receipts, structured terminal
  `AgentTaskResult` evidence, canonical run/event evidence references,
  deterministic denied/timed-out/crash settlement, JSON/file bundle transport,
  and receipt-bundle graph verification.
- Added native explicit-model context budgeting with reserved response
  headroom, fractional and absolute input limits, deterministic overflow
  policy, per-component accounting, and fail-before-inference behavior.
- Added audited app-owned history transforms with authoritative-checkpoint
  preservation, tool-turn validation, cancellation, and a documented
  dynamic-profile boundary that composes with Apple's history utilities.
- Added atomic routed-session construction so context measurement receives the
  actual selected native model without treating route metadata as token counts.
- Added explicit app-policy routing among native `LanguageModel` values with typed
  availability, privacy/network, context, reasoning, quota, accounting, fallback,
  and per-candidate decision evidence.
- Added truthful on-device and Private Cloud Compute snapshots plus routed
  `AgentSession` provenance on completed and failed runs.
- Added Xcode 27 dynamic-profile tool governance with explicit manifest
  registries, fail-closed unknown and changed-tool handling, canonical native
  arguments, async approval, total and per-tool call budgets, and audited
  pre-execution outcomes carrying native tool-call IDs.
- Added `ChildAgentTool` and `ChildAgentDefinition` for bounded, foreground
  phone-a-friend consultations using fresh native `AgentSession` instances,
  canonical child lineage and task evidence, explicit policy narrowing,
  correlated instrumentation, cancellation propagation, and child, depth,
  turn, tool-call, timeout, and output limits. Child factories retain explicit
  ownership of routing, context, governance, checkpoint, and memory scope.

## 0.4.0 - 2026-07-30

- Renamed the package, products, modules, and public APIs to Foundation Models
  Agent.
- Updated the Apple utilities, Claude, and Gemini provider revisions for the
  Xcode 27 Beta 4 Foundation Models sampling and usage APIs.
- Added an explicit note that the project is independent and is not affiliated
  with or endorsed by Apple.

## 0.3.0 - 2026-06-24

- Renamed the Apple utilities helper from `openAICompatible(...)` to
  `chatCompletions(...)` and removed the OpenAI-specific type alias. The helper
  is a generic Chat Completions protocol client, not an official OpenAI SDK.

## 0.2.0 - 2026-06-23

- Rebuilt FoundationModelsAgent on native Xcode 27 Foundation Models types.
- Added persistent `AgentSession` text, structured, schema, and streaming
  response APIs.
- Added a dynamic-profile factory path with history-only restore and explicit
  checkpoint compatibility revisions.
- Added best-effort lifecycle auditing and an explicit audit-boundary event for
  profile-owned tools, including later failures that revert the transcript.
- Added governed native tools with approval, allowlist, trusted-manifest,
  timeout, and total-call-budget policies.
- Added versioned transcript checkpoints with restore-time toolset validation.
- Added fail-fast disk checks for custom segments and typed metadata that cannot
  round-trip with concrete Swift type identity.
- Added ordered run events, bounded per-observer delivery, usage, and
  tamper-evident receipts.
- Added `RecordedLanguageModel` for deterministic, zero-network tests.
- Added optional Apple utilities, Claude, and Gemini provider Traits.
- Added session plugins with bounded pre-run context, post-run capture hooks,
  governed plugin tools, and transcript sanitization across retries and streams.
- Added the optional `FoundationModelsAgentMemory` product with scoped canonical SQLite
  records, FTS5 retrieval, provenance, supersession, tombstones, and Apple file
  protection defaults.
- Added automatic episode capture, durable three-attempt consolidation jobs,
  pending semantic candidates, approval policies, and a fresh-session
  Foundation Models consolidator.
- Added bounded untrusted-evidence injection, the governed
  `foundationmodelsagent_search_memory` tool, disclosure filtering, optional index repair,
  deterministic Markdown export, and hard-purge cleanup.
- Suppressed retries after tool invocation (including authorization) and
  applied timeout/retry semantics to streaming before its first partial
  response.
- Removed the 0.1 provider/message/tool abstraction, adapter, tools product, and
  CLI.
