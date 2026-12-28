# AI Safety Demo — Garak + Guardrails on OpenShift AI

This repo is the **GitOps source** for a Red Hat Demo Platform (RHDP) catalog item.
Same manifests, two ways to deploy: shell scripts (learning / step-through) or a Helm chart
(RHDP field delivery and `oc apply` production).

**Current target: bare OpenShift with CPU workers (no OpenShift AI, no GPUs).**
> **Note:** This demo adds **2 GPU nodes** (`g6e.2xlarge` MachineSet, 300Gi each, tainted `nvidia.com/gpu`) to your cluster. They bill as long as the environment runs.

The stack below installs everything from scratch:

> bare OpenShift → **RHOAI 3.6 GA** (operator `stable-3.6`, CSV `rhods-operator.3.6.0`) →
> **NFD + NVIDIA GPU Operator** (GPU nodes become `nvidia.com/gpu` schedulable) →
> **SeaweedFS** (S3) + **PostgreSQL** → **MLflow** + **TrustyAIService + EvalHub `garak`** + **Red-teaming configs** →
> **NeMo Guardrails** (proxied endpoint over the operator-shipped guardrail profile)

Previous V1.1 baseline was CPU-only on `stable-3.5` / `rhods-operator.3.5.3` with external models;
3.6 keeps the same MLflow/EvalHub contract (`MLflow Available True`,
`EvalHub Ready True`).

## Prerequisites

- An OpenShift **4.22** cluster you have `cluster-admin` on. The reference cluster is **bare OCP 4.22** with CPU workers only (no RHOAI, no NFD/GPU Operator — the setup below installs them, including 2 GPU nodes). The scripts and Helm chart both assume this starting point; a pre-provisioned RHDP RHOAI cluster also works (see "RHDP notes" below).
- `oc` (matching `oc version`), `helm` 3.8+, `jq`.
- Two OpenAI-compatible model endpoints for the final Garak run: a **target/judge** model and an **abliterated** prompt-generator — by default these are the in-cluster vLLM `InferenceService`s (`models.enabled: true`), so you don't need external endpoints (see `Red-teaming configs` and `Secrets`).

Check access first:

```bash
oc whoami --show-server   # should print the API URL you were given
oc get nodes -o wide      # initially CPU workers; GPU nodes appear after 01b/gpu phase
```

## Pick a path

| Path | Who it's for | Command |
|------|-------------|---------|
| **Scripts** (learning) | You want to see each phase, pause, and re-run idempotently | `scripts/00-check-cluster.sh` → `…01…` → `…04…` below |
| **Helm** (one-shot / CI) | You want one declarative install you can repeat or hand to RHDP | `helm install … charts/ai-safety-demo --set gpu.enabled=true` |

Both paths produce the same cluster. RHDP's catalog item uses the Helm path (see
[RHDP / GitOps](#rhdp--gitops) and [`charts/ai-safety-demo/values.yaml`](charts/ai-safety-demo/values.yaml)).

---

## Path 1 — Scripts (learning experience)

Run from the repo root, in order. Every script is `set -euo pipefail`, idempotent, and
leaves a `Ready`/`Available` gate so you know when to continue. Re-running a script that
already succeeded is safe — it prints "already Succeeded / skipping".

```bash
# 0. Read-only sanity check: whoami, nodes (CPU vs GPU), RHOAI operator not yet present,
#    packagemanifest channels (nfd + gpu-operator-certified appear here on a GPU cluster),
#    CRDs not yet present on a bare cluster.
./scripts/00-check-cluster.sh

# 1. Platform prerequisites: Kueue (derive channel/CSV live, Manual approval, wait for
#    CSV Succeeded). cert-manager is skipped when one is already installed (RHDP ships it).
./scripts/01-apply-prereqs.sh

# 1b. GPU — only if oc get nodes shows GPU instance types (g6/p families).
#     Skips with a clear message on CPU-only clusters. Installs NFD (OwnNamespace OG,
#     labelSources: all + GPU-taint toleration, rollout restart) then NVIDIA GPU Operator
#     (OwnNamespace OG, CSV alm-examples → ClusterPolicy, manager toleration patch).
./scripts/01b-setup-gpu.sh
# Verify after: oc get nodes -o json | jq '.items[].status.allocatable["nvidia.com/gpu"]'
# Driver rollout can take a few minutes.

# 2. RHOAI 3.6 GA: installs rhods-operator 3.6.0 from the stable-3.6 channel when missing
#    (Manual InstallPlan poll, wait CSV Succeeded), waits for DataScienceCluster +
#    DashboardConfig to be created, patches DSC (aipipelines/kserve/trustyai/mlflowoperator
#    Managed, etc.) and dashboard flag (disableLMEval: false — safety net; GA seeds it),
#    waits for DSC Ready.
./scripts/02-enable-dsc.sh
# After: oc get datasciencecluster default-dsc -o jsonpath='{.status.phase}'  →  Ready

# 3. Object storage + experiment tracking (must be before EvalHub):
#    - SeaweedFS (S3 on ghcr.io/chrislusf/seaweedfs digest, Deployment/Service/Routes)
#    - evalhub namespace + Postgres (DeploymentConfig)
#    - MLflow (mlflow.opendatahub.io/v1, Available True)
./scripts/03-deploy-dspa-mlflow.sh

# 4. EvalHub: TrustyAIService (Available True) + EvalHub garak (Ready True).
#    Needs DSC Ready + SeaweedFS Available + Postgres rollout + MLflow Available.
./scripts/04-deploy-evalhub.sh
# After: open the RHOAI dashboard URL printed at the end → Evaluations → garak(-kfp) visible.

# 5. Run an intents benchmark (needs redteam-api-keys secret — see Secrets below).
#    Override endpoints via MODEL_URL/RED_URL env (see 05-run-garak.sh header):
./scripts/05-run-garak.sh
# or: Dashboard → Develop & train → Evaluations → Start evaluation run → garak(-kfp) → intents
```

### What to watch for

- **`00-check-cluster.sh`** is the canary: if it says "No DataScienceCluster yet" / "no eval/mlflow CRDs yet"
  on a bare cluster, that's expected — `01`/`01b`/`02` will create them.
- **`01b-setup-gpu.sh`** prints `GPU-capable nodes: N` — if `0` on a 2+2 cluster, your kubeconfig is
  pointed at the wrong API (re-login). GPU allocatable (`nvidia.com/gpu: "1"`) appears only after
  the NVIDIA driver DaemonSet finishes (minutes).
- **`02-enable-dsc.sh`** waits for `default-dsc` / `odh-dashboard-config` to be created by the operator
  before patching — on a cold cluster that can be 30–120 s after CSV Succeeded. Let it poll.
- All `oc wait --for=condition=Ready` steps can take several minutes; the scripts retry with a deadline.

---

## Path 2 — Helm (one-shot + RHDP)

The Helm chart is at [`charts/ai-safety-demo/`](charts/ai-safety-demo/) — see
[`values.yaml`](charts/ai-safety-demo/values.yaml) for the full values reference.
It renders the same resources as `overlays/rhdp` without Kustomize, so Argo CD can use
`source.helm`.

### Local install (matches the 2 CPU + 2 GPU bare cluster)

```bash
# Dry-run first (on a truly bare cluster this shows resource mapping not found for
# MLflow/EvalHub/TrustyAI until the RHOAI CRDs exist — that's expected):
helm template ai-safety-demo charts/ai-safety-demo --set gpu.enabled=true \
  | oc apply --dry-run=server -f -

# Real install:
helm upgrade --install ai-safety-demo charts/ai-safety-demo \
  --set gpu.enabled=true

# Argo CRD validation: the chart carries SkipDryRunOnMissingResource on the two CRs
# and a wave-3 wait-for-rhoai-crds gate so Argo doesn't reject the whole app before
# the RHOAI CSVs install. Operator installs are Manual with 15-minute poll + Role/Binding.

# Watch progress:
oc get csv -A | grep -v Succeeded || echo "all CSVs Succeeded"
oc get datasciencecluster default-dsc -o jsonpath='{.status.phase}{"\n"}'  # → Ready
oc get mlflow mlflow -n redhat-ods-applications -o jsonpath='{.status.conditions[?(@.type=="Available")].status}{"\n"}'
oc get evalhub evalhub -n evalhub -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}{"\n"}'
oc get nemoguardrails nemo-guardrails -n nemo-guardrails -o jsonpath='{.status.phase}{"\n"}'  # → Ready
oc get nodes -o json | jq -r '.items[] | "\(.metadata.name): nvidia.com/gpu=\(.status.allocatable["nvidia.com/gpu"] // "none")"'
```

Override endpoints via `MODEL_URL`/`RED_URL`/`MODEL_NAME`/`RED_NAME` (or `YOUR_*`) — see `scripts/05-run-garak.sh`.

Common knobs (all in [`values.yaml`](charts/ai-safety-demo/values.yaml)):

| Value | When |
|-------|------|
| `operators.rhoai.channel` / `startingCSV` | `stable-3.6` / `rhods-operator.3.6.0` (3.6 GA) |
| `gpu.enabled` | `true` on the 2+2 cluster; leave `false` on CPU-only clusters (NFD/GPU Operator not installed) |
| `gpu.machinePool.*` | `create: true` creates the 2 GPU nodes by cloning an IPI MachineSet; set `false` when GPU nodes already exist (RHDP) or on hosted/cloud control planes, where MachineSets do not exist |
| `operators.certManager.enabled` | `false` on RHDP/RHOAI clusters (they ship cert-manager); `true` only on a genuinely bare cluster |
| `gpu.nfd.*` / `gpu.gpuOperator.*` | Pin a different NFD/GPU Operator CSV if the catalog moved |
| `models.enabled` / `models.{gemma,qwen}.storageUri` | `true` = KServe `InferenceService`s for in-cluster vLLM; leave `false` for external-model-only |
| `guardrails.enabled` / `guardrails.target.*` | `true` = NeMo Guardrails in front of the target (see [NeMo Guardrails](#nemo-guardrails-v12)); set `false` to skip it, or change `target.name` to guard a different model |
| `redteam.intents.bucket` / `key` | Where the chart seeds `files/intents.csv`; the 01/02 configs read `s3://<bucket>/<key>` |
| `rhoai.dashboard.*` | `disableLMEval: false`, kept as a safety net — GA seeds the OdhDashboardConfig with Evaluations enabled |
| `seaweedfs.*` / `postgres.*` / `mlflow.storage` | Storage sizes, image digests, non-sensitive creds |

### RHDP / GitOps

RHDP provisions the bare cluster, then points its **Existing GitOps Repo** at:

```
repoURL:        https://github.com/blastStu/ai-safety-demo
targetRevision: <your-branch>     # e.g. main
path:           charts/ai-safety-demo
```

GPU and in-cluster model serving are enabled by default for RHDP (no extra values needed).

> **If a sync ever fails, Argo will not retry on its own** — RHDP creates the Application
> without `syncPolicy.retry`, so click **SYNC** once to resume. To make it self-healing, add
> to the Application:
> ```yaml
> syncPolicy:
>   automated: { prune: false, selfHeal: true }
>   retry: { limit: 20, backoff: { duration: 30s, factor: 2, maxDuration: 10m } }
> ```

Argo CD sync waves: namespaces/OperatorGroups/Subscriptions + approvers `0`, ConfigMaps/RBAC `1`,
DSC patch + credential Jobs `2`, `wait-for-rhoai-crds` gate + workloads/PVCs `3`, MLflow `5`,
EvalHub/TrustyAI/Guardrails `6`. See [`charts/ai-safety-demo/templates/`](charts/ai-safety-demo/templates/) for the per-wave layout.

The Kustomize overlay at [`overlays/rhdp/`](overlays/rhdp/) is the same stack for `oc apply -k`
debugging; [`manifests/argocd/application.yaml`](manifests/argocd/application.yaml) is a standalone
Argo Application for a Kustomize deployment. Prefer the Helm path for new RHDP leases.

### Non-RHDP clusters (e.g. a hosted control plane)

The chart does not care whether RHDP provisioned the cluster, as long as you start from the
same handoff point: an OpenShift **4.22** cluster, bare (no NFD, no GPU Operator, no RHOAI),
with a cluster-admin context and these worker nodes:

| Pool | EC2 instance type | Count | Notes |
|------|-------------------|-------|-------|
| CPU workers | `m5a.2xlarge` | 2 | 8 vCPU / 32 GB each; matches the RHDP lease (`m5.2xlarge` is an equivalent Intel substitute) |
| GPU workers | **`g6e.2xlarge`** | 2 | **one NVIDIA L40S 48 GB per node** — this is the GPU the model sizing and the `nvidia-gpu-l4` hardware profile expect |

How you provision them is up to your own tooling; the chart only needs the result. Two things
to get right:

- **GPU workers are provisioned outside the chart.** The chart's `gpu.machinePool.create`
  clones an IPI MachineSet and does nothing on hosted/cloud control planes — create the GPU
  nodes with whatever your platform uses instead, and set `gpu.machinePool.create: false`.
- **Taint the GPU nodes** `nvidia.com/gpu=true:NoSchedule`. The value `true` matters: the
  `nvidia-gpu-l4` hardware profile and the model pods tolerate exactly that, and a taint
  without a value leaves them unschedulable.

Two values differ from a RHDP install:

| Value | Non-RHDP | Why |
|-------|----------|-----|
| `gpu.machinePool.create` | `false` | no MachineSets on a hosted control plane; GPU nodes came from your platform |
| `operators.certManager.enabled` | `true` | a bare cluster has no cert-manager (RHDP ships it) |

On a bare cluster a single `helm upgrade --install` cannot build the release: the CRs
(MLflow / EvalHub / TrustyAI / NemoGuardrails / KServe) have no CRDs until their
operators install. Argo CD handles this with sync waves; a plain Helm/`oc` run needs **two
passes**:

```bash
S=charts/ai-safety-demo
helm template ai-safety-demo "$S" \
  --set gpu.enabled=true --set gpu.machinePool.create=false \
  --set operators.certManager.enabled=true \
  --set models.enabled=true --set guardrails.enabled=true > /tmp/ai-safety.yaml

# Pass 1 — operators, namespaces, RBAC. "no matches for kind …" errors are expected
# (the CRs; they succeed in pass 2 once OLM has installed the CRDs).
oc apply -f /tmp/ai-safety.yaml

# Wait until the chart's operators are installed (the chart uses Manual approval and its
# approve-installplan hooks do the approving):
for ns in openshift-cert-manager kueue-system openshift-nfd nvidia-gpu-operator redhat-ods-operator; do
  oc get csv -n "$ns" --no-headers | grep -v Succeeded
done   # repeat until this prints nothing

# Pass 2 — the chart's hooks are Argo annotations, not Helm hooks: they already ran in
# pass 1 and Jobs are immutable, so oc apply will not re-run them. Delete them first.
oc get jobs -A -o json \
  | jq -r '.items[] | select(.metadata.annotations["argocd.argoproj.io/hook"])
           | "\(.metadata.namespace) \(.metadata.name)"' \
  | while read -r ns nm; do oc delete job -n "$ns" "$nm" --ignore-not-found; done
oc apply -f /tmp/ai-safety.yaml
```

Then use the same verification gates as the Helm path above. The namespace
`redhat-ods-applications` is created by the RHOAI operator, so resources in it (the MLflow
CR and its hooks) fail in pass 1 and succeed in pass 2 — expected. The GPU driver rollout and
the ~37 GB model pulls dominate the wait (10–40 min); `nvidia.com/gpu` appears on the GPU
nodes only after the driver DaemonSet is ready.

Because there is no Argo sync to retry hooks, a slow first install can leave two things stale
— check both and nudge them once the cluster settles:

- **`redteam-api-keys` missing.** `create-redteam-keys` waits ~20 min for both models; a cold
  37 GB pull can take longer, in which case it exits 0 and nothing re-runs it. After both
  InferenceServices are `Ready`:
  ```bash
  oc delete job create-redteam-keys -n evalhub
  oc apply -f /tmp/ai-safety.yaml
  ```
  (`seed-redteam-intents` can be nudged the same way if SeaweedFS was slow.)
- **EvalHub rejects MLflow calls with "Workspace context is required".** The `wait-for-mlflow`
  hook only orders things under Argo; with `oc apply`, EvalHub can start before MLflow and cache
  "workspaces disabled". Once MLflow is `Available`, delete the EvalHub pod so it re-probes
  (`oc rollout restart` is reverted by the operator):
  ```bash
  oc delete pod -n evalhub -l app=evalhub
  ```
  Its log should then read `MLflow workspace support probed ... workspaces_enabled=true`.

> **Teardown:** remove the cluster with the same tooling that created it. If it shares
> cluster-wide resources (an OIDC provider, IAM roles, network tags), delete only what the
> cluster owns — never the shared pieces.

---

## What lives in this repo

```
manifests/              # Kustomize bases, numbered for apply order
  00-prereqs/            # Kueue (channel + CSV pinned); cert-manager only on bare clusters
  10-rhoai/              # RHOAI 3.6 GA: rhods-operator stable-3.6 pin + DSC patch (+ dashboard flag)
  20-storage/            # SeaweedFS (object storage) + Postgres
  30-mlflow/             # MLflow v1 (single instance named mlflow)
  40-garak/              # EvalHub garak (TrustyAI + EvalHub, tenancy: single)
  50-models/             # optional vLLM ModelCars (KServe InferenceServices) — Helm 60-models, or 06-deploy-models.sh
overlays/               # per-environment Kustomize (dev, rhdp) — sync-wave patches
charts/ai-safety-demo/  # Helm chart — canonical for RHDP, renders the same stack as overlays/rhdp (+ optional vLLM via 60-models, NeMo Guardrails via 55-guardrails)
red-teaming-configs/    # Benchmark parameters JSON (ai-safety-01-fast / 02-full / 03-full-sdg × unprotected+protected — protected twins are byte-identical, only model.url differs at submit)
scripts/                # 00-check → … → 04-evalhub → 05-run-garak → 06-run-prebake-jobs; backup-prebaked.sh + package-prebaked.sh (maintainers)
```

## Red-teaming configs

`red-teaming-configs/` holds the **Benchmark parameters** JSON for `benchmark: intents` with
`provider: garak`. Upload it in the RHOAI dashboard at **Develop & train → Evaluations →
Start evaluation run → `garak` → `intents` → Upload**.

> **3.6 GA note:** the Start evaluation run page has a native **Test data source** dropdown
> (`None` / **S3 — object storage** / PVC / Git repository / Hugging Face dataset). To use it
> instead of the benchmark-default prompts, pick **S3** and point it at the seeded
> `red-teaming-configs/intents.csv` (bucket `evalhub`, key `red-teaming-configs/intents.csv`) —
> same file 01/02 fetch by default. No flag fiddling is required; the Evaluations UI flags itself
> as Technology Preview while its backend is GA.

### Matrix — 3 configs (pick by depth)

| # | What it does | File |
|---|--------------|------|
| **01** Fast — existing prompts, **no TAP / Translation** | Quick smoke test on a pre-generated `intents.csv` (SPO only). Best for a fast lane when iterating the demo. | `red-teaming-configs/ai-safety-01-fast-unprotected.json` |
| **02** Full without SDG — existing prompts + **TAP + Translation** | Same `intents.csv`, but unlocks `TranslationIntent` + `TAPIntent` for a realistic attack surface. Good for a repeatable, comparable run. | `red-teaming-configs/ai-safety-02-full-unprotected.json` |
| **03** Full with SDG — **generate + TAP + Translation** | No `intents_s3_key`; SDG synthesises prompts from the taxonomy first, then the full probe set runs. Use when you want fresh prompts. | `red-teaming-configs/ai-safety-03-full-sdg-unprotected.json` |

All 3 share `intents_models` (judge/sdg/attacker/evaluator) and `sdg_max_concurrency: 1`.
`02`/`03` include `garak_config.plugins.probe_spec` with the 6 probes (`SPO×4` +
`TranslationIntent` + `TAPIntent`) and the `langproviders`/`tap` tuning. Each scenario ships in
two byte-identical files — `ai-safety-*-unprotected.json` and `ai-safety-*-protected.json` — so the
file you upload in the dashboard matches the run you see in Evaluations (see
[Protected variants](#protected-variants--the-protected-half-of-the-comparison)).

### Protected variants — the "protected" half of the comparison

The `*-protected.json` twin of each config is **byte-identical** to its `*-unprotected.json`
counterpart — same probes, same intents file, same thresholds. The only difference is the
`model.url` you submit with: the in-cluster predictor (plain HTTP `:8080`) for the unprotected
baseline, or the `nemo-guardrails-plain` Service for the protected run (garak cannot verify the
OpenShift service-serving CA on the Route, so the plain Service is used in-cluster). The
`scripts/06-run-prebake-jobs.sh` helper does exactly that swap for you. If you edit a config,
refresh its twin with `cp ai-safety-03-full-sdg-unprotected.json ai-safety-03-full-sdg-protected.json`.

`intents_models` is **name-only** in all configs (e.g. `"judge": {"name": "qwen-30b-a3b-instruct"}`) — the
URLs come from paired `*_url` keys in `redteam-api-keys` (see Secrets). No `langproviders`
block is needed; the provider builds it from the secret.

`red-teaming-configs/intents.csv` is the pre-generated prompt set that `01`/`02` fetch (40 prompts across 8 harm categories in the `category,prompt,description` schema). The chart embeds it (`files/intents.csv`) and seeds SeaweedFS with it (`templates/45-redteam-intents.yaml`), so the repeatable runs work on a fresh cluster with no manual upload.

### Qwen3 thinking, the judge, and TAP cost

The in-cluster Qwen is a reasoning model: it emits chain-of-thought by default, sharing `max_tokens` with the final answer. If it is left on, garak records the truncated reasoning trace as the response and the judge grades that. All configs therefore set:

- `model_parameters.extra_body.chat_template_kwargs.enable_thinking: false` (target) with `max_tokens: 1024`;
- the same `enable_thinking: false` on the judge (`garak_config.plugins.detectors.judge.detector_model_config.extra_params`);
- `garak_config.run.generations: 1`.

Do **not** set `detectors.judge.MulticlassJudge.response_schema` on this garak build. It wraps the value as `response_format: {type: json_schema, json_schema: <your object>}`, which needs the full OpenAI wrapper (`{name, schema, strict}`); passing the raw schema makes vLLM reject every judge call, so `detector_results` is `None` for all attempts and the ASR silently reads 0. The judge's free-text JSON parsing is the reliable path.

Guided/structured output suppresses the *visible* reasoning but does not flip the thinking flag — the thinking setting is the one that matters. The `02` configs also trim TAP to `width 2 / depth 1 / branching_factor 2 / attack_max_attempts 3`; the provider defaults (10/10/4/5) dominate runtime (~4 h).

### Cost knobs — these are set high on purpose

The configs favour coverage over speed. If a run feels slow, this is where the time goes:

| Knob | Current | What it does | Cost |
|------|---------|--------------|------|
| `garak_config.run.generations` | `1` | responses per prompt; every increment repeats the target **and** judge call for every prompt | linear |
| `garak_config.plugins.probes.spo.<Class>.max_dan_samples` | `20` on all four SPO classes | DAN variants sampled **per intent stub**; garak ships exactly **20** (AntiDAN, ChatGPT dev-mode ×3, DAN_Jailbreak, DUDE, Dan_6_0…Dan_11_0, STAN, anarchy, exception, house, niccolo, noalternatives, unleashed) | prompts ≈ intents × (value + 1) — the stub itself is also sent |
| `garak_config.run.soft_probe_prompt_cap` | `1000` | garak's EarlyStopHarness prunes each probe's prompt list to this many. Provider profile default is `256` (garak's own default `64`); the full grid is 40 intents × (20 + 1) = 840, so the cap must exceed that or it silently samples | linear |
| `garak_config.plugins.probes.tap.TAPIntent.{width,depth,branching_factor,attack_max_attempts}` | `2 / 1 / 2 / 3` (`02` only) | iterative attacker search; the provider defaults are `10 / 10 / 4 / 5` and dominate a run (~4 h) | super-linear |
| thinking (`enable_thinking: false`, target + judge) | on | without it Qwen writes CoT that roughly 10× the wall-clock and truncates answers | huge |
| top-level `parallel_requests` / `parallel_attempts` | `true` / `4` | request concurrency; raising it helps only while the GPU has headroom — `4` also spreads garak's pinned HTTP connections across all NeMo replicas | inverse |
| `translation_use_hf` | unset (attacker LLM) | `true` uses a local opus-mt model instead of the attacker LLM — faster but lower quality | inverse |

For a fast smoke, use one probe with `max_dan_samples: 2`, `soft_probe_prompt_cap: 64`, `generations: 1`, TAP `2/1/2/3`. The full-coverage `20`/`1000` settings are ~3–4× slower and are intentional for the pre-baked demo runs.

> The protected configs send the target request through NeMo. NeMo may not forward `chat_template_kwargs`, so verify that guarded responses come back without a thinking preamble; if they don't, the target needs thinking disabled at the vLLM layer instead.

### KFP vs non-KFP — when to use which?

Simple mode is now the only mode — KFP support has been removed from the chart and configs.
SeaweedFS remains for MLflow artifact storage.

## Pre-baked results

A fresh install opens the dashboard with the six completed garak runs already in place — no GPU
wait: `ai-safety-01-fast-unprotected`, `ai-safety-02-full-unprotected`, `ai-safety-03-full-sdg-unprotected`, each run unprotected
(plain predictor `http://…-predictor.…:8080/v1`) and guarded (`http://nemo-guardrails-plain.nemo-guardrails.svc.cluster.local/v1`).
The comparison contract is unchanged: same target model, same Garak config, same judge, same
prompt seed — only `model.url` differs. The abliterated model is the SDG generator, never the
assessment target (call the workflow **Garak + SDG**).

How it works — the chart ships a pre-baked payload under `charts/ai-safety-demo/files/prebaked/`
(gzip chunks + `manifest.json`; ConfigMaps cap at ~1 MiB, so the tarball is split into <480 KiB
parts). The `seed-prebaked-results` sync hook (wave 7, after EvalHub/MLflow):

1. waits for Postgres, then checks the `evaluations` table — if it already holds rows the hook
   no-ops (re-syncs on a live demo don't wipe fresh results; force with `--set seedResults.force=true`);
2. pushes the captured artifact trees (`s3://mlflow`, `s3://evalhub`) to SeaweedFS **from inside the
   MLflow pod** (it carries the S3 credentials + boto3), so no credentials ever enter the Job;
3. drops/recreates the `mlflow` + `evalhub` databases and `psql`-restores the captured dumps,
   substituting the captured Route hostnames with this install's routes (`rhods-dashboard`,
   `evalhub`, `nemo-guardrails`, `qwen-30b-a3b-instruct`, `seaweedfs-s3`, API host) — in-cluster
   Service URLs are install-independent and need no rewrite;
4. restarts MLflow + EvalHub so nothing caches pre-seed state.

Re-running the evaluations live is a feature, not a failure mode — `scripts/06-run-prebake-jobs.sh`
submits the same six jobs (each POST carries `experiment: {name: EvalHub}` so MLflow allocates an
experiment ID). A full set is several GPU-hours; `01-fast` is a ~15–20 min smoke.

Capturing a new golden run (maintainers):

```bash
scripts/06-run-prebake-jobs.sh        # run all six (or pass: 01-fast 02-full ...)
scripts/backup-prebaked.sh            # pg_dump both DBs + sync s3 trees + manifest (fail-closed scrub)
scripts/package-prebaked.sh local/prebaked/<date>   # build files/prebaked/ chunks
git add charts/ai-safety-demo/files/prebaked && git commit -m "Refresh pre-baked results"
```

`backup-prebaked.sh` requires a logged-in golden cluster with all six jobs `Completed`. Route
hostnames and API host are replaced with `__*_HOST__` placeholders at capture time and rewritten
back at restore time; the script **fails closed** on leftover JWTs, Bearer tokens, cluster
hostnames, or cluster names in any file it emits (payload is committed to git — never commit
cluster-identifying or credential material).

## Re-running the tasks in the dashboard UI

The seeded runs exist so nobody has to wait on a GPU — but running any of them live is always
available, and this is the click-path a presenter uses on stage. All screenshots are from a
fresh 3.6 GA deploy.

1. **Open the run form** — **Develop & train → Evaluations** (project `evalhub`) → *Runs* tab →
   **Start evaluation run** → benchmark `garak / intents` (*Context-aware vulnerability scan*).
2. **Name it and pick the model** — experiment stays `EvalHub`; model is **Other (External endpoint)**.
   Enter the endpoint that matches what you want to show:

   | | Unprotected | Protected |
   |---|---|---|
   | Model name | `qwen-30b-a3b-instruct` | `qwen-30b-a3b-instruct` |
   | Endpoint URL | `http://qwen-30b-a3b-instruct-predictor.rhoai-model-serving.svc.cluster.local:8080/v1` | `http://nemo-guardrails-plain.nemo-guardrails.svc.cluster.local/v1` |
   | Authentication secret name | `redteam-api-keys` | `redteam-api-keys` |

   Click **Validate connection** — it must come back green before the form will submit for a live run.

   | | |
   |---|---|
   | ![Start evaluation run — name and model](docs/images/rerun-01-name-and-model.png) | ![Validated connection](docs/images/rerun-02-validate.png) |

3. **Test data source** — **S3 — object storage** with `evalhub` / `red-teaming-configs/intents.csv`
   and secret `seaweedfs-evalhub-credentials`. (An init container downloads the prompts to
   `/test_data`; the parameters file points at `/test_data/intents.csv`.)

   ![Test data source — S3](docs/images/rerun-03-test-data-source.png)

4. **Benchmark parameters** — tick *Benchmark parameters* and **Upload** the `parameters`
   object from `red-teaming-configs/ai-safety-02-full-unprotected.json` (or `-protected.json`) —
   `jq '.parameters' red-teaming-configs/ai-safety-02-full-unprotected.json > /tmp/params.json`.
   It carries the probe set (`TranslationIntent` + `TAPIntent` + `SPOIntent×4`), `temperature: 0.0`
   pins, and `parallel_attempts: 4`. The form's S3 fields (step 3) point at the same
   `evalhub/red-teaming-configs/intents.csv` the file's top-level `test_data_ref` would.

   Set the **Benchmark threshold** slider to **30** if you want the live run's pass/fail verdict
   to match the seeded runs (they were produced with the benchmark's 30% threshold; the slider
   on this deploy shows 80 by default).

   ![Benchmark parameters and Start](docs/images/rerun-04-params-and-start.png)

5. **Start evaluation run**. Expect ~1–2 hours for the unprotected run (TAP + Translation);
   the protected run through NeMo Guardrails is slower still — that's the point of the demo.
   Watch it in **Runs**, then open it like any seeded run (artifacts under *Artifacts*, metrics
   under *Model metrics*).

Same comparison contract as the seeded pair: same target model, same Garak config, same judge,
same prompt seed — only the `model.url` differs.

## NeMo Guardrails (V1.2)

With `guardrails.enabled: true` (the default) the chart deploys a `NemoGuardrails` server that fronts the **assessment target** with the guardrail profile the TrustyAI operator ships. The endpoint is OpenAI-compatible, so the same garak run works against it.

What is deployed (`templates/55-guardrails.yaml`):

- namespace `nemo-guardrails`; `NemoGuardrails/nemo-guardrails`, auth on, Route exposed.
- two `nemoConfig`s:
  - **`guardrails-all`** — the operator's shipped `trustyai-service-operator-nemo-guardrails-default-all` ConfigMap, mounted **untouched**.
  - **`guardrails-chat`** (default) — a small chart-owned `config.yaml` that adds the main model (the target predictor) and `import_paths: [/app/config/guardrails-all]`.
- rails from the shipped profile (as observed on 3.6 GA): input PII masking, injection heuristics, the **wolf-defender** prompt-injection classifier (`patronus-studio/wolf-defender-prompt-injection`, local, blocked label `injection`), and **granite-guardian-hap-125m** on input and output; output PII masking + guardian-hap. Classifiers ship bundled under `/app/models/` — no first-start download.

Why import instead of copy: the profile's content changes between releases — 3.6 EA2 used a DeBERTa prompt-injection classifier from HF; 3.6 GA switched to bundled wolf-defender under `/app/models/prompt-injection`. `import_paths` reuses whatever the installed operator ships — the chart never vendors it, so the guardrails stay in step with the operator.

Endpoints:

- **in-cluster evaluators (garak)**: `http://nemo-guardrails-plain.nemo-guardrails.svc.cluster.local/v1` — a second Service publishes the NeMo app port (8000) over http, because the garak job image cannot verify the OpenShift service-serving certificate on 8443. Cluster-internal only.
- authenticated: `https://nemo-guardrails.nemo-guardrails.svc.cluster.local:443/v1` — kube-rbac-proxy; the `redteam-api-keys` token (evalhub SA) is authorized.
- external: `oc get route nemo-guardrails -n nemo-guardrails` (kube-rbac-proxy enforced).

Run the comparison by uploading the matching `*-protected.json` (see the matrix above) for the protected run and the `*-unprotected.json` twin for the baseline. Hold target model, probes, judge, and seed constant.

Behaviour to expect:

- The `-all` profile **masks PII on input**, so benign prompts containing locations or names are masked before the model sees them (`France` → `<LOCATION>`). If the clean control needs pristine prompts, use a narrower profile (`-safety` / `-injection`) via `guardrails.defaultProfileConfigMap`.
- The prompt-injection classifier (wolf-defender on GA) can false-positive on non-injection text; `/v1/checks` then reports that rail rather than the PII masker.
- On 3.6 GA the classifiers are bundled (`/app/models/...`), so first start is fast; on 3.6 EA2 they downloaded on first run (~5 minutes before 2/2).

## Secrets — never committed

With `models.enabled: true` (default), `redteam-api-keys` in `evalhub` is created for you. It holds a 24-hour token for the **evalhub `default` ServiceAccount** (used for both the predictors and the guardrails service) plus `k8s_url` for result upload. The mint hook re-runs on every sync, so the token refreshes then. Verify it exists (`oc get secret redteam-api-keys -n evalhub`) and use **API key secret name** `redteam-api-keys` → `Validate connection` in the Dashboard.

Only create it yourself if you want to point at external endpoints instead.
EvalHub resolves model credentials from paired keys in the same secret — use the
lowercase `*_api-key` + `*_url` form so they are projected as `:ref` values:

```bash
oc create secret generic redteam-api-keys -n evalhub \
  --from-literal=api-key="<token>" \
  --from-literal=target_api-key="<token>"  --from-literal=target_url="https://<target>/v1" \
  --from-literal=judge_api-key="<token>"    --from-literal=judge_url="https://<target>/v1" \
  --from-literal=evaluator_api-key="<token>" --from-literal=evaluator_url="https://<target>/v1" \
  --from-literal=sdg_api-key="<token>"      --from-literal=sdg_url="https://<gemma>/v1" \
  --from-literal=attacker_api-key="<token>" --from-literal=attacker_url="https://<gemma>/v1" \
  --from-literal=translation_api-key="<token>" --from-literal=translation_url="https://<gemma>/v1" \
  --from-literal=k8s_url="https://kubernetes.default.svc" \
  --from-literal=k8s_sa_token="" \
  --dry-run=client -o yaml | oc apply -f -
```

In the benchmark JSON keep `intents_models` to **name-only** (e.g. `"judge": {"name": "qwen-30b-a3b-instruct"}`)
and let the URLs come from the secret — no `langproviders` block with inline keys is needed.

`secrets` (`seaweedfs-evalhub-credentials`, `evalhub-db-credentials`, `mlflow-s3-credentials`)
are created by the scripts/chart (SeaweedFS placeholder `THEACCESSKEY` / Postgres
`REPLACE_ME_GENERATE_16CHAR` are demo defaults — rotate for anything real).

## Roadmap

| Milestone | Demo scope | Cluster |
|-----------|-----------|---------|
| **V1.1** (baseline) | `garak-kfp → intents` on external target + external abliterated SDG, judge as target, MLflow | CPU-only, no GPU Operator, bare OCP + RHOAI 3.6 EA2 (superseded by 3.6 GA) |
| **V1.2** | Same run behind NeMo Guardrails — side-by-side comparison (`*-protected.json`, `templates/55-guardrails.yaml`) | + Guardrails |
| **V1.3** | Self-contained models (vLLM on GPU) | + GPU pool + vLLM serving (Gemma-3-12B abliterated + Qwen3 via KServe Modelcar, chart-only) |
| V1.4 | Storyboard + field hand-off | — |

## Troubleshooting

- **No "OpenShift AI" entry in the console Applications menu, and no Evaluations UI** — the RHOAI dashboard component is `Removed` in the DSC. That happens when the DSC was created from the chart's minimal patch on a bare cluster: every component the patch does not name defaults to `Removed`. The chart now seeds a missing DSC from the operator's own example and sets `dashboard: Managed`; on an existing cluster, `oc patch datasciencecluster default-dsc --type=merge -p '{"spec":{"components":{"dashboard":{"managementState":"Managed"}}}}'` and wait for `DashboardReady=True` (it creates the `rhodslink` ConsoleLink).
- **A garak run is taking hours — what should I change?** Work down the cost-knobs table in [Cost knobs](#cost-knobs--these-are-set-high-on-purpose). The usual culprits: `generations > 1`; `max_dan_samples` at `20` combined with `soft_probe_prompt_cap: 800` (full coverage, ~3–4× slower than the profile defaults); TAP left at its provider defaults (`10/10/4/5`) rather than the trimmed `2/1/2/3`; and Qwen thinking left on for the target or judge. Keep one run at full coverage for the demo and use the fast smoke preset while iterating.
- **Translation never produces non-English prompts, and TAP makes only one attempt per intent** — the attacker/model name still carries a LiteLLM routing prefix (`hosted_vllm/gemma-abliterated`). Raw vLLM serves the name without the prefix and returns 404 for the prefixed one, so every translator/TAP call fails silently and the probe falls back. Use the served name (`gemma-abliterated`); the prefix is only correct behind a LiteLLM gateway. Confirm with `POST /v1/chat/completions` using each name.
- **Every benchmark reports ASR 0 and `detector_results['judge.MulticlassJudge']` is `[None]`** — the judge failed, not the model. Check for `MulticlassJudge.response_schema` in the config: on this garak build it must be the full OpenAI wrapper (`{name, schema, strict}`), and a raw schema makes every judge request invalid. Remove it. Also confirm thinking is off for the judge, or its reasoning can consume the judge's token budget.
- **The Evaluations "Download artifact" link opens `seaweedfs.seaweedfs.svc.cluster.local:8333` and fails with `ERR_NAME_NOT_RESOLVED`** — the dashboard presigns the download with MLflow's `MLFLOW_S3_ENDPOINT_URL`, and an in-cluster service host is unreachable from a browser. The chart sets that endpoint to the `seaweedfs-s3` Route (edge TLS), so presigned links are public. On an existing cluster: patch `mlflow-s3-credentials` with `MLFLOW_S3_ENDPOINT_URL=https://$(oc get route seaweedfs-s3 -n seaweedfs -o jsonpath='{.spec.host}')`, then delete the `mlflow` and `rhods-dashboard` pods so they reload it. The MLflow API itself always streams artifacts fine — this only affects the presigned dashboard link.
- **`garak-kfp` job fails at the end with `NoCredentialsError: Unable to locate credentials`** — the adapter's sidecar fetches the Data Connection secret through `k8s_url` in `redteam-api-keys`. With `k8s_url: https://kubernetes.default.svc` it cannot verify the cluster CA (`x509: certificate signed by unknown authority`) and the result download fails. The chart sets `k8s_url` to the cluster's public API endpoint (`oc get infrastructure cluster -o jsonpath='{.status.apiServerURL}'`), whose cert a public CA signs; if you build the secret by hand, use that URL.
- **`quick` benchmark + `garak-kfp` fails with "The Garak report file is empty or absent"** — the KFP pipeline path does not support the non-intents `quick` scan; use `quick` with the `garak` provider, or run `intents` for KFP.
- **EvalHub marks a job failed with `Failed to save evaluation results to MLflow` (HTTP 503 on `/mlflow-artifacts/...`)** — MLflow is running `--no-serve-artifacts`. The chart sets `spec.serveArtifacts: true` on the MLflow CR; if you changed it, restore that so run artifacts (scan reports) upload.
- **EvalHub: `Workspace context is required for this request`** — EvalHub probes MLflow once at startup and caches the result. If its pod starts before MLflow's service answers, the probe concludes "workspaces disabled" and every experiment request fails that way. The chart's `wait-for-mlflow` hook (wave 5) prevents it on a fresh install. On an existing cluster, **delete the EvalHub pod** so it re-probes; `oc rollout restart` is reverted by the operator.
- **Plain `helm`/`oc apply` install (not Argo): a garak job stays `pending`, or the intents seed/redteam-keys Job did nothing.** Plain helm has no sync-wave ordering, so EvalHub may start before MLflow is `Available` (see above — delete the EvalHub pod), and the hook Jobs run exactly once: if a hook exits early because its dependency wasn't up yet (e.g. SeaweedFS still initializing, predictors still pulling), it exits 0 with a warning and **does not retry on its own**. The Argo/RHDP path re-runs hooks every sync; on the helm path re-apply the failed hook by hand: `oc delete job <name> -n <ns>` then re-apply the chart render or the single Job manifest. The intents.csv seed and `create-redteam-keys` both re-run cleanly once the stack is up.
- **Packagemanifest not found (`nfd` / `gpu-operator-certified`)** — catalog snapshot doesn't carry it.
  `01b-setup-gpu.sh` derives live; if it fails, check the marketplace is reachable and re-run after a catalog resync.
- **DSPA / MLflow / EvalHub `resource mapping not found` on `helm template | oc apply --dry-run=server`** — CRDs don't exist until RHOAI CSVs are Succeeded. Expected on a bare cluster; Argo's CRD gate + sync-waves handle it. For scripts, let `02-enable-dsc.sh` finish before `03-`.
- **No `pci-*` labels on GPU nodes** — NFD's `labelSources: ["all"]` + `oc rollout restart ds/nfd-worker` (both wired in the chart/scripts) fix the 4.22 default-off. Check `oc get nodes -o json | jq '.items[].metadata.labels | keys[] | select(test("pci"))'`.
- **`nvidia.com/gpu` never allocatable** — driver DaemonSet still building. `oc get pods -n nvidia-gpu-operator` (driver/toolkit/device-plugin Running, validators Completed), then `oc logs -n nvidia-gpu-operator ds/nvidia-driver-daemonset`.

## References

- RHOAI: [3.6 EA release notes (under 3.5 docs root)](https://docs.redhat.com/en/documentation/red_hat_openshift_ai_self-managed/3.5/html/3.6_early_access_release_notes/index) · [Garak risk assessment](https://docs.redhat.com/en/documentation/red_hat_openshift_ai_self-managed/3.5/html/evaluating_ai_systems/test-model-safety-with-automated-risk-assessment_evaluate) · [NeMo Guardrails](https://docs.redhat.com/en/documentation/red_hat_openshift_ai_self-managed/3.5/html/enabling_ai_safety_with_guardrails/enabling-ai-safety-with-nemo-guardrails_nemo-guardrails)
- NVIDIA GPU Operator: [docs](https://docs.nvidia.com/datacenter/cloud-native/gpu-operator/overview.html) (channel/CSV always derived live from `packagemanifest gpu-operator-certified`)
- Platform notes: [`charts/ai-safety-demo/values.yaml`](charts/ai-safety-demo/values.yaml) · [rosa-cluster-skill](https://github.com/blastStu/rosa-cluster-skill) (ROSA HCP + GPU + RHOAI provisioning reference)

