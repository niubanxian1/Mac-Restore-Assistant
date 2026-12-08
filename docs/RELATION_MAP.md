# Relation Map — Restore Persistence

Batch 1/3 runtime path:

```text
DeviceControlModel.applyObservationResult
  -> ObservationHeartbeatChannel.latest
     -> RestoreWorkspaceModel heartbeat projection
        -> browsePortScope / selectedTargetID
        -> PendingRestoreAttempt
           (unique task/attempt IDs, frozen target, ECID, port, IPSW and policy)
           -> fresh-success validation
           -> launch-time IPSW revalidation
           -> RestoreRLMCoordinator.prepare
           -> final launch-permission check
           -> CfgutilRestoreEngine.run
              -> second permission check immediately before Process.run
              -> monotonic launch / exit / both-stream EOF evidence
              -> RestoreOutputParser terminal causality
        -> RestoreHistoryStore
           -> bounded history and source-filtered statistics
           -> read-only FirmwareUsageRecord provider
```

Batch 2 firmware path:

```text
user selects IPSW / directory
  -> FirmwareLibraryStore
     -> IPSWMetadataReader (bounded Manifest + Darwin stat)
     -> persisted schema-v1 index
  -> FirmwarePreferencesStore
     -> LastSelectedFirmware (manual selection only)
     -> global/model defaults and recent-use references
  -> FirmwareRecommendationEngine
     -> ModelFamilyKey / HardwareBindingKey
     -> manual -> model default -> global default
        -> compatible recent use -> compatible previous selection
        -> no forced local fallback
  -> RestoreWorkspaceModel
     -> manual selection remains authoritative until a contract reset action
     -> selected IPSW identity frozen into PendingRestoreAttempt
     -> on real process launch only:
        LastUsedFirmware + bounded recent-use record
```

Launch revalidation path:

```text
fresh heartbeat check
  -> re-read selected IPSW stat identity and bounded Manifest digest
  -> compare with identity frozen at user confirmation
  -> re-evaluate metadata and hardware compatibility
  -> continue to RLM preparation only when valid
  -> existing final launch-permission check
  -> Process.run
```

Batch 3 history remains the trusted-success and duration source. It no longer
substitutes for `LastUsedFirmware`; a launched request that later fails or is
canceled can appear in recent use while still never becoming trusted success.
Only a complete `.nativeV1703Verified` success can enter trusted statistics or
success benchmarks.

Preference resolution:

```text
persisted FirmwareReference
  -> single FirmwareReferenceResolver
  -> exact entry ID or unique full file identity
  -> access/missing/modified/invalid/cloud state
  -> FirmwareLibraryStore.revalidateReference
     -> current stat identity + bounded BuildManifest
  -> model/global default usable only if current target is not incompatible
  -> recent/previous candidate requires explicit compatible status
```

Any configured higher-priority default with an anomaly blocks silent fallback
to a different file. A current manual selection can still be reviewed and used
according to the existing launch validation.

Restore progress:

```text
CfgutilRestoreEngine snapshot
  -> RestoreOutputParser: Step-local fraction only
  -> RestoreTaskSnapshot.stageFraction
  -> RestoreStageProgressView
     -> current stage + Step-local percentage when finite
     -> overall progress ALWAYS unknown while running
     -> terminal state comes only from RestoreOutcome
```

`FirmwareRestoreWorkspaceView` reads the same Attempt to show the frozen port and
ECID and routes preparation and running cancellation through one
`cancelRestore()` action. `lastCompletedTaskSnapshot` is display/history only
and never supplies a new Restore target.

Batch 4 persistence path:

```text
FirmwareRestoreWorkspaceView
  -> RestoreWorkspaceModel
     -> PendingRestoreAttempt
        -> frozen RestoreRawPersistencePolicy
        -> RestoreHistoryStore
        -> RestoreRLMCoordinator
           -> manual CaptureModel session (reuse/read-only link)
           -> Restore-owned CaptureModel session (only when save is requested)
        -> CfgutilRestoreEngine
           -> parser in memory (always)
           -> disabled sink: no filesystem writes
           -> persist sink: local Staging + write/sync/close result
        -> RestoreLogRetentionManager
           -> verified hidden-incomplete copy + manifest
           -> same-volume no-overwrite publication
           -> retention manifest / trusted baselines / Session protection
```

Independent dependencies:

- `LogWorkspacePreferences.autoMonitorEnabled` controls auto-monitor independent
  of save policy.
- `RestoreRawPersistenceSettings.autoSaveRestoreRawLogs` decides the default for
  a new per-Restore save choice and defaults to false.
- Manual CaptureModel controls and explicit raw/ZIP export are unchanged.
- Restore outcome depends on cfgutil exit, independent stream EOF and parsed
  terminal evidence, not on raw file creation.
- Lightweight history records an evidence status but never embeds raw bytes.
- Raw sink policy, storage publication and retention remain independent from
  Restore outcome and from manual RLM ownership.
- The firmware index stores no IPSW bytes and references user files in place.
- `BuildManifest.plist` SHA-256 never substitutes for an optional whole-file
  SHA-256.

Batch 5 adds one settings-only relationship:

```text
ContentView Settings
  -> ConfiguratorStorageReadOnlyView
     -> ConfiguratorStorageScanner
        -> exact Configurator root discovery
        -> bounded read-only filesystem traversal
        -> exact running-process-name observation
     -> existing ConfiguratorSettingsView for reset preferences
```

The scanner has no deletion API and does not modify `ConfiguratorResetModel`,
device-control state, Restore state or RLM capture.

Minimal Workbench UI relationship:

```text
MinimalWorkbenchView
  -> DeviceControlModel
     -> selectedLiveKey = Control target
     -> physical ports, Helper-derived control availability, calibration lamp
     -> performDFU / performReboot / performRecoveryMode (unchanged)
     -> DFUObservationWatch
        -> settled DFU_CONFIRMED evaluation
        -> DFUConfirmationProjection (UI-only notification)
           -> DFUAutoNavigationCoordinator
              -> active workspace change only

MinimalWorkbenchView
  -> PortDeviceWorkspaceModel
     -> Observe target (follow Control or fixed port)
     -> PanoramaViewModel (single App-level owner)

MinimalWorkbenchView
  -> RestoreWorkspaceModel
     -> independent Browse/Locked Restore target and PendingRestoreAttempt

MinimalWorkbenchView
  -> WorkbenchAppearancePreferences
     -> visual materials and motion only
```

The UI can read all three target domains but may mutate only the domain tied to
the explicit user action. A DFU confirmation can change `workspaceTab`; it
cannot select another Control port, alter the Observe target or overwrite a
Restore lock.

Protected data:

- existing raw logs;
- manual RLM sessions;
- evidence ZIPs;
- unknown or unowned historical files.

No component in this map may become a prerequisite for device control or Enter
DFU.
