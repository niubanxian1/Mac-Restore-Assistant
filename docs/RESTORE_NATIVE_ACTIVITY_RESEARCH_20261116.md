# Apple Configurator Activity Progress Research

Date: 2026-11-16

Status:

```text
NATIVE_ACTIVITY_PROGRESS_AVAILABLE = PARTIAL
PRODUCT_ACTIVITY_AX_INTEGRATION = NOT_AVAILABLE
NATIVE_ACTIVITY_PROGRESS = RESEARCH_ONLY
REAL_RESTORE_VALIDATION = NOT_RUN
```

## Findings

- Apple Configurator 2.21 exposes an Activity window through the public
  Accessibility API when the user has granted Accessibility permission.
- The inspected idle Activity tree contained a window, scroll area, table and
  column, but no live row or numeric progress indicator.
- Static resources contain localized activity titles and a model/ECID detail
  template. Configurator/DeviceService also contain internal restore-start,
  success, failure and log callback symbols.
- These observations do not establish a public task API, stable task ID,
  numeric overall-progress contract or terminal-state API.
- It is unverified whether an external MRA-owned `cfgutil` process appears in
  the Configurator GUI Activity table.
- Accessibility permission and Configurator updates can change availability.
  Activity row order/text cannot safely identify a multi-device task.

## Decision

RC2 does not integrate Activity AX data. Owned Restore continues to use:

```text
cfgutil stdout/stderr + Step/Progress/StepComplete + exit + EOF + summary
```

`Progress` remains Step-local. Overall Restore progress remains unknown.

A future experiment may use event-driven, read-only public AX APIs only if the
Owner separately authorizes a disposable-device validation. It must:

- keep Accessibility authorization optional;
- bind rows only with an exact normalized ECID;
- mark unmatched rows `UNOWNED`;
- never infer success/failure from localized text, row disappearance or window
  closure;
- never replace cfgutil, RLM raw data or the existing terminal-outcome chain.

Private XPC, process injection, OCR, screenshot polling and private runtime APIs
are excluded.
