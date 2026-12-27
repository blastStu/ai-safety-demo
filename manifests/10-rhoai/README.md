# RHOAI — DSC enablement (3.6 GA)

This layer extends the existing `default-dsc` to the demo set: `aipipelines` + `kserve` (Headless, `nim/wva/modelsAsService: Removed`) + `trustyai` + `mlflowoperator` (Managed), `kueue` starts Removed.

- `rhods-operator/` install pin — 3.6.0 on `stable-3.6` (Manual). This is the pin, not a fresh install; for EA2-era clusters, keep the old pin on a branch.
- `dsc-patch.yaml` is the minimal merge patch. Apply via `oc patch … --patch-file` or via the Kustomize wrapper.
- Watch for the 3.5 EA2 webhook bug: after Ready, re-check `oc get dsc default-dsc -o json | jq .spec.components` — if aipipelines/mlflowoperator flipped to NOT SET, re-patch.
- `kueue-config/` is optional — only promote DSC kueue to Unmanaged + apply these if Garak/Training jobs complain about missing queues.
