# 1.0.7.2 Minimal Workbench UI Lab

Date: 2026-11-16

## Disposition

```text
FINAL_SOURCE_BASELINE_VERIFIED
SINGLE_WINDOW_UI_CANDIDATE_IMPLEMENTED
FORMAL_PRODUCT_CANDIDATE_UNCHANGED
REAL_DEVICE_OPERATIONS_NOT_AUTHORIZED
```

This worktree is an independent UI integration candidate based on the final
1.0.7.2 product commit. It is not the formal product candidate and does not
replace its App, ZIP, signature or release identity.

## Baseline

```text
base commit  408fdb438bc60f690a8c52c78f74affc4123d654
base tree    d81c2a4b6e3aa7826a04525c8e5bb81322a8f9bc
UI branch    codex/1.0.7.2-ui-lab
```

The base product worktree remained clean. `Models.swift`, `mra-helper`,
`direct_rid_dfu` and the frozen control/backend paths retain their baseline
content.

## User-visible outcome

- One native macOS main window with a stable left Control sidebar.
- Physical-port selection is followed by a compact Control-port detail pane.
- Enter DFU is the single primary row; Reboot Device and Enter Recovery share a
  compact secondary row. Every action retains a text label and full hit area.
- Helper authorization and host calibration are real model-backed status lamps
  fixed at the bottom of the sidebar.
- The right side directly embeds the existing complete Port and Device,
  Firmware and Restore, and RLM Logs workspaces.
- Observe-port following is independent from the left Control port and the
  locked Restore target.
- Only a settled, one-shot DFU confirmation projection armed by the user's
  Enter DFU action may navigate to Firmware and Restore. A current-port check,
  user pause, fixed Observe target, Restore/firmware context, tree selection,
  Settings or Configurator inventory suppresses automatic navigation.
- Restore preparation keeps the target/IPSW form and a visible cancel action.
  Only a confirmed running cfgutil process switches to the compact locked-task
  layout with a bounded in-memory output tail. The raw toggle never starts RLM.
- Appearance and Motion settings persist versioned visual preferences with
  Precision Graphite + Balanced as the candidate default. Launch-only QA
  overrides are not persisted.
- DFU auto-navigation presents the unique same-port Restore candidate without
  mutating the user's pending target or IPSW selection.
- The verified 1.0.7.3 firmware-discovery patch is integrated behind the same
  `RestoreWorkspaceModel` and `FirmwareLibraryStore`: explicit roots, bounded
  recursive discovery, iCloud/unreadable/invalid separation, legacy temporary
  entry isolation, index recovery and unified Restore eligibility.
- Fixture mode fails closed to simulated capture, Mock Helper and a
  process-isolated support directory even when only `MRA_UI_FIXTURE` is set.
  Its Configurator panel uses the same isolated root and a mock executor.

## Visual system

- System font, SF Symbols, native buttons, materials, sheets and controls.
- Precision Graphite default with restrained blue/teal state accents.
- Liquid Glass and Spatial Pro remain selectable research directions.
- Continuous breathing and particle effects are off by default.
- Only pointer-local highlights and a maximum 1.6-degree port-row tilt are used;
  both disappear with Reduce Motion or zero motion.
- Reduce Transparency uses opaque surfaces. Increase Contrast strengthens
  separators and focus edges.
- No continuously running full-window renderer is present in the default theme.

## Safety boundaries

- No second device observer, Restore engine or RLM owner.
- No change to Enter DFU send conditions, RID/ECID routing, Helper authority,
  port calibration semantics, cfgutil lifecycle or RLM ownership.
- No automatic Restore, Revive, raw persistence or RLM start after DFU
  navigation.
- A terminal Restore outcome is immutable while evidence finalization continues;
  that phase shows no cancel action.
- Theme and motion values are presentation-only.
- All candidate QA uses isolated Application Support and Mock Helper/events.
- Real DFU, Reboot, Recovery, Restore, Revive, Helper installation or
  replacement, Configurator deletion and customer-data deletion remain
  unverified and unauthorized.

## Acceptance evidence

The final status is completed only after all evidence below is recorded with the
delivered source and App:

- exact Swift test node count, executed/skipped/failed counts;
- Python identity and Gate mechanism tests;
- Scope Gate and frozen hash comparison;
- independent P0/P1 review;
- 920x680 and 1000x720 light/dark GUI inspection;
- compact-main, DFU navigation, Restore/RLM, Settings and multi-device states;
- Release build, signing, ZIP integrity and SHA-256;
- private handoff synchronization.

Current test and GUI results are recorded in the external UI Lab evidence
directory and the delivery manifest.

## Known limitations

- The host display is 60 Hz. No 120 Hz claim is made.
- No real hardware, Helper installation or real Restore is executed.
- The formal Candidate remains notarization/Gatekeeper limited exactly as its
  original delivery report states.
- The first UI candidate intentionally does not add a second window, detached
  Inspector or multi-display workspace architecture.
- Very large single-directory enumeration still has a transient-memory ceiling
  gap.
- A same-path firmware replacement can retain old display metadata until
  refresh; launch-time identity and BuildManifest revalidation still fail
  closed.
