# Decision Log

## 2026-11-16 - RC2 firmware preferences are references, not a second library

Decision:

- add one App-level, schema-versioned `FirmwarePreferencesStore`;
- store global/model defaults, last selected, last used and bounded recent use
  as references to the existing firmware library;
- resolve references through one shared resolver and the existing metadata
  loader; do not create another scanner or index;
- record Last selected only after an explicit manual selection;
- record Last used and recent use only after the real cfgutil launch event;
- require exact reliable model keys for model defaults;
- keep the normalized internal model key but accept reliable machine identifiers
  case-insensitively, so storage normalization cannot reject `Mac14,2`;
- preserve missing/changed/invalid/cloud/incompatible defaults as explicit
  anomalies instead of silently substituting another local IPSW;
- leave all current manual, pending Attempt and active Restore state untouched
  by preference mutations.

Consequences:

- first use without a configured or prior compatible preference requires a
  manual firmware selection rather than auto-picking the newest local file;
- replacing a file in place uses a new cache key containing its full stat and
  BuildManifest identity;
- corrupt preference JSON is preserved and write-blocked until an explicit
  backed-up reset;
- launch-time IPSW identity and compatibility revalidation remain mandatory.

## 2026-11-16 - Restore progress is Step-local; overall remains unknown

Decision:

- add one reusable `RestoreStageProgressView` to the running Restore header and
  current-task card;
- show finite cfgutil `Progress` only as the current Step percentage;
- always show overall progress as unknown while running;
- never infer success from a stage, `StepComplete` or 100%;
- keep the restored target and progress fixed outside the detail scroll area;
- keep the live-log pane and pinned cancellation independently available;
- preserve the terminal-outcome-before-evidence-finalization ordering.

Consequences:

- no overall percentage or weighted multi-step progress is invented;
- progress updates do not alter Restore state or send paths;
- FINALIZING remains non-cancelable and cannot return to RUNNING.

## 2026-11-16 - System accessibility state is read-only

Decision:

- separate in-app visual preferences from macOS system accessibility status;
- label the three system values as read-only;
- open the supported macOS Accessibility settings destination with a fallback;
- never convert system values into fake in-app toggles.

## 2026-11-16 - Verified firmware discovery integrated into the UI candidate

Decision:

- integrate the maintenance line's exact 10-file, SHA-256-verified patch;
- retain the current UI WIP after proving the patch applies without overlap;
- keep one `FirmwareLibraryStore` and one `RestoreWorkspaceModel`;
- use `FirmwareLibraryEntry.isRestoreEligible` as the only recommendation and
  launch-eligibility projection;
- preserve invalid, inaccessible and iCloud-placeholder entries for diagnosis
  while blocking Restore;
- isolate legacy system-temporary fixture entries from the active index without
  deleting files.

Consequences:

- UI tests now cover bounded recursive discovery and actual access-state failure
  paths;
- the production firmware index must remain metadata- and byte-identical across
  tests through injected temporary stores;
- real-device Restore remains unverified and unauthorized.

## 2026-11-15 — Batch 2 owns firmware evaluation, not Restore history

Context:

The approved V2.3 inheritance places `FirmwareRecommendationEngine` in Batch 3,
while the latest Owner Batch 2 instruction explicitly asks for the pure
four-tier recommendation mechanism in Batch 2 and forbids implementing the
Batch 3 history lifecycle.

Decision:

- move only the execution-free recommendation evaluator into Batch 2;
- accept recent successful records through an injected read-only provider;
- keep `RestoreHistoryStore`, persistence, statistics and full attempt lifecycle
  in Batch 3;
- treat Tier 1 as verified only when the record source is
  `.nativeV1703Verified`, the outcome is success, and `verificationComplete`
  is true;
- keep model identity and detailed hardware binding in separate keys.

Consequences:

- Batch 2 can test Tier 1-4 without inventing a history database;
- no raw log, attempt or RLM ownership behavior changes;
- Batch 3 must replace the provider fixture with its approved history owner and
  then perform the full integration regression.

## 2026-11-15 — Firmware files stay in place

The firmware library persists a lightweight index and never downloads, moves,
renames or deletes an IPSW. Duplicate detection uses the same canonical path or
the same device/inode. Same size or same Manifest alone is not enough to call
two files duplicates. Relocation requires exactly one match.

The index stores no whole-file SHA-256 unless a future explicitly approved
action adds it. Indexing and launch preflight read stat fields plus the bounded
BuildManifest only.

## 2026-11-15 — Manual firmware selection has an explicit lifecycle

Background target refreshes and library refreshes cannot replace a user-selected
IPSW. A different user-selected target, browse-port change, or the explicit
“restore automatic recommendation” action resets that lock. A browse-port change
still clears stale pending firmware state before a new target is chosen.

## 2026-11-15 — Batch 1 uses a bounded transition lease

Decision:

- consume the approved independent heartbeat and fail closed when no fresh
  successful observation is available;
- create `ActiveRestoreStartLease` before the first suspension point;
- keep browse-port, selected-target, active-task and completed-task state
  separate;
- require the same attempt ID and launch permission after every wait, after RLM
  preparation, and at the engine launch boundary;
- expose cancellation throughout preparation;
- retain `RestoreTaskSnapshot` until Batch 3 replaces the transition lease with
  `PendingRestoreAttempt`.

The implementation does not add a second scanner, device-control gate, Helper
change, RLM-core change or real-device operation. Batch 1 also does not implement
optional raw persistence, which remains scheduled for Batch 3–5.

## 2026-11-15 — Restore raw persistence is opt-in

Context:

The existing Restore path unconditionally creates stdout/stderr raw files and
may auto-start a Restore-owned RLM session. Directory or file setup failure can
currently produce a Restore failure before cfgutil starts.

Owner requirement:

- raw persistence defaults off;
- each Restore has an independent save choice;
- auto monitoring and auto saving are independent;
- logging failure cannot become Restore failure;
- lightweight history is separate from raw logs and evidence ZIPs;
- existing files and manual sessions are protected;
- manual RLM controls remain unchanged.

Decision:

Use an immutable per-Restore persistence policy and an optional raw sink. Saving
disabled means no Restore-owned raw or hidden staging data. Lightweight history
may still be recorded. Evidence ZIP export remains an explicit user action.

Alternatives rejected:

- Always write and later delete: leaves hidden data, crash residue and ambiguous
  cleanup ownership.
- Delete only successful logs: still creates unbounded temporary data and risks
  losing evidence on failure.
- Tie save behavior to Auto Monitor: violates the Owner requirement that those
  controls are independent.
- Treat raw write failure as Restore failure: conflates evidence capture with the
  cfgutil outcome.

Consequences:

- Batch 3 changes attempt, history and RLM ownership behavior;
- Batch 4 changes optional output sinks, storage publication and retention;
- Batch 5 completes UI, localization and release verification;
- Batch 0 Golden inserts are unaffected;
- frozen RLM core and device control remain unchanged.

## 2026-11-15 — Batch 3 uses one Attempt, monotonic evidence and lightweight history

Decision:

- replace `ActiveRestoreStartLease` with one `PendingRestoreAttempt` that remains
  authoritative until bounded history persistence and RLM summary handoff finish;
- freeze raw policy at confirmation and expose a per-run choice without changing
  the global default;
- place the independent default-off `RestoreRawPersistenceSettings` in the
  already approved `RestoreHistoryStore.swift` surface because the externally
  approved Scope Gate v5 allowlist does not admit `LogWorkspaceModels.swift`;
- keep auto-monitor in `LogWorkspacePreferences` and raw auto-save in the separate
  settings object;
- record launch, first activity, exit, both EOF, outcome and optional owned-RLM
  finalization as separate monotonic points;
- check launch permission both before sink preparation and immediately before
  the launcher invokes `Process.run()`;
- persist bounded schema-v1 history through one actor with atomic replacement and
  task-ID idempotence;
- exclude incomplete timing, non-native, unverified, canceled, failed and unknown
  records from trusted recommendation and duration statistics;
- use callback attempt-ID checks so a stale completion cannot clear a newer task;
- never stop or claim a manual RLM recording as Restore-owned.

Consequences:

- Batch 3 can prove lifecycle, parser causality, history and RLM ownership
  offline without changing the mature process argument or cancellation order;
- the per-run UI explicitly says that true raw zero-write behavior is pending
  Batch 4;
- `CfgutilRestoreEngine` still creates existing raw files in Batch 3;
- Golden A/B, Helper/backend, DFU/Reboot/Recovery, RID/ECID, calibration,
  observation core and RLM Package remain outside this decision's changes.

## 2026-11-15 — Batch 4 separates Restore outcome, raw evidence and retention

Decision:

- model raw persistence as an optional per-Run sink; disabled means no raw,
  Staging or hidden file creation;
- record write, synchronize, close and stream-tail integrity independently from
  the cfgutil outcome;
- publish only from local Staging using verified copy, manifest, directory-sync
  classification and no-overwrite same-volume rename;
- retain complete local Staging when target durability is unsupported or fails;
- store archive references in schema-v2 history while still reading schema v1;
- keep a separate retention manifest for archives, two baselines per model,
  manual locks, RLM Session protection and observed evidence exports;
- protect unknown sessions/files and require explicit deletion confirmation
  followed by inode, timestamp and protection revalidation.

Consequences:

- cfgutil success may truthfully coexist with incomplete raw evidence, but an
  incomplete record can never become a trusted baseline;
- archive, storage or cleanup failure cannot change the Restore terminal result;
- unsupported directory sync is surfaced rather than described as full
  durability;
- tests use temporary roots and never delete production data.

## 2026-11-15 — Batch 5 keeps Configurator storage inventory read-only

Decision:

- scan only explicit Configurator root families with depth and entry budgets;
- stream discovery and traversal instead of materializing unbounded directory
  listings; keep an approved directory descriptor open, read children with
  relative `fstatat`, and enter children with relative `openat(O_NOFOLLOW)`
  after verifying device/inode identity;
- preserve `missing`, `empty`, `partial`, `permissionDenied` and `failed` as
  different states;
- never render a permission-limited root as a successful zero-byte result;
- bind process observations to case-sensitive exact full paths inside the Apple
  Configurator application bundle; basename-only and same-name processes
  outside that bundle do not count;
- expose aggregate bytes only when the complete scan has no unknown root;
- derive process state from an exact read-only process-name snapshot, including
  the vendor-prefixed XPC executable names used by the current Configurator;
- exclude Reference Lab, Blueprints and IPSW locations;
- place the inventory in the existing Configurator settings page while keeping
  the destructive action disabled with `待白名单核验授权`;
- keep product version `1.0.7.2`, bundle short version `1.7.0` and build
  `20261115.2329`.

Consequences:

- Configurator inventory cannot affect device control, Restore or RLM behavior;
- no Configurator cleanup authority is introduced;
- the signed candidate can be validated by product UI, bundle metadata and
  embedded binary hashes independently.

## 2026-11-16 — UI Lab integrates presentation into final 1.0.7.2 source

Context:

Batch 5 reached `BATCH_5_COMPLETE / OFFLINE_CANDIDATE_READY` at commit
`408fdb438bc60f690a8c52c78f74affc4123d654`. Owner selected the Minimal
Workbench direction while keeping visual selection open and requiring a real
single-window candidate built from the final product source.

Decision:

- create an independent `codex/1.0.7.2-ui-lab` worktree from the exact final
  commit and keep the formal candidate read-only;
- reuse the existing `DeviceControlModel`, `PanoramaViewModel`,
  `RestoreWorkspaceModel`, `CaptureModel`, firmware and Configurator models;
- make Minimal Workbench the selected layout while retaining Liquid, Precision
  and Spatial visual presets; use Precision + Balanced as this candidate's
  starting appearance;
- keep one main window and one App-level owner for every observation, Restore
  and RLM lifecycle;
- derive active DFU navigation from a one-shot UI projection emitted only after
  the existing observation watch settles `DFU_CONFIRMED`;
- suppress automatic navigation when the user is in another workspace, has
  Restore or firmware context, fixed the Observe port, selected a device-tree
  node, opened Settings or Configurator inventory, or explicitly paused;
- keep Appearance/Motion values versioned and visual-only;
- build and sign an independent UI Lab App without replacing the formal
  `1.0.7.2` Candidate.

Alternatives rejected:

- copy business state into the new view hierarchy;
- start a second USB, Restore or RLM observer;
- infer DFU from button press, process success or an animation;
- navigate automatically from `DFU_OBSERVED` without a settled confirmation;
- treat a theme switch as a model restart;
- place QA fixtures in the real product path.

Consequences:

- the UI branch can be reviewed as a true product-integrated candidate rather
  than a separate Mock app;
- `Models.swift`, Helper, backend and frozen device-control paths remain
  unchanged;
- final readiness still requires fresh full tests, Python tests, frozen hash
  comparison, Scope Gate, GUI QA, independent review and candidate signing;
- real DFU, Reboot, Recovery, Restore, Revive, Helper installation and customer
  data operations remain outside this UI Lab authorization.

## 2026-11-16 — UI Lab fixtures close Configurator and finalization boundaries

Context:

Independent review of the first UI candidate found that `MRA_UI_FIXTURE` forced
Mock Helper, capture and Restore paths but did not by itself force the
Configurator model onto a mock executor. It also found that a terminal Restore
outcome could still expose a cancel button while RLM and history evidence were
being finalized.

Decision:

- route every Fixture-mode Configurator model to the process-isolated support
  root with `MockConfiguratorExecutor`, independent of the separate
  Configurator simulation variable;
- separate preparation/running cancellation from evidence finalization with
  `canCancelRestoreTask` and `isFinalizingRestoreEvidence`;
- keep the terminal outcome immutable while evidence finalization continues and
  replace the pinned cancel bar with a non-actionable finalization status.

Consequences:

- a screen labeled as a simulation cannot reach the live Configurator executor
  through the Configurator panel;
- a completed success, failure, cancellation or unknown result cannot acquire a
  late user-cancellation flag during history/RLM cleanup;
- the terminal result is frozen before raw-log archival begins, so a slow
  archive cannot restore a cancel entry after cfgutil has exited;
- running Restore still keeps its cancel entry directly visible, and task
  termination protection still covers preparation, running and finalization.
