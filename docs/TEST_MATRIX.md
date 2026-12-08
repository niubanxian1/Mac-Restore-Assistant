# Test Matrix — Optional Restore Raw Persistence

| Batch 1 / Batch 2 contract | Evidence layer | Current result |
|---|---|---|
| Golden A/B exact bytes and frozen slices | external Scope Gate v5 | PASS: approved hashes, no slice drift |
| Stable success refreshes heartbeat without outer model publication | Swift | PASS |
| Failure cannot publish successful heartbeat | Swift | PASS |
| Heartbeat and devices are one observation round | Swift | PASS |
| No new success heartbeat expires after three monotonic seconds | Swift | PASS |
| Active Restore lease exists before first await | Swift `L-01` | PASS |
| Duplicate start rejected | Swift `L-02` | PASS |
| Target, ECID, port and IPSW frozen | Swift `L-03` | PASS |
| Browse-port switch cannot redirect active target | Swift `L-04` | PASS |
| Missing/changed target cannot launch | Swift `L-05` | PASS |
| Stale heartbeat timeout cannot launch | Swift `L-06` | PASS |
| Cancel during heartbeat wait cannot launch | Swift `L-07` | PASS |
| Cancel during RLM preparation cannot launch | Swift `L-08` | PASS |
| Engine final permission check blocks process start | Swift `L-09` | PASS |
| Running cancellation preserves graceful path | Swift `L-10` | PASS |
| Old attempt cannot clear a new lease | Swift `L-11` | PASS |
| Active state and IDs remain continuous | Swift `L-12` | PASS |
| Browse-port switch clears stale pending fields; multi-target never auto-selects | Swift `P0-01` | PASS |
| Frozen control/Enter DFU regression | full Swift suite | PASS |
| Gate mechanism and real product gate | Python | 13/13 PASS and product PASS |
| Library add-file/add-directory/persistence/restart recovery | Swift L1 | PASS |
| Same path/inode deduplication and same-name/different-Manifest separation | Swift L1 | PASS |
| Missing file plus unique relocation and multi-candidate ambiguity | Swift L1 | PASS |
| Indexing never computes whole-file SHA-256 | Swift L1 | PASS |
| Darwin size/mtime/ctime/replacement identity | Swift L1 | PASS |
| BuildManifest SHA-256 separated from optional whole-file SHA-256 | Swift L1 + model | PASS |
| ModelFamilyKey / HardwareBindingKey separation | Swift L1 | PASS |
| Tier 1-4, unknown identity, missing BuildIdentity, manual lock and numeric ordering | Swift L1 | PASS |
| Moved/deleted/replaced IPSW blocks `Process.run()` at launch | Swift L1/L2 mock | PASS |
| Batch 1 lease/cancel and both original objectWillChange dedup tests | Swift regression | PASS |

Batch 2 focused and full-suite raw logs are stored in the external evidence
directory. Real-device, GUI, and real Restore behavior remain outside this
offline matrix.

## Batch 3 offline evidence

| Contract | Evidence | Current result |
|---|---|---|
| Attempt exists before first await and freezes target/policy | `Batch3AttemptLifecycleTests` | PASS |
| Second start blocked and browse-port switch cannot redirect | `Batch3AttemptLifecycleTests` | PASS |
| Cancel during heartbeat/RLM preparation prevents launch | Batch 1 `L-07/L-08` and Batch 3 mock | PASS |
| Final permission is checked twice and revoked launch is blocked before `Process.run()` | `Batch3TimingOutcomeTests` | PASS |
| Old callbacks cannot clear a newer Attempt | Batch 1 `L-11` and Batch 3 | PASS |
| Active state persists through history write | `Batch3AttemptLifecycleTests` | PASS |
| `processLaunched` only appears after successful launch | `Batch3TimingOutcomeTests` | PASS |
| Runtime uses monotonic exit minus launch across ±3600s wall jumps | `Batch3TimingOutcomeTests` | PASS |
| First activity, exit, both EOF and outcome remain separate | `Batch3TimingOutcomeTests` | PASS |
| Strict success, failure-before-cancel, independent failure, cancellation and UNKNOWN | `Batch3TimingOutcomeTests` + parser regression | PASS |
| History create/reload, concurrent write, idempotence and schema v1 | `Batch3RestoreHistoryStoreTests` | PASS |
| Unknown schema/corrupt file is not overwritten | `Batch3RestoreHistoryStoreTests` | PASS |
| Four outcomes and trusted-only duration statistics | `Batch3RestoreHistoryStoreTests` | PASS |
| Serialized history contains no raw body | `Batch3RestoreHistoryStoreTests` | PASS |
| Only native verified success reaches firmware usage | `Batch3RestoreHistoryStoreTests` | PASS |
| Auto-save defaults off and remains independent from auto-monitor | `Batch3RLMPersistencePolicyTests` | PASS |
| Save not requested starts no Restore-owned RLM | `Batch3RLMPersistencePolicyTests` | PASS |
| Manual RLM is not stopped or claimed as Restore-owned | `Batch3RLMPersistencePolicyTests` | PASS |
| Owned RLM finalization occurs only after a terminal state | `Batch3RLMPersistencePolicyTests` | PASS |
| Per-run save control does not claim Batch 4 raw sink is complete | model test + source inspection | PASS |
| Original objectWillChange publication dedup remains unchanged | full Swift regression | PASS |
| Swift all bundles | 21 + 36 + 497 | 554 executed / 2 skipped / 0 failed |
| Python identity tests | `python-final.log` | 7/7 PASS |
| Scope Gate mechanism | `scope-gate-matrix.log` | 13/13 PASS |
| Real product Gate and frozen Golden slices | `scope-gate-real-post-commit.json` | PASS |

Batch 3 added 37 test methods. `LogWorkspaceModels.swift` remains unchanged
because the frozen Scope Gate v5 allowlist does not admit it; the independent
default-off switch lives in the approved `RestoreHistoryStore.swift` surface.

## Batch 4 offline evidence

Batch 4 adds 42 test methods covering the optional raw sink, write integrity,
verified publication, retention protection, evidence-export registration and
cleanup revalidation.

| Contract | Evidence | Current result |
|---|---|---|
| Save off creates no raw file, Staging directory or hidden copy | `Batch4RawPersistenceTests`, `Batch3AttemptLifecycleTests.testBatch4SaveDisabledDoesNotCreateStagingDirectory` | PASS |
| Save off preserves SUCCESS/FAILURE/CANCELED/UNKNOWN and cancellation | `Batch4RawPersistenceTests` | PASS |
| Directory, stdout write, synchronize and close faults cannot rewrite Restore success | `Batch4RawPersistenceTests` | PASS |
| Archive failure cannot rewrite Restore outcome | `Batch3AttemptLifecycleTests.testBatch4ArchiveFailureDoesNotRewriteRestoreOutcome` | PASS |
| Safe publication copies, verifies size/SHA-256, writes a manifest and never overwrites | `Batch4ArchiveTests` | PASS |
| Directory sync full/standard/unsupported/failed is recorded honestly; degraded sync retains Staging | `Batch4ArchiveTests` | PASS |
| Published-without-index is recovered; incomplete directories are ignored | `Batch4ArchiveTests` | PASS |
| Missing required raw fails before publication | `Batch4ArchiveTests` | PASS |
| Two baselines per model, locks occupy slots and failed candidates cannot replace old evidence | `Batch4RetentionCleanupTests` | PASS |
| Manual archive lock persists across restart | `Batch4RetentionCleanupTests` | PASS |
| RLM Session protection follows any failure and unknown history is `PROTECTED_UNKNOWN` | `Batch4RetentionCleanupTests` | PASS |
| Successful evidence export stores dev/inode/size/digest and restores protection | `Batch4RetentionCleanupTests` | PASS |
| Storage catalog protects evidence, history, staging, baseline and unknown RLM data | `Batch4RetentionCleanupTests` | PASS |
| Cleanup requires confirmation, rejects symlink/root escape, detects TOCTOU and deduplicates inode | `Batch4RetentionCleanupTests` | PASS |
| Schema-v2 history reads schema v1 and migrates on the next write | `Batch3RestoreHistoryStoreTests` | PASS |
| Original objectWillChange publication dedup remains unchanged | two `MRA106PresentationTests` | PASS |
| Full Swift bundles | 539 Device + 21 Helper + 36 acceptance | 596 executed / 2 skipped / 0 failed |
| Python identity | `python-final.log` | 7/7 PASS |
| Scope Gate mechanism | `scope-gate-matrix-post-review.log` | 13/13 PASS |
| Real product Gate and frozen Golden slices | final Gate artifact | PASS |
| Path, threshold and retention settings persist | `LogWorkspaceTests` and `testRawPolicyThresholdsAndRetentionPersist` | PASS |

Current state:

```text
RAW SINK POLICY CLOSED
BATCH 4 IMPLEMENTED_OFFLINE
```

## Batch 5 offline evidence

Batch 5 adds 27 test methods:

| Contract | Evidence | Current result |
|---|---|---|
| Readable, missing, empty, EPERM and EACCES roots stay distinct | `Batch5ConfiguratorStorageTests` | PASS |
| Partial readable directories preserve known usage; protected-only and mixed-failure totals remain unknown rather than zero | `Batch5ConfiguratorStorageTests` | PASS |
| Vendor-prefixed exact process paths match; legacy short paths remain bounded aliases; same-name `/tmp`, case variants, near-prefix, suffix and substring lookalikes do not match | `Batch5ConfiguratorStorageTests` | PASS |
| Reference Lab, Blueprints and IPSW entries are excluded | `Batch5ConfiguratorStorageTests` | PASS |
| Synthetic files remain after a scan | `Batch5ConfiguratorStorageTests` | PASS |
| Directory changes and unexpected failures remain visible | `Batch5ConfiguratorStorageTests` | PASS |
| Opening a directory after replacement by a symlink is rejected | `testOpeningDirectoryAfterSymlinkReplacementIsRejected` | PASS |
| An already-open directory descriptor remains confined after its parent path is replaced by a symlink | `testOpenedDirectoryDescriptorDoesNotFollowLaterPathSwap` | PASS |
| Root discovery uses case-sensitive exact names, has bounded entry/root streams, and excludes same-name files, symlinks and near-name lookalikes | `Batch5ConfiguratorStorageTests` | PASS |
| Depth and entry budgets stop traversal at their configured bounds | `Batch5ConfiguratorStorageTests` | PASS |
| Plan B version/build metadata and preserved bundle ID | `Batch5ConfiguratorStorageTests` | PASS |
| Configurator cleanup action remains disabled and no deletion code exists | `Batch5ConfiguratorStorageTests` | PASS |
| New read-only strings translate in all supported UI languages | `L10nCoverageTests` | PASS |
| Four carrying groups after fixture synchronization | `Batch1RestoreLeaseTests` 17, `Batch3AttemptLifecycleTests` 15, `RestoreWorkspaceModelTests` 3, `Batch4ArchiveTests` 11 | 46/46 PASS |
| Full Swift regression | Helper 21 + acceptance 36 + main 610 | 667 executed / 2 skipped / 0 failed |

The original high-load run is retained as failure evidence. Normal-load reruns
isolated a test-fixture defect: a success path published one heartbeat before a
slow asynchronous mock preparation and did not model the production loop's
continued successful observation. The fixture now republishes after mock
preparation; no production lease, freshness threshold, wait or assertion was
changed. The negative stale, missing, failed, canceled, duplicate-start and
port-isolation tests still withhold a fresh success heartbeat.

## Minimal Workbench UI integration

| Contract | Evidence | Current result |
|---|---|---|
| Existing business models retain one owner and the UI uses projection/immediate commands | `WorkspaceLayoutTests`, source relationship map, full regression | PASS |
| Left Control port, Observe port and Restore lock remain independent | existing Batch 1/3/4 isolation tests plus `WorkspaceLayoutTests` | PASS in focused UI run |
| Three buttons remain visible and keep existing call paths | `WorkspaceLayoutTests.testLeftControlColumnScrollsAtCompactWindowHeight`, GUI QA | focused PASS; GUI rerun required |
| Enter DFU adds no online/ECID gate | existing `ActionLifecycleTests`, `SendPathRegressionTests` | PASS in final full run |
| Settled DFU confirmation projects exactly once | `DFUObservationWatchTests.testUI01_ConfirmedEvaluationProjectsExactlyOnce` | PASS in prior focused run |
| Active DFU end-to-end reaches navigation decision through observation frames | `WorkbenchIntegrationTests.testDFUObservationProjectionDrivesNavigationEndToEnd` | PASS in prior full run |
| Old, duplicate, wrong-port and paused events do not force navigation | `WorkbenchIntegrationTests` | PASS in prior full run |
| User tree selection pauses auto navigation | `WorkspaceLayoutTests.testUserTreeSelectionPausesDFUAutoNavigation` | PASS in final focused rerun |
| Appearance defaults to Precision + Balanced, becomes Custom after manual changes, persists and resets | `WorkbenchIntegrationTests` | PASS in prior full run |
| Visual preferences cannot enter control/Restore/RLM decisions | source boundary review and relationship map | implemented; independent review required |
| System Reduce Motion/Transparency/Increase Contrast and zero motion degrade presentation only | `WorkspaceLayoutTests`, GUI QA | focused structure PASS; final GUI evidence required |
| Five supported languages cover core Workbench labels and action names | `LanguageRenderingRegressionTests`, `L10nCoverageTests` | PASS in final full run |

## 1.0.7.3 firmware discovery integration

The verified 10-file firmware patch was applied after a SHA-256 and target-file
identity check. The existing UI navigation and fixture-isolation WIP remained in
place.

| Contract | Evidence | Current result |
|---|---|---|
| Recursive scan, depth/entry/IPSW limits and incomplete-scan missing-state protection | `Batch2FirmwareLibraryTests` | 22/22 PASS |
| Valid, invalid, unreadable and iCloud-placeholder states are separated | `Batch2FirmwareLibraryTests` | PASS |
| Legacy 1,278 temporary fixture entries are isolated from the active user view | `testLoadingLibraryIgnoresLegacySystemTemporaryTestRoot` | PASS |
| Index persistence, rename relocation and restart recovery | `Batch2FirmwareLibraryTests` | PASS |
| Invalid or cloud-placeholder entries cannot launch Restore or enter recommendation | `Batch2RestoreWorkspaceIntegrationTests` | 7/7 PASS |
| Launch-time IPSW identity and BuildManifest revalidation remain present | `Batch2RestoreWorkspaceIntegrationTests` | PASS |
| UI fixture mode forces mock Helper, simulated capture and isolated support storage | `WorkbenchIntegrationTests.testUIFixtureRuntimePolicyFailsClosedForHelperLoggingAndStorage` | PASS |
| UI fixture mode forces a mock Configurator executor and isolated Configurator home even without a separate Configurator simulation flag | `WorkspaceLayoutTests.testUIFixtureForcesConfiguratorSimulation` | PASS |
| Raw-log choice does not start or join RLM | `RestoreWorkspaceModelTests.testRawSaveRequestDoesNotStartOrJoinRLMButCfgutilStillRuns` | PASS |
| A terminal Restore outcome cannot be canceled while history/RLM evidence is finalizing | `RestoreWorkspaceModelTests.testTerminalOutcomeDuringEvidenceFinalizationCannotBeCanceled` | PASS |
| Real production firmware index is unchanged by the test run | external before/after stat and SHA-256 evidence | PASS |

Final candidate status must use the fresh full Swift log, Python result, Scope
Gate, independent review, firmware-index-integrity evidence and GUI evidence
recorded with the delivered App.

## 1.0.8 RC2 firmware preferences, progress and accessibility

| Contract | Evidence | Current result |
|---|---|---|
| Last selected persists separately from Last used | `FirmwarePreferencesTests.testPreferencesPersistAcrossRestartWithoutMixingLastSelectedAndLastUsed` | FOCUSED PASS |
| Recent use is bounded, deduplicated and model-scoped | `testRecentUseListIsBoundedDeduplicatedAndModelScoped` | FOCUSED PASS |
| Corrupt preferences stay untouched until explicit backed-up reset | `testUnreadablePreferencesRemainUntouchedUntilExplicitBackupAndReset` | FOCUSED PASS |
| Reset write failure restores the blocked state and preserves the recovery path | `FirmwarePreferencesTests.testResetWriteFailureRestoresBlockedStateAndPreservesRecoveryPath` | FOCUSED PASS |
| Mixed-case model keys resolve to one normalized identity; conflicting variants block writes | `FirmwarePreferencesTests.testMixedCasePersistedModelKeyUsesTheNormalizedModelIdentity`, `testConflictingCaseVariantsOfModelDefaultsBlockWritesWithoutOverwriting` | FOCUSED PASS |
| Available, modified, missing, cloud-only and invalid references remain distinct | `testReferenceResolverDistinguishesAvailableModifiedMissingCloudAndInvalid` | FOCUSED PASS |
| In-place firmware content change is detected by preference revalidation | `Batch2FirmwareLibraryTests.testPreferenceReferenceRevalidationDetectsInPlaceContentChange` | FOCUSED PASS |
| Model default outranks global default; current manual selection outranks both | `Batch2RestoreWorkspaceIntegrationTests.testModelDefaultPrecedesGlobalDefaultAndCurrentManualSelectionWins` | FOCUSED PASS |
| A compatible previous manual selection can resume preparation | `testLastSelectedCompatibleFirmwareCanResumeAutomaticPreparation` | FOCUSED PASS |
| An unavailable configured default does not silently choose another firmware | `testInvalidDefaultDoesNotSilentlyFallBackToAnotherFirmware` | FOCUSED PASS |
| Last used is recorded only after a real process-launch observation | `testLastUsedIsRecordedOnlyAfterCfgutilActuallyLaunches` | FOCUSED PASS |
| Preference changes during Restore cannot replace the locked IPSW or target | `testChangingPreferencesDuringRestoreDoesNotReplaceLockedIPSWOrTarget` | FOCUSED PASS |
| Local newest firmware is not auto-selected without a reliable preference | `testDirectoryScanDoesNotAutoPickLocalNewestWithoutReliablePreference` | FOCUSED PASS |
| Unknown model ignores model defaults; generic labels never become model keys | `Batch2FirmwareRecommendationTests` | FOCUSED PASS |
| 0%, 49.5%, 100% without terminal, invalid and preparation states remain truthful | `RestoreStageProgressTests`, `RestoreOutputParserTests` | FOCUSED PASS |
| Step changes clear old Step-local fractions; 100% is not success | `RestoreOutputParserTests` | FOCUSED PASS |
| StepComplete clears the old fraction and presents completion without inventing overall progress | `RestoreOutputParserTests.testStepCompleteClearsTheCompletedStepFraction`, `RestoreStageProgressTests.testCompletedStepDoesNotKeepShowingItsPreviousFraction` | FOCUSED PASS |
| A fraction without a Step context is not displayed | `RestoreStageProgressTests.testFractionWithoutStageContextRemainsUnknown` | FOCUSED PASS |
| macOS accessibility values are explicitly read-only and expose a settings deep link | `WorkbenchIntegrationTests`, `FirmwarePreferencesTests` | FOCUSED PASS |
| New core preference/accessibility strings localize in five languages | `LanguageRenderingRegressionTests` | PASS |
| Full Swift suite | `Evidence/tests/rc2-signoff-20261116T200448/swift-full.log` | 706 executed / 2 skipped / 0 failed |
| Python identity suite | `Evidence/tests/rc2-signoff-20261116T200448/python.log` | 7/7 PASS |
| Scope Gate against `ddf7b52..706-test WIP` | `Evidence/tests/rc2-signoff-20261116T200448/current-scope-gate.json` | PASS / frozen hits 0 |
| GUI, frozen drift and release signing | final evidence bundle | GUI / SIGNING PENDING |
