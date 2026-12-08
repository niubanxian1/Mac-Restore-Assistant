# Flow Map — Optional Restore Raw Persistence

## Batch 3 Restore lifecycle

```text
user confirms Restore
  -> synchronously create one PendingRestoreAttempt
  -> freeze task/attempt IDs, target, ECID, physical port, IPSW and raw policy
  -> wait for a fresh successful heartbeat from the existing observer
  -> verify same-round ECID, mode, port and hardware identity
  -> verify selected IPSW and compatibility are unchanged
  -> call RLM prepare with the frozen saveRequested policy
  -> re-check attempt ID and launch permission after every wait
  -> process launch
  -> record process exit and both-stream EOF independently
  -> classify parser/exit/signal evidence as SUCCESS, FAILURE, CANCELED or UNKNOWN
  -> write lightweight history while the Attempt remains active
  -> release only the matching Attempt
```

## Batch 2 firmware discovery and recommendation

```text
user selects one IPSW or a firmware directory
  -> FirmwareLibraryStore recursively indexes bounded local .ipsw candidates
  -> classify available, invalid, unreadable and iCloud-not-downloaded entries
  -> an incomplete scan cannot mark unobserved entries missing
  -> bounded Manifest metadata and stat identity are persisted atomically
  -> duplicate/path state is reconciled without moving or deleting user files
  -> moved entries are rebound only on one exact relocation match
  -> RestoreWorkspaceModel builds target compatibility for each available entry
  -> FirmwarePreferencesStore supplies global/model defaults and recent use
  -> FirmwareRecommendationEngine applies:
       current manual -> model default -> global default
       -> compatible recent use -> compatible previous selection
       -> otherwise no automatic candidate
  -> UI shows source, trust, compatibility, preference anomaly and basis
```

An unknown or port-history-only target can use only an explicit valid,
non-conflicting global default and is marked unverified/manual. Manual selection
is not overwritten by background refresh. `27.10` sorts above `27.9`.

Preference persistence and recent-use flow:

```text
explicit manual firmware selection
  -> FirmwarePreferencesStore.recordSelection
     -> LastSelectedFirmware

cfgutil Process.run succeeds
  -> existing CfgutilRestoreEngine processLaunched snapshot
  -> RestoreWorkspaceModel first-launch observation
  -> FirmwarePreferencesStore.recordUsed
     -> LastUsedFirmware
     -> bounded model-scoped recent uses

selection / execution never occur from:
  - clicking a file
  - creating a pending Attempt
  - reaching 100% in a stage
  - opening Firmware and Restore
```

Default resolution flow:

```text
selected target has verified model key
  -> model default reference, if configured
  -> otherwise global default reference
  -> shared reference resolver:
       available / missing / modified / invalid / unreadable / iCloud
  -> current file identity + BuildManifest revalidation
  -> compatibility evaluation for this target
  -> compatible or explicitly unverified candidate may enter preparation
  -> incompatible or unavailable higher-priority default remains an anomaly
     and is not silently replaced
```

## RC2 Restore progress

```text
cfgutil raw output
  -> RestoreOutputParser
     -> Type=Step resets Step-local fraction
     -> Progress only when finite and 0...1
     -> -1 sentinel clears the numeric value
     -> StepComplete does not change Restore outcome
  -> RestoreTaskSnapshot.stageFraction
  -> RestoreStageProgressView
     - current stage name
     - current stage percentage
     - overall progress: unknown
     - terminal status only after existing outcome confirmation

0% / 49.5% / 100% with no success summary
  -> still UNKNOWN Restore outcome

cfgutil terminal returned
  -> freeze outcome before log/history finalization
  -> no cancellation
  -> evidence/log failure cannot rewrite Restore result
```

## Batch 2 launch revalidation

```text
user confirms Restore
  -> existing Batch 1 lease is created before the first await
  -> fresh successful heartbeat and frozen target are checked
  -> selected IPSW is stat/Manifest revalidated against the frozen identity
  -> metadata and hardware compatibility are recomputed
  -> mismatch, missing file, invalid Manifest or incompatibility stops before RLM/Process.run
  -> unchanged IPSW continues through the existing RLM preparation and launch-permission path
```

Restore raw persistence and RLM remain separate:

```text
per-run Restore raw toggle
  -> cfgutil stdout/stderr raw sink only
  -> never starts or claims ownership of an RLM session

existing manual RLM recording
  -> observed read-only by Restore
  -> never stopped or reclassified by the raw toggle
```

At every suspension return, a mismatched attempt is stale and cannot mutate the
new task. A browse-port switch during the lease changes only the visible target
projection. When no task is active, changing the browse port clears the previous
target and firmware-derived state before considering exactly one new target.

## Batch 4 save disabled policy

```text
user confirms Restore
  -> snapshot and IPSW checks
  -> saveThisRun = false
  -> no Restore-owned CaptureModel start
  -> manual RLM, if already recording, remains user-owned and is not stopped
  -> cfgutil lifecycle and cancellation remain unchanged
  -> live status and cancellation unchanged
  -> terminal result and lightweight history recorded
  -> cfgutil chunks enter the bounded parser only
  -> no attempt directory, raw file, Staging directory or hidden copy exists
  -> UI states that the complete raw log was not saved
```

## Batch 4 save enabled policy

```text
user confirms Restore
  -> saveThisRun = true
  -> prepare a Restore-owned or reused RLM session through existing rules
  -> keep ownership and finalization separate from cfgutil outcome
  -> parser consumes buffered output
  -> local Staging receives independent stdout/stderr writes
  -> sync/close integrity is independent from cfgutil outcome
  -> complete Staging is copied into a hidden incomplete directory
  -> copy size/SHA-256 and manifest are verified
  -> directory sync level is recorded
  -> same-volume no-overwrite rename publishes
  -> only then may retention index and two-slot trusted baselines update
  -> evidence ZIP remains a separate explicit user action
```

## Manual RLM already recording

```text
manual CaptureModel session
  -> Restore may link only to the observed time window
  -> ownership remains MANUAL_USER_OWNED
  -> Restore never stops or reclassifies the session
```

## Evidence package

Raw persistence never automatically creates an evidence ZIP. The user must
explicitly invoke the existing export action after evidence is finalized.

## Configurator read-only storage inventory

```text
Settings > Apple Configurator
  -> read-only refresh button
  -> exact whitelisted root discovery
     -> Group Containers/K36BKF7T3D.group.com.apple.configurator
     -> Library/Containers/com.apple.configurator*
     -> matching Configurator entries under Darwin user cache/temp only
  -> streaming discovery/traversal with depth and entry budgets
  -> no-follow directory open plus device/inode continuity checks
  -> exclusions and permission-aware status
  -> case-sensitive exact Configurator-bundle process-path observations
  -> UI shows complete / empty / missing / permission-limited / partial / failed
  -> cleanup action stays disabled: 待白名单核验授权
```

The flow contains no delete, move, write, privilege escalation or device-control
operation. It is separate from Restore raw-log storage and cleanup.

## Minimal Workbench active DFU workflow

```text
user selects a physical port in the left Control sidebar
  -> DeviceControlModel selects/freezes the existing controller + PortNumber + RID
  -> UI arms DFUAutoNavigationCoordinator with that Control port
  -> user presses Enter DFU
  -> existing frozen DFU sequence sends without an online/ECID precondition
  -> existing DFUObservationWatch evaluates settled observations
  -> only a settled DFU_CONFIRMED result is projected to UI
  -> coordinator accepts it only when:
       - operation is newer than the arm time
       - observed physical port equals the active Control port
       - the same operation has not already been handled
  -> if user context is safe: switch to Firmware and Restore and select the
     same port for browse/firmware preparation
  -> otherwise: show a non-blocking cue with an explicit open action
  -> no Restore, Revive, raw persistence or RLM starts automatically
```

User-owned tree selection, a fixed Observe port, another workspace, Restore
activity, selected firmware, Settings and Configurator inventory all prevent
automatic navigation. The user can explicitly resume auto-follow.

## Minimal Workbench theme switch

```text
Settings > Appearance and Motion
  -> mutate persisted visual/motion values
  -> observe live material and motion token change
  -> no DeviceControlModel, PanoramaViewModel, RestoreWorkspaceModel,
     CaptureModel, Helper, calibration or firmware object is recreated
```
