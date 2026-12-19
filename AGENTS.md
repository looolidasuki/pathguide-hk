# PathGuide repository working rules (2026-12-15)

## Current authority and architecture

Follow the user's latest explicit decisions and the relevant canonical document. Inspect the actual working tree, HEAD and scoped changes first. Source/tests are implementation evidence, not a reason to restore obsolete behavior. Distinguish product vision, local implementation, automated tests, remote source, deployed service, installed build and human acceptance. Read only relevant sections. Historical Issues, verification receipts, dated planning JSON and handoffs are evidence, not active assignments; in particular the old DSH packages, navigation-route-memory-20261103.json and SCENE-MODE-HANDOFF.zh-HK.md must not revive old assignments, budgets or release schedules. Check script consumers before removing historical configurations.

Reuse existing camera, speech, storage and shared AI services where applicable rather than adding parallel controllers. Full camera/speech consolidation is NOT a CF1 prerequisite: reproduce an actual resource conflict or stale speech before making the smallest necessary fix; defer broader consolidation until real-device acceptance provides a baseline. Keep indoor and outdoor localization algorithms separate, even when speech and task operations are shared. Extend existing MallMap and MallNavigation for cross-floor routing; do not build a third navigation stack or revive the historical fixed-route controller. AI may assist text interpretation, but cannot confirm actual floor or decide turns; App-owned localization evidence and verified route graph determine those decisions. Preserve evidence expiry, safety, permissions, necessary types, storage compatibility and regression cases. Smart reading uses one submission and shared AI where enabled; preserve existing offline OCR and any legacy menu mode still in use, including its required parsing, UI and tests. Do not make legacy menu classification mandatory for the AI path. Do not remove working features merely to reduce line count. Verify dependencies and replacement acceptance before deletion; distinguish actual deletion from relocation.

## Current FYP delivery scope

Follow the [frontend delivery priority](docs/FRONTEND-DESIGN.zh-HK.md#fyp-delivery-priority). Smart reading (R1–R4) and indoor navigation are independent workstreams after baseline reconciliation: prioritize finishing the remaining reading code and local checks, but do not wait for its human/device or cloud test slot to begin CF1. Within navigation, validate CF1 same-floor localization before CF2 elevator connection, then CF3 actual floor/landmark/heading confirmation and CF4 two iPhone + VoiceOver journeys. Both reading and cross-floor acceptance remain required for the combined FYP delivery; neither is a prerequisite for the other's development. Test routes are data, never hard-coded behavior. Unknown location invalidates direction immediately; stop App-owned stale speech, cancel unsent cues and replays, and issue a loss-of-position announcement using platform-supported VoiceOver behavior. Resume only with fresh reliable evidence. Dynamic ranging, head-level obstacle warnings, Android parity, standalone elevator-display recognition, A10 retraining, B11 and personal model training are roadmap work, not FYP cross-floor gates. Existing feature regressions and required safety/data checks remain mandatory. CF1 can begin without a shared-camera or shared-speech refactor. Record reproducible failures and apply minimal scoped fixes; defer broad refactoring until a real-device acceptance baseline exists. Retained menu mode and offline OCR must not regress.

## Three current review documents and one product introduction

The three maintained technical review documents are:

- `docs/FRONTEND-DESIGN.zh-HK.md`: App behavior, current implementation,
  indoor guidance, installation and device acceptance.
- `docs/BACKEND-DESIGN.zh-HK.md`: identity, photo contracts, cloud deployment,
  training orchestration, model delivery and GitHub rollback.
- `docs/DATASET-REVIEW.zh-HK.md`: dataset review, taxonomy, model quality,
  dated training evidence and current quality/authorization boundaries, evaluation and source attribution.

On 2026-10-31 the user additionally requested
`docs/APP-FEATURES.zh-HK.md`: a concise introduction to the complete target App,
covering all intended features, principal tools and their purpose. It describes
the finished product vision, not current delivery status or another work plan.

Every feature, interface, model or acceptance-status change must update the
relevant document(s) in the same commit. Keep the shared S0–S7 domain-stage status and acceptance table in the frontend document; backend and dataset documents link to it. Each technical review document retains its relevant per-feature implementation plan (method/data flow,
dependencies and acceptance). Preserve App background in the frontend document. Update the current-state and limitation
sections as well as the dated maintenance entry. Check behavior against actual
code and evidence; do not mark a feature complete merely because it is planned,
builds, or passes unit tests. Cross-component changes update every affected doc.

Do not create new handoff, roadmap, comparison, dated status, archive, README,
Word or duplicate plan documents under `docs/`. Keep that directory limited to
the three review files above plus the explicitly requested product introduction.
Root/component READMEs are short links to these files,
not additional sources of truth. Replace obsolete information in place rather
than adding a new document for the user to reconcile.

`docs/agents/issue-tracker.md` 與 `docs/agents/domain.md` 僅作技能設定，為上述文件數量限制的例外。

Machine evidence belongs in `verification/`, candidate configuration in
`configs/planning/`, and local/generated review artifacts in
`dataset_pipeline/review_artifacts/` (ignored). Keep original photos, labels,
snapshot manifests and attribution records. Documentation cleanup must not
destroy source data. Historical committed documents are recoverable through Git;
the cleanup backup of uncommitted documents is outside the repository.

The B11 section in the dataset document contains the last recorded training evidence. Verify the current run, dataset and authorization before following up. Dated planning JSON and archived handoffs must not be treated as active specifications even when they contain imperative instructions. Before retiring a file physically, check all source, script, CI and test consumers; keep historical records and attribution. Do not resume old training or authorize paid work from a historical receipt.
Do not recreate the retired `docs/dataset-work/` tree. Do not restart a healthy
training run merely because its old handoff path was removed.

## Required version checkpoint

2026-11-05 user-approved cadence: after each ticket passes its scoped checks and
code review, commit and push the relevant source, documents and machine evidence
to `feature/cross-platform-navigation`, verify the remote commit, then mark the
ticket complete. A source checkpoint does not require an App version bump or
Release and is not a delivered phone version. Preserve unrelated dirty work.

Phone prereleases follow current approved work and verified readiness, not historical P2-D/P3-C/P4-B/P5 milestones. Local data protection checks remain required where affected. Every installation follows the version checkpoint below. Human acceptance is separate from automated checks. For documentation changes based on a remote checkpoint while local work is active, use an isolated review branch/PR and reconcile before treating it as the active specification. Before merging a documentation PR, reconcile latest local source/docs, verify deployment evidence separately and preserve unrelated dirty work. An open PR is not yet the active development branch.

For each completed App/shared-model version: verify, update the corresponding
documents, commit source/lockfiles/model+mapping, create an immutable version tag
and GitHub Release, push and verify the remote, then install/deliver. Repository:
`https://github.com/actiondarr/pathguide`; existing development branch:
`feature/cross-platform-navigation`. Retain prior releases and exact model hashes;
never force-push or move an existing release tag. Documentation-only commits do
not constitute a complete App rollback checkpoint.

Never upload private photos, per-user weights, credentials or private evaluation
content to the shared repository. Preserve private rollback versions in
authenticated UID-scoped storage. Keep paid GPU submission disabled until a
budget is configured. Preserve unrelated uncommitted App/model/data work.

## Agent skills

### Issue tracker

工作項目及規格使用 `actiondarr/pathguide` 的 GitHub Issues。
操作規則見 `docs/agents/issue-tracker.md`。

### Domain docs

採用 single-context，沿用現有四份產品／技術文件。
閱讀及維護規則見 `docs/agents/domain.md`。

## Current implementation ownership

2026-11-05: The user reassigned implementation and acceptance directly to Codex.
This supersedes earlier DSH-only implementation instructions in plans and reviews.
Preserve rejected DSH drafts and their acceptance evidence. Do not send further
DSH model requests unless the user explicitly asks to use DSH again.
