# Mac Repair Assistant Architecture

Last updated: 2026-11-16

## Scope

The product has three operating domains:

- device observation and control;
- host USB-C/USB/Thunderbolt facts;
- Restore execution and optional evidence capture.

Observation is not a prerequisite for Enter DFU. The Helper, backend, DFU,
Reboot, Recovery, RID/ECID routing, port calibration and RLM capture engine are
frozen unless a task explicitly authorizes a change.

## Minimal workbench UI integration

The UI Lab worktree keeps the final 1.0.7.2 runtime and business models. It
replaces only the presentation composition:

```text
DeviceCapturePrototypeApp
  -> one App-level DeviceControlModel / CaptureModel / RestoreWorkspaceModel
  -> ContentView owns the single PanoramaViewModel and PortDeviceWorkspaceModel
  -> MinimalWorkbenchView
     -> MinimalControlSidebar
     -> Port and Device / Firmware and Restore / RLM Logs workspaces
     -> Appearance and Motion settings
```

- The main window is the only product workflow in this candidate. No second
  observation, Restore or RLM owner is introduced.
- The left sidebar is presentation over the existing `DeviceControlModel`.
  Its physical-port selection remains the Control target. Its detail pane is
  pinned to that same Control port.
- The right view uses `PortDeviceWorkspaceModel.followsLeftControl` or a fixed
  Observe port. It never writes the Control or Restore target.
- `RestoreWorkspaceModel` remains the sole owner of the locked Restore target
  and `PendingRestoreAttempt`.
- `CaptureModel` and `RestoreRLMCoordinator` retain their existing ownership.
  Restore live output and RLM logs remain separate sources.
- `WorkbenchAppearancePreferences` persists only visual and motion values.
  Those values have no path into control, observation, Helper, calibration,
  Restore or RLM decisions.
- `DFUObservationWatch` publishes one UI-only confirmation projection after the
  existing observation model has settled a confirmed result. The projection is
  not a new truth source and is emitted at most once per operation.
- `DFUAutoNavigationCoordinator` arms only from the user's Enter DFU action. It
  requires the expected Control port, ignores old or duplicate operations, and
  temporarily becomes a non-blocking cue when another workspace, Restore,
  firmware choice, fixed Observe port, Settings, Configurator inventory or
  explicit user pause is active.
- Opening Firmware and Restore changes view navigation only. It neither starts a
  Restore nor starts RLM, creates raw evidence or changes a locked target.

## Restore runtime

Current flow:

```text
DeviceControlModel.applyObservationResult
  -> ObservationHeartbeatChannel

FirmwareLibraryStore (App Support JSON index)
  -> FirmwareRecommendationEngine
  -> RestoreWorkspaceModel

FirmwareRestoreWorkspaceView
  -> RestoreWorkspaceModel
  -> RestoreRLMCoordinator
  -> CaptureModel (optional/system log)
  -> CfgutilRestoreEngine
  -> RestoreOutputParser + RestoreRawOutputSink
```

Batch 1 adds an observation-only heartbeat and a transition start lease:

- `DeviceControlModel` publishes each completed observation through the
  independent `ObservationHeartbeatChannel`, including success, unchanged
  success, and explicit failure outcomes.
- `RestoreWorkspaceModel` consumes the latest heartbeat and never starts a
  second device scan.
- A heartbeat is accepted only when its monotonic success age is at most three
  seconds and its device array matches the frozen ECID, mode, physical port,
  model, board and chip identity.
- `browsePortScope`, `selectedTargetID`, the active lease/current task, and the
  completed task snapshot are separate state layers. Changing the browse port
  cannot redirect an active Restore.
- The Batch 1 transition lease froze the target, ECID, port, IPSW and attempt ID
  before the first suspension point. Batch 3 replaces it with one
  `PendingRestoreAttempt`; no second lifecycle state machine remains.
- The unified Attempt is checked after heartbeat waiting, after RLM preparation,
  after IPSW revalidation, and twice at the engine launch boundary before
  `Process.run()`.
- Cancellation is available before cfgutil starts. It revokes launch permission
  synchronously; an attempt canceled before launch performs zero process runs.
  Once cfgutil is running, the existing SIGINT then SIGTERM path remains.
- `RestoreTaskSnapshot` is projection state only. The active producer is the
  single `PendingRestoreAttempt`.

Batch 2 adds a local firmware index and an execution-free recommendation layer:

- `FirmwareLibraryStore` is the single serialized owner of the persisted local
  IPSW index. It stores lightweight full-file metadata, Darwin `stat` identity,
  bounded `BuildManifest.plist` SHA-256 and the user's selected scan roots. It
  never computes a whole-IPSW hash while indexing.
- The library detects the same path or inode without treating same-size files as
  duplicates. A moved file is rebound only when exactly one candidate matches
  `sizeBytes + BuildManifest SHA-256 + ProductVersion + BuildVersion`; zero or
  multiple matches remain unavailable or ambiguous.
- `IPSWFileIdentity` records canonical realpath, device/inode, size and nanosecond
  mtime/ctime. `BuildManifest.plist` SHA-256 is part of this lightweight identity.
  The existing user-triggered whole-file SHA-256 remains a separate value and UI
  field.
- `ModelFamilyKey` accepts ProductType only when it is present in the verified
  target-model catalog, then falls back to a verified live machine identifier.
  Generic USB labels and arbitrary strings never become model keys.
- `HardwareBindingKey` separately retains ProductType, DeviceClass, BoardID and
  ChipID for exact same-BuildIdentity compatibility.
- Recommendation order is current-session manual selection, model default,
  global default, compatible recent actual use, then compatible previous manual
  selection. A valid local file with no reliable preference is not selected
  automatically. Unknown or port-history-only identity may receive only a
  compatible explicit global default and must still require manual confirmation.
- ProductVersion and Build use segmented numeric comparison, so `27.10 > 27.9`
  and `26C100 > 26C99`.
- Manual selection is owned by the current target/port and is not replaced by
  background target or library refresh. Port change, different target selection
  or the explicit “restore automatic recommendation” action resets it.
- Immediately before launch, after the Batch 1 fresh-heartbeat and RLM checks,
  the selected IPSW is re-read for stat identity and bounded Manifest digest.
  Replacement, deletion, invalid metadata, or changed compatibility blocks
  `Process.run()`.
- A configured model/global default that is missing, changed, invalid,
  inaccessible, iCloud-only or incompatible is preserved as an explicit
  anomaly. The UI does not silently replace it with a different local file.

Batch 3 adds the unified Restore lifecycle, lightweight history and ownership:

- `PendingRestoreAttempt` is created synchronously after explicit user
  confirmation and before the first wait. It owns target, ECID, physical port,
  IPSW identity, firmware-library identity and the immutable per-run raw policy.
- Cancellation records one monotonic request time and immediately removes launch
  permission. A callback from an old Attempt cannot mutate a new Attempt.
- The engine records launch time only after the live `Process.run()` succeeds,
  process exit and both-stream EOF independently, and outcome confirmation after
  parsing. Runtime duration uses monotonic nanoseconds only.
- `RestoreOutputParser` produces `SUCCESS`, `FAILURE`, `CANCELED` or `UNKNOWN`
  from explicit success evidence, failure timing, sent signals, termination
  reason and EOF completeness. Exit code 0 alone is not success.
- `RestoreHistoryStore` is one actor with schema v2, bounded summaries, atomic
  replacement, task-ID idempotence and corrupt/unknown-schema protection. It
  reads existing schema-v1 files without rewriting them until a new mutation,
  stores no stdout/stderr body, and records only optional archive references.
- `RestoreRawPersistencePolicy` is frozen per Attempt. Global auto-save is a
  separate `RestoreRawPersistenceSettings`, defaults to false, and is independent
  of auto-monitor. The Restore view has a per-run choice that does not alter the
  global setting.
- `RestoreRLMCoordinator.prepare(saveRequested:)` starts no Restore-owned RLM
  session when saving is not requested. A manual recording is reused only as a
  read-only time window and is never stopped or reclassified.
- A manual RLM session can produce no Restore-owned finalization time. Only a
  truly owned session's terminal state can produce `rlmFinalized`.

Batch 4 closes the raw sink and separates evidence persistence from Restore:

- a disabled sink creates no task directory, stdout/stderr file, hidden copy or
  Staging root and leaves bounded parsing, progress and cancellation unchanged;
- a persist sink records directory/file creation, per-channel writes,
  synchronization, close, bytes and failures; any evidence failure leaves the
  cfgutil outcome unchanged;
- App-owned Staging is published to the configured raw-log root through hidden
  incomplete, copy, size/SHA-256, manifest, directory-sync and same-volume
  `renamex_np(RENAME_EXCL)` steps;
- `DirectorySyncLevel` records full, standard, unsupported or failed durability;
  unsupported/failed publication retains the complete local Staging copy;
- published-but-unindexed archives are reconstructed only from a valid manifest
  and file digests; `.incomplete-*` remains unregistered;
- the retention manifest is separate from lightweight history and records
  archives, at most two trusted baselines per model, manual locks, RLM Session
  protection and successful user evidence exports;
- cleanup is scan, classify, preview, explicit confirmation, identity/protection
  revalidation and per-item reporting; it never runs automatically and rejects
  symlinks, root escapes and changed inodes/timestamps.

The verified 1.0.7.3 firmware-discovery integration keeps one
`FirmwareLibraryStore` and one `RestoreWorkspaceModel`:

- discovery is bounded and recursive over an explicitly selected root;
- entries preserve available, invalid, missing, ambiguous, unreadable and
  iCloud-not-downloaded states;
- legacy system-temporary test roots are excluded from the active default index
  without deleting user files;
- `FirmwareLibraryEntry.isRestoreEligible` is the single recommendation and
  launch-eligibility projection;
- an incomplete scan never marks unobserved entries missing;
- launch-time file identity and BuildManifest revalidation remain mandatory.

RC2 adds one App-level `FirmwarePreferencesStore` shared by Restore and
Settings:

- `LastSelectedFirmware` is written only after an explicit manual library/file
  selection. `LastUsedFirmware` and recent-use records are written only after
  the existing engine publishes its first real `processLaunched` event.
- `ModelFamilyKey` retains a normalized internal identity while reliable model
  identifiers are validated case-insensitively, so a live `Mac14,2` target and
  its normalized `MAC14,2` storage key cannot be mistaken for different models.
- Global and model defaults store a library entry ID plus the full lightweight
  IPSW identity. Resolution reuses the firmware library's one reference
  resolver and re-reads the bounded Manifest before treating a choice as usable.
- Preference cache keys include the complete file identity, so replacing a file
  in place cannot reuse a stale "available" result.
- A corrupt preference file is preserved and blocks writes until the user
  explicitly chooses a backed-up reset.
- Restore and Settings share the store and library. Changing a preference while
  a Restore is active cannot mutate `PendingRestoreAttempt`, its locked target,
  its IPSW identity or the running process.

RC2 also separates progress presentation:

- cfgutil `Progress` remains Step-local `0...1`; overall Restore progress remains
  `nil/UNKNOWN`.
- `RestoreStageProgressView` always states both the current stage and that
  overall progress is unknown.
- `0%`, `49.5%` and `100%` are displayed without interpolation or inferred
  success. Only the existing parser/exit/EOF/summary terminal chain assigns a
  result.
- The running Restore header and progress stay outside the detail scroll area;
  the live-log pane and pinned cancellation remain independently visible.
- The existing terminal freeze before evidence finalization is unchanged.

Restore raw persistence and RLM session ownership are independent. A per-run raw
request controls only the cfgutil raw sink; it does not start or join an RLM
session. An already-running manual RLM session may be observed read-only.

Batch 5 adds a bounded read-only Configurator storage inventory:

- only the exact Configurator group container, matching
  `com.apple.configurator*` app containers, and matching Configurator entries
  directly under the Darwin user cache/temp directories are enumerated;
- root discovery and recursive traversal stream directory entries and stop at
  fixed depth, per-parent and per-root limits; traversal never descends into
  `AppleConfiguratorReferenceLab`, Blueprints, IPSW files/directories or an
  arbitrary `/var/folders` root;
- directory traversal opens each approved directory without following
  symlinks, reads child metadata with `fstatat` relative to the held directory
  descriptor, and opens child directories with `openat(O_NOFOLLOW)` before
  comparing their device/inode identity; replacing any parent pathname with a
  symlink therefore cannot redirect the active traversal;
- permission-denied and partially readable roots retain an unknown/at-least
  meaning instead of being displayed as a successful zero-byte scan;
- an aggregate byte total is shown only when every discovered root is known;
  partial, failed or permission-limited scans display an unknown total;
- Apple Configurator, DeviceService, InternetService, MigrationService and
  SmartHubService state comes from case-sensitive exact full-path matching
  inside the Apple Configurator application bundle; the approved
  vendor-prefixed XPC paths and legacy short executable paths are separate
  identifiers, and same-named processes elsewhere do not match;
- the settings UI separates Configurator inventory from Mac Restore Assistant
  log cleanup, exposes no deletion path and keeps the cleanup control disabled
  as `待白名单核验授权`;
- user-visible product version is `1.0.7.2`; the bundle keeps
  `CFBundleShortVersionString = 1.7.0` and uses build `20261115.2329`, while
  About reads and displays both the product version and actual bundle Build.

## Approved target policy

Restore raw persistence becomes optional. New installations default to saving
no Restore-owned raw log. A per-Restore choice can override the global default
without changing the default.

The following remain independent:

- Restore execution and cancellation;
- lightweight Restore history;
- Restore-owned raw logs;
- manual RLM capture;
- user-initiated evidence ZIP export.

When saving is disabled:

- cfgutil output is parsed from bounded in-memory chunks;
- no Restore-owned raw file, staging directory or hidden temporary copy is made;
- a current user-owned manual RLM session is never stopped;
- lightweight metadata may record the Restore outcome;
- no raw-based success benchmark is created;
- final confirmation warns that complete raw evidence may be unavailable later.

When saving is enabled, log path creation, writes, synchronization or free-space
failure must change only the evidence status. It must not overwrite the
cfgutil-derived Restore outcome. Incomplete raw evidence cannot become a success
benchmark.

## Trust boundaries

- cfgutil remains the Restore execution engine.
- CaptureModel and RLM remain the only system-log backend.
- Evidence ZIP export remains a user action.
- Unknown or unowned files are protected.
- This architecture does not add a second device scanner or control path.

## Implementation status

```text
BATCH 0 PASS
BATCH 1 IMPLEMENTED_OFFLINE
BATCH 2 IMPLEMENTED_OFFLINE
BATCH 3 IMPLEMENTED_OFFLINE
BATCH 4 IMPLEMENTED_OFFLINE
BATCH 5 IMPLEMENTED_OFFLINE
MINIMAL_WORKBENCH_UI_IMPLEMENTED_OFFLINE
GOLDEN INSERT A/B TRUSTED AND UNCHANGED
RAW SINK POLICY CLOSED
REAL DEVICE OPERATIONS NOT AUTHORIZED
```
