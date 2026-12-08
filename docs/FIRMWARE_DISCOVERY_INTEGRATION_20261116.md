# 1.0.7.3 Firmware Discovery Integration

Date: 2026-11-16

Disposition:

```text
SOURCE_PATCH_VERIFIED
UI_WIP_PRESERVED
FIRMWARE_DISCOVERY_INTEGRATED
FULL_OFFLINE_REGRESSION_PASS
REAL_RESTORE_NOT_EXECUTED
```

## Source identity

```text
base commit         408fdb438bc60f690a8c52c78f74affc4123d654
base tree           d81c2a4b6e3aa7826a04525c8e5bb81322a8f9bc
firmware commit     04078d197c6b36b53344110f90ef2cb09421c382
firmware tree       88eb00a75b630e4c69e29535e6130aa201209462
patch SHA-256       d63119219c7253724d25fd486b462b76c1c2c726200f15732ee4ff197a23b814
patch file count    10
```

The exact patch passed `git apply --check` against the UI worktree before it was
applied. The 11-file UI WIP was first saved independently:

```text
ui-wip-before-firmware-0b53694.patch
SHA-256 26b5a6d9d04a73ad0e54919ab08c4199cc3fcd214089b4bbe304a93e1b80a7da
```

Applying the verified patch did not overwrite that WIP.

## Integrated files

```text
App/Sources/DeviceCapturePrototype/FirmwareLibraryStore.swift
App/Sources/DeviceCapturePrototype/FirmwareRestoreWorkspaceView.swift
App/Sources/DeviceCapturePrototype/L10n.swift
App/Sources/DeviceCapturePrototype/RestoreWorkspaceModel.swift
App/Tests/DeviceCapturePrototypeTests/Batch1RestoreLeaseTests.swift
App/Tests/DeviceCapturePrototypeTests/Batch2FirmwareLibraryTests.swift
App/Tests/DeviceCapturePrototypeTests/Batch2RestoreWorkspaceIntegrationTests.swift
App/Tests/DeviceCapturePrototypeTests/Batch3AttemptLifecycleTests.swift
App/Tests/DeviceCapturePrototypeTests/L10nCoverageTests.swift
App/Tests/DeviceCapturePrototypeTests/RestoreWorkspaceModelTests.swift
```

## Integrated behavior

- explicit user-selected IPSW roots;
- bounded recursive discovery;
- valid, invalid, missing, ambiguous, unreadable and iCloud-placeholder states;
- incomplete scans never mark unobserved indexed files missing;
- legacy temporary test-root entries are isolated from the active default index
  without deleting files;
- persisted root/index recovery and unique-only relocation;
- `FirmwareLibraryEntry.isRestoreEligible` is the only recommendation and launch
  eligibility projection;
- launch-time file identity and BuildManifest revalidation remain mandatory.

The existing UI architecture remains:

```text
one FirmwareLibraryStore
  -> one RestoreWorkspaceModel
  -> one FirmwareRestoreWorkspaceView
```

No second scanner, Restore engine or RLM owner was added.

## UI-line safety corrections

- Fixture mode now forces simulated capture, Mock Helper and a process-isolated
  support root even if only `MRA_UI_FIXTURE` is provided.
- Every UI Fixture now injects the Mock Restore engine and a non-device
  `/usr/bin/true` cfgutil stand-in. A non-Restore fixture cannot reach the real
  cfgutil engine even if its UI is exercised.
- Every UI Fixture also forces the Configurator model onto the process-isolated
  support root with `MockConfiguratorExecutor`, even when
  `MRA_APPLICATION_SUPPORT_ROOT` and `MRA_CONFIGURATOR_SIMULATE` are omitted.
- Once a Restore terminal outcome is recorded, the evidence-finalization phase
  no longer exposes a cancel action and `cancelRestore()` cannot alter the
  terminal task. The pinned bar changes to an explicit non-cancelable
  `finalizing evidence` status until history and RLM cleanup complete.
- The terminal outcome is published immediately after cfgutil returns and
  before raw-log archival. A slow archive can no longer reopen a misleading
  cancel window or delay the known terminal result.
- DFU auto-navigation now treats a fixed Observe port or active user Restore
  preparation as a non-blocking cue and does not force a page switch.
- The “resume automatic navigation” action also restores Observe-port following.
- Resuming automatic navigation clears the stale preparation-context lock while
  preserving the already selected target, IPSW and firmware-library state.
- The unique same-port Restore candidate is presented for user action without
  mutating the pending Restore target or IPSW selection.
- Restore setup remains open during preparation; the compact running layout is
  entered only after the existing state model records a process-launch callback.
  A preflight or raw-sink wait cannot be presented as “Restore running.”
- Restore preparation now uses a bottom safe-area cancel bar so the cancellation
  action remains visible before cfgutil starts.
- The per-run raw-log choice controls the cfgutil raw sink and never starts or
  joins an RLM session.

## GUI verification

The isolated firmware-scan fixture used a dedicated Application Support root and
the Owner-selected Desktop firmware root. The observed result was:

```text
discovered IPSW              6
locally available            4
invalid / unreadable         1
iCloud placeholder           1
legacy fixture entries       0
```

Selecting the invalid archive kept Restore launch disabled and exposed the
BuildManifest error. Selecting the iCloud placeholder kept Restore launch
disabled and exposed the not-downloaded error. Selecting a valid archive showed
its ProductVersion, BuildVersion, validity and compatibility without enabling a
Restore when no DFU/Recovery target existed.

Closing and reopening the isolated App restored the same six indexed entries and
the firmware root. The old 1,278 temporary fixture entries did not return.

The Restore preparation fixture deliberately held the Mock task before cfgutil
was launched. At `920x680` in dark appearance, the pinned cancel bar remained
visible without scrolling. Requesting cancellation through the normal
confirmation path ended the Mock task; no real device command or Restore process
was invoked.

GUI evidence is retained outside the product source tree under:

```text
1.0.7.2_UI_LAB_EVIDENCE_20261116/final-firmware-integration-gui/
```

It includes `920x680` and `1000x720` light/dark firmware views, the firmware menu
with valid/invalid/iCloud states, and the preparation-state pinned cancel bar.

## Offline test result

```text
Batch1RestoreLeaseTests                 17/17 PASS
Batch2FirmwareLibraryTests              22/22 PASS
Batch2RestoreWorkspaceIntegrationTests   7/7 PASS
Batch3AttemptLifecycleTests             15/15 PASS
RestoreWorkspaceModelTests               4/4 PASS
L10nCoverageTests                       12/12 PASS
WorkbenchIntegrationTests               15/15 PASS
WorkspaceLayoutTests                    21/21 PASS
focused combined                       113/113 PASS
full Swift                             667 executed / 2 skipped / 0 failed
Python                                  7/7 PASS
```

The final independent review rerun added two regression tests:

```text
RestoreWorkspaceModelTests               5/5 PASS
WorkspaceLayoutTests                    22/22 PASS
```

The production firmware index was checked before and after the full run:

```text
mtime   unchanged
ctime   unchanged
size    4405
inode   57008931
SHA-256 b1082b5137bc1de33b0693b859da556c5cd1d9df4caab082d8582b2291d0898a
```

## Preserved limitations

- very large single-directory enumeration can still require a transient full
  child array;
- a firmware root containing more than 1,024 IPSW files reports an incomplete
  scan at the explicit per-root limit rather than silently claiming complete
  discovery;
- same-path metadata changes may remain visually stale until refresh, while
  launch-time revalidation still fails closed;
- some dynamic scan-summary composition remains Chinese;
- real DFU, Reboot, Recovery, Restore, Revive, Helper replacement and real RLM
  sessions were not executed;
- this offline QA is not Gatekeeper distribution approval.
