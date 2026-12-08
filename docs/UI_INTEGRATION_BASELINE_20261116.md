# 1.0.7.2 Final Source — UI Integration Baseline

Date: 2026-11-16

## Disposition

```text
FINAL_PRODUCT_SOURCE_VERIFIED
CANDIDATE_ARTIFACTS_AND_HASHES_VERIFIED
FULL_TEST_LEDGER_RECONCILED
UI_WORKTREE_CREATED_FROM_FINAL_COMMIT
FORMAL_PRODUCT_CANDIDATE_UNCHANGED
REAL_DEVICE_OPERATIONS_NOT_AUTHORIZED
```

## Source baseline

```text
source worktree  ${MRA_WORKSPACE}/MRA_1.0.7.2_WORK_20261115T185646
branch           codex/1.0.7.2-dev
commit           408fdb438bc60f690a8c52c78f74affc4123d654
tree             d81c2a4b6e3aa7826a04525c8e5bb81322a8f9bc
tracked status   clean
```

The UI worktree was created from the exact final commit:

```text
UI worktree  ${MRA_WORKSPACE}/MRA_1.0.7.2_UI_LAB_20261116T070739
UI branch    codex/1.0.7.2-ui-lab
base commit  408fdb438bc60f690a8c52c78f74affc4123d654
base tree    d81c2a4b6e3aa7826a04525c8e5bb81322a8f9bc
```

The original candidate and Batch 5 source worktree remain read-only inputs.

## Test ledger reconciliation

The final normal-load log records 623 executed XCTest cases across three test
bundles:

| Test bundle | Executed |
|---|---:|
| `MRAHelperTests.xctest` | 21 |
| `MRA022AcceptanceTests.xctest` | 36 |
| `DeviceCapturePrototypeTests.xctest` | 566 |
| Total | 623 |

Skipped and failed:

```text
skipped  2
failed   0
```

The apparently different 566 count is the app-only bundle subtotal, not the
combined suite. `swift test list` contains 623 unique test nodes matching the
three bundles. The final log contains no failed XCTest case line. Three later
Swift Testing summary blocks report zero tests, which is expected for this
XCTest-only test inventory.

Focused evidence:

```text
46/46 focused groups
Python 7/7
Scope Gate mechanisms 13/13
post-commit product Gate PASS
```

## Candidate artifacts

Independently recomputed:

```text
Candidate ZIP
80f6a6986d1270236923df25a187e401d3f30b8f85b166b60d5db07729ee075e

Source ZIP
88e80fcf8239b73575c13ded29ac8e2d6e69c8022c81e40a1baebe1e0c7f58ad
```

Both archives pass `unzip -t`.

The extracted Candidate identifies as:

```text
CFBundleShortVersionString  1.7.0
CFBundleVersion             20261115.2329
CFBundleIdentifier          com.mra.devicecontrol.prototype
TeamIdentifier              6NFD357KL3
CDHash                      03b3a24eca14a2a2db18a748c057119e0ed0a469
```

Independent extracted-copy verification:

```text
codesign --verify --deep --strict PASS
Apple Development signature valid
not notarized
```

## Frozen hashes

```text
Models.swift
9bb12e430e4c483acbd1ae820cd4d88113f12ab502900d7555efcc9b7d8d7e65

mra-helper
c81917fd26bbcd20b023569a0e6e5abddd510c0a0994d18ed482132b82ac0d58

direct_rid_dfu
ea512931a2793de2bc18fcd7b2b2a539d7964336b2696d75662b7d4cf34d2c15
```

The post-commit Scope Gate is `PASS`, with the approved Golden A/B slices
unchanged.

## Integration constraints

- Keep the existing single business models and their ownership.
- Keep `PanoramaViewModel` owned by the stable main workspace for the first
  single-window release.
- Do not copy Motion Lab business or Mock state into the product.
- Keep Control, Observe and Restore targets independent.
- Do not add an online, enumeration or ECID gate to Enter DFU.
- Do not make visual preferences participate in control or Restore decisions.
- Preserve complete USB-C, device-tree, IPSW, Restore and RLM data paths.
- All candidate UI QA uses isolated App Support, Configurator roots and Mock
  Helper behavior.

## Remaining boundaries

Real DFU, Reboot, Recovery, Restore, Revive, Helper installation or replacement,
Configurator deletion and customer-data deletion remain unverified and
unauthorized for this UI lab.
