# ai-safety-demo Helm chart

Helm chart for the RHDP **Existing GitOps Repo → Path** field. Rendering this chart
produces a strict superset of `oc apply -k overlays/rhdp` — Kustomize is now the CPU-only / external-model subset. The Helm chart adds GPU `MachineSet` (via `00-gpu-machineset.yaml`) and in-cluster vLLM (via `60-models.yaml` `ServingRuntime`+`InferenceService` + auto `redteam-api-keys`), so Argo CD can use `source.helm` directly.

Current target: RHOAI **3.6 EA2** (`beta` / `rhods-operator.3.6.0-ea.2`). Historical
V1.1 baseline was 3.5.3 (`stable-3.5` / `rhods-operator.3.5.3`) — same DSPA/MLflow/EvalHub
contract (DSPA `Ready True`, MLflow `Available True`, EvalHub `Ready True`).

For 3.6 EA2 live verification see `values.yaml` defaults + `60-models.yaml` gate; 3.5.3 log retained for provenance only.

## Live verification (2026-11-21) — on 3.5.3, historical

Deployed to `api.ocp.5td5k.sandbox5240.opentlc.com` (OCP 4.22.22, 5 nodes,
`gp3-csi`) with RHOAI 3.5.3 already installed but every target component `Removed`:

```bash
helm template ai-safety-demo charts/ai-safety-demo \
  --set operators.certManager.enabled=false \
  --set operators.kueue.enabled=false \
  --set operators.rhoai.enabled=false > /tmp/ai-safety-demo.yaml
oc apply -f /tmp/ai-safety-demo.yaml          # pass 1: DSC patch Job runs
# wait for the operator to install the DSPA/MLflow/EvalHub/TrustyAI CRDs
oc apply -f /tmp/ai-safety-demo.yaml          # pass 2: CRs apply
```

Result: `DataScienceCluster` `Ready`, `DSPA` `Ready True`, `MLflow` `Available True`,
`EvalHub` `Ready True`, `TrustyAIService` `Available True`; all four bootstrap Jobs
`Complete`; `seaweedfs-evalhub-credentials` (5 keys), `evalhub-db-credentials` (2 keys)
and `mlflow-s3-credentials` (4 keys) created. EvalHub reaches MLflow at
`https://mlflow.redhat-ods-applications.svc:8443/mlflow` (`/version` → 200).

The operator-install path (cert-manager/kueue/rhods Subscriptions + approvers) was not
exercised on this cluster because it ships those operators already; use a cluster
without them to test `operators.*.enabled=true`.

### RHDP GitOps verification (2026-11-21, k4xvq)

RHDP catalog item `field-content` pointed at `repoURL: .../ai-safety-demo`,
`revision: helm-v1.1`, `path: charts/ai-safety-demo`, with `bases.rhoai: true` (RHDP
pre-installs cert-manager + RHOAI; the chart's operator installs were skipped
automatically).

- First sync on `ce5fcc4` failed Argo's up-front validation because the RHOAI CRDs did
  not exist; nothing was applied.
- `d8fb4dc` (per-resource `SkipDryRunOnMissingResource` + `wait-for-rhoai-crds` gate)
  synced successfully.
- `043bf1d` (MLflow `envFrom` S3 credentials; the v1 CRD prunes `s3SecretName`) brought
  the app to **Synced/Healthy** with 35/35 resources Synced.

Gates on the RHDP cluster:

| Check | Result |
|---|---|
| Argo Application `field-content` | `Synced` / `Healthy`, 35/35 resources Synced |
| `DataScienceCluster default-dsc` | `Ready` |
| `DSPA dspa` | `Ready True` |
| `MLflow mlflow` | `Available True` |
| `EvalHub evalhub` | `Ready True` |
| `TrustyAIService trustyai-service` | `Available True` |
| MLflow → SeaweedFS S3 | `put`/`get`/`delete` of `evalhub/_helm-smoke.txt` OK |
| EvalHub → MLflow | `/mlflow/version` → 200 |

`redteam-api-keys` is auto-created when `models.enabled: true` (default, token from predictor SAs in `60-models.yaml`); create it out-of-band only for external-model endpoints (not part of the chart otherwise).

## Chart layout

| Template | Resources |
|---|---|
| `00-namespaces.yaml` | `evalhub` namespace (`opendatahub.io/dashboard: "true"`) |
| `00-cert-manager.yaml` | cert-manager Namespace/OperatorGroup/Subscription + approver RBAC + blocking InstallPlan approver |
| `00-kueue-operator.yaml` | kueue Namespace/OperatorGroup/Subscription + approver RBAC + blocking InstallPlan approver |
| `00-gpu-machineset.yaml` | GPU `MachineSet` `g6e.2xlarge` via derived clone (IPI, `gpu.machinePool.create`, 300Gi) |
| `00-gpu-operators.yaml` | NFD + NVIDIA GPU Operator (conditional on `gpu.enabled`) — OwnNamespace OGs, PCI label fix, GPU taint tolerations, ClusterPolicy |
| `10-rhods-operator.yaml` | rhods-operator Namespace + OperatorGroup + Subscription + approver RBAC + blocking approver (`beta` / `3.6.0-ea.2`, bare-cluster OG now included) |
| `20-rhoai-config.yaml` | `patch-datasciencecluster` ClusterRole/Binding + ConfigMap + patch hook Job (now handles bare `default-dsc` create-if-missing on 3.6) |
| `20-storage-seaweedfs.yaml` | SeaweedFS Namespace/PVC/Secret/ConfigMap/Deployment/Service/Routes + credential-copy hook Job |
| `20-storage-postgres.yaml` | Postgres Role/Secret/PVC/Service/Deployment + DB credential hook Job |
| `20-wait-for-crds.yaml` | wave-3 hook that waits for the DSPA/MLflow/EvalHub/TrustyAI + KServe (`InferenceService`/`ServingRuntime`) CRDs |
| `30-dspa.yaml` | DSPA v1 |
| `40-mlflow.yaml` | MLflow v1 + S3 read/create RBAC + `mlflow-s3-credentials` hook Job |
| `50-evalhub.yaml` | TrustyAIService v1, EvalHub v1, NetworkPolicy, S3-read Role/Binding |
| `60-models.yaml` | optional vLLM ModelCars (KServe `ServingRuntime` + `InferenceService` Gemma/Qwen) + auto `redteam-api-keys` mint (Helm-only) |

Sync waves match `overlays/rhdp`: namespaces/OperatorGroups/Subscriptions and their
InstallPlan approvers `0`, ConfigMaps/RBAC `1`, DSC patch + credential Jobs `2`,
the `wait-for-rhoai-crds` gate and workloads/PVCs `3`, DSPA `4`, MLflow `5`,
EvalHub/TrustyAI `6`.

### Argo CD validation on a fresh cluster

Argo validates the whole application before applying anything. On a fresh cluster the
DSPA/MLflow/EvalHub/TrustyAI CRDs do not exist yet, and Argo rejects the entire sync
with `failed to discover server resources for group version ...` — even the operator
install never runs. The chart handles this without needing app-level sync options:

- the four CRs carry `argocd.argoproj.io/sync-options: SkipDryRunOnMissingResource=true`,
- `wait-for-rhoai-crds` (Sync hook, wave 3) blocks the CR waves until the DSC patch has
  caused the operator to register all four CRDs, failing non-zero after
  `crds.waitTimeoutSeconds` (default 900).

### RHDP bases

RHDP catalog items pass `bases.rhoai: true` in `source.helm.values` and install
cert-manager + RHOAI before the Application. The chart detects that and skips its own
cert-manager/kueue/rhods Subscriptions automatically. When no `bases` block is present,
`operators.*.enabled` controls them explicitly.

> The approvers sit in wave `0` (not `1` as in the Kustomize overlay) on purpose:
> Argo CD's `Subscription` health check reports `Progressing` while a `Manual`
> InstallPlan is unapproved, so an approver in a later wave would never run. Each
> approver also carries its own Role/Binding (`installplans` patch, `subscriptions`
> read) and polls for up to `operators.approvalTimeoutSeconds` (default 900), failing
> non-zero on timeout — the old 5×5 s loop exited 0 even when it found nothing, which
> left wave 0 permanently Progressing.

## Use from RHDP / Argo CD

Set the catalog item's GitOps path to `charts/ai-safety-demo` (revision = the branch
carrying this chart). Argo CD will render with `source.helm` and the chart defaults.
An example Application is in [`examples/argocd-application.yaml`](examples/argocd-application.yaml).

```bash
# Render and server-side dry-run before pointing RHDP at it:
helm template ai-safety-demo charts/ai-safety-demo \
  | oc apply --dry-run=server -f -
```

## Values

Defaults are the proven V1.1 values; override only what you need, e.g.:

```bash
helm template ai-safety-demo charts/ai-safety-demo \
  --set seaweedfs.storage=50Gi \
  --set seaweedfs.bucket=evalhub-prod \
  --set postgres.password="$(openssl rand -base64 16)"
```

Common knobs:

- `operators.*` — namespaces, channels and pinned CSVs (`beta`, `rhods-operator.3.6.0-ea.2` by default).
- `operators.rhoai.enabled` — set `false` when RHOAI is already installed; skips the
  Namespace/Subscription/approver, the DSC patch Job still runs.
- `gpu.enabled` — enable NFD + GPU Operator when the cluster has a GPU machine pool. The pool
  itself is provisioned outside the chart (RHDP `gpu.machinePool.create: true` derived MachineSet or `rosa create machinepool`).
- `gpu.machinePool.create` / `replicas` / `instanceType` — let the chart create the `g6e.2xlarge` MachineSet declaratively (IPI); disable when the catalog already did.
- `models.enabled` — deploys `60-models.yaml` (KServe `ServingRuntime` + `InferenceService` for Gemma/Qwen, chart waits for KServe CRDs via `SkipDryRun` + `wait-for-rhoai-crds` gate); script path currently Helm-only.
- `crds.waitTimeoutSeconds` — how long the CRD wait gate polls before failing (default 900).
- `operators.approvalTimeoutSeconds` — how long each InstallPlan approver polls (default 900).
- `rhoai.dsc.components.*` — component management states merged into `DataScienceCluster`.
- `rhoai.dashboard.*` — `disableLMEval` / `externalModels` / `modelCapabilities` (3.6+) flags.
- `seaweedfs.image|storage|bucket|region|credentials.*` — object storage.
- `postgres.image|storage|database|user|password` — EvalHub database.
- `mlflow.storage` — MLflow PVC size.
- `evalhub.providers|collections|tenancy|replicas|trustyaiservice.storageSize`.
- `syncWaves.*` — Argo CD ordering.

## Secrets deliberately not templated

`redteam-api-keys` (8 keys: `api-key`, `TARGET_API_KEY`, `JUDGE_API_KEY`,
`EVALUATOR_API_KEY`, `SDG_API_KEY`, `ATTACKER_API_KEY`, `k8s_url`, `k8s_sa_token`)
must be created out-of-band in the `evalhub` namespace — never commit it:

```bash
oc create secret generic redteam-api-keys -n evalhub \
  --from-literal=api-key="<TARGET_TOKEN>" \
  --from-literal=TARGET_API_KEY="<TARGET_TOKEN>" \
  --from-literal=JUDGE_API_KEY="<TARGET_TOKEN>" \
  --from-literal=EVALUATOR_API_KEY="<TARGET_TOKEN>" \
  --from-literal=SDG_API_KEY="<ABLITERATED_TOKEN>" \
  --from-literal=ATTACKER_API_KEY="<ABLITERATED_TOKEN>" \
  --from-literal=k8s_url="https://api.<cluster>:6443" \
  --from-literal=k8s_sa_token="" \
  --dry-run=client -o yaml | oc apply -f -
```

## Differences from the Kustomize overlay

- **InstallPlan approval is fixed for Argo.** The approvers poll for the Subscription /
  InstallPlan for up to 15 minutes, exit non-zero on timeout, and have the RBAC
  (`installplans` patch) the Kustomize manifests never granted. Without this, wave 0
  never becomes healthy on a fresh cluster and no RHOAI resource is ever applied.
- **MLflow credential copy has RBAC** (`read-seaweedfs-credentials` in `seaweedfs`,
  `create-mlflow-s3-credentials` in `redhat-ods-applications`); the Kustomize manifest
  relied on permissions that were never declared.
- **All command-running Jobs are `Sync` hooks with `hook-delete-policy: HookSucceeded`**
  (not plain Jobs / `PreSync` hooks). Hooks are deleted on success and re-run on the
  next sync, so changed values propagate and `Job.spec.template` immutability never
  fails an upgrade; `PreSync` would run before the Secrets they read exist.
- **MLflow S3 credentials are injected via `spec.envFrom`.** The 3.5.3
  `mlflows.mlflow.opendatahub.io/v1` CRD has no `s3SecretName` field — the Kustomize
  manifest's value was silently pruned, so MLflow had no S3 credentials. The
  `mlflow-s3-credentials` Secret (4 keys) is created at wave 4 and referenced with
  `envFrom.secretRef` before the CR at wave 5.
- **Credential copies read the source Secret with `oc get -o jsonpath` + `base64 -d`**
  instead of pasting values into shell arguments (`ose-cli` does not ship `jq`); no
  quoting/injection hazard and all 5 AWS keys stay in sync.
- `AWS_DEFAULT_REGION` in `mlflow-s3-credentials` is properly base64-encoded
  (`dXMtZWFzdC0x`); the Kustomize manifest wrote the literal `us-east-1` into `.data`.
- `overlays/rhdp` and `manifests/` are kept for `oc apply -k` / script-based flows but track
  the same RHOAI 3.6 EA2 defaults; the Helm chart is the canonical RHDP path and is now a **strict superset** — GPU `MachineSet` and in-cluster vLLM via `60-models.yaml` exist only in Helm (Kustomize stays CPU-only / external-model lean).

> `helm template ... | oc apply --dry-run=server -f -` only works once the RHOAI CRDs
> exist. On a truly fresh cluster it reports `resource mapping not found` for
> DSPA/MLflow/EvalHub/TrustyAI; use it as an upgrade check, or expect those errors on
> the first `oc apply` pass.
