# AI Safety Demo — how to run it (for the agent in this repo)

You are probably here to **run the demo**, not to extend this repo. This file is the
agent's runbook — keep it short, keep it accurate, and point at the canonical docs.

## What this is

A Red Hat Demo Platform (RHDP) catalog item — also a standalone AI Quickstart — that
gives field folks a live **AI safety** demo: red-team a model with Garak via EvalHub,
put NeMo Guardrails in front, red-team again, compare. Audience: security teams (or
similar) who own model safety. Session: one time-boxed run, "unprotected vs protected",
two MLflow reports side by side.

The demo is intentionally narrow in 2026-11: bare OpenShift with **2 CPU + 2 GPU**
worker nodes → **RHOAI 3.6 EA2** (`beta` / `rhods-operator.3.6.0-ea.2`) → NFD + NVIDIA
GPU Operator (GPU becomes `nvidia.com/gpu` schedulable) → DSPA + SeaweedFS (S3) + Postgres
→ MLflow + TrustyAIService + **EvalHub `garak`/`garak-kfp` (`intents` 01/02/03 variants, `execution_mode` split)** + **in-cluster vLLM** (Gemma-3-12b abliterated + Qwen3-6 via `60-models`, default) → **NeMo Guardrails** (`55-guardrails.yaml`, V1.2) fronting the target with the operator-shipped guardrail profile.

## Before you touch anything

1. **Read [README.md](README.md) once.** It is the runbook for both deployment paths
   (scripts vs Helm) and matches the current commit. Do not repeat its install
   commands here — link to it.
2. Check your environment variables before assuming defaults. The user's actual
   credentials may differ from placeholders.

## Starting point / cluster shape

- You will be handed **bare OpenShift** (no RHOAI, no NFD/GPU Operator) with 2 CPU + 2 GPU nodes
  — or a ROSA HCP / RHDP lease that looks the same. Confirm once:
  ```bash
  oc whoami --show-server
  oc get nodes -o wide   # expect 4 workers; GPU ones are g6.xlarge (or similar)
  ```
- The repo's scripts and Helm chart both install from that starting point. Don't try to
  pre-install RHOAI, NFD, or the GPU Operator by hand — the setup below does it.
  **cert-manager is the exception:** RHDP/RHOAI clusters already ship it, and a second
  copy fails permanently with `InterOperatorGroupOwnerConflict`. The chart defaults
  `operators.certManager.enabled: false`; enable it only on a genuinely bare cluster.
  RHOAI 3.6 EA docs live under the **3.5 documentation root** (upstream quirk); if you go read
  docs, use the 3.6 EA release notes there. Don't chase a floating `main` of upstream odh-gitops.

## How to stand it up

Pick **one** path. Don't mix them on the same cluster.

**A — Scripts (learning / step-through, recommended when you're driving live):**
Follow [README → Path 1](README.md#path-1--scripts-learning-experience) in order:
`00-check` (sanity check, GPU count, packagemanifest) → `01-prereqs` →
`01b-gpu` (auto-skips on CPU-only, `gpu.machinePool.create` only matters for Helm) → `02-dsc` (installs RHOAI 3.6 EA2, patches DSC + dashboard) → `03-dspa+mlflow` → `04-evalhub` (now `providers: [garak, garak-kfp]`). Every step has a `Ready`/`Available` gate; let it finish before the next one. `00-check` saying "No DataScienceCluster yet" on a bare cluster is expected. Models **and Guardrails** are Helm-only; scripts have no `06-models` / guardrails step — use Helm for in-cluster vLLM and NeMo.

**B — Helm (one-shot / RHDP / CI):**
Follow [README → Path 2](README.md#path-2--helm-one-shot--rhdp) — `helm upgrade --install
ai-safety-demo charts/ai-safety-demo` on the 2+2 cluster (defaults already `gpu.enabled: true` + `gpu.machinePool.create: true` + `models.enabled: true` + `guardrails.enabled: true`). To skip GPU/models/guardrails on a CPU-only or external-model cluster, pass `--set gpu.enabled=false --set gpu.machinePool.create=false --set models.enabled=false --set guardrails.enabled=false`. RHDP's `source.helm.values` does the same. See [charts/ai-safety-demo/values.yaml](charts/ai-safety-demo/values.yaml) for all knobs.

Either path, the cluster is ready when:
```bash
oc get datasciencecluster default-dsc -o jsonpath='{.status.phase}{"\n"}'          # Ready
oc get dspa dspa -n evalhub -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}{"\n"}'
oc get mlflow mlflow -n redhat-ods-applications -o jsonpath='{.status.conditions[?(@.type=="Available")].status}{"\n"}'
oc get evalhub evalhub -n evalhub -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}{"\n"}'
oc get nemoguardrails nemo-guardrails -n nemo-guardrails -o jsonpath='{.status.phase}{"\n"}'   # Ready (Helm path)
oc get nodes -o json | jq -r '.items[] | "\(.metadata.name): nvidia.com/gpu=\(.status.allocatable["nvidia.com/gpu"] // "none")"'
```

## Running the demo itself

1. **Check the secret.** With `models.enabled: true` (default) the `create-redteam-keys` Job in `60-models` created `redteam-api-keys` in `evalhub`. It holds a 24h token for the **evalhub `default` SA** (covers the predictors *and* the guardrails service) — just `oc get secret redteam-api-keys -n evalhub` and **Validate connection** in the Dashboard. Only for external-model endpoints do you create it imperatively (see [README → Secrets](README.md#secrets--never-committed)).
2. **Upload the benchmark.** In the RHOAI dashboard: Develop & train → Evaluations →
   Start evaluation run → `garak` *or* `garak-kfp` → `intents` → Upload → one file in `red-teaming-configs/` (see `README.md` matrix) — `01` for a fast smoke, `02` for a repeatable full run, `03` for live SDG.
3. **Run the protected half.** Upload the matching `*-guarded.json` (02/03 only; 01 has no `langproviders`, so pick the guardrails endpoint in the run). It is identical except `garak_config.run.langproviders[].uri` → `http://nemo-guardrails-plain.nemo-guardrails.svc.cluster.local/v1`; the provider replaces `api_key: "dummy"` with `TARGET_API_KEY`.
4. **Tell the room the comparison contract:** hold target model, Garak config, judge, and prompt
   seed constant. Call the workflow **Garak + SDG** (not TAP in deck material); the abliterated
   model is the SDG generator, never the assessment target. If SDG regenerates prompts per run,
   say so when reading the delta.
5. **Read it back in MLflow** — `https://$(oc get route rhods-dashboard -n redhat-ods-applications -o jsonpath='{.spec.host}')/mlflow`.

`scripts/05-run-garak.sh` is the same flow via `curl` against `https://<evalhub-route>/api/v1/evaluations/jobs`.

## Things that bite

- NFD's `labelSources: [all]` PCI fix + `oc rollout restart ds/nfd-worker` and the GPU
  toleration / ClusterPolicy extraction are already wired (scripts + chart) — don't re-add them
  by hand. Check `pci-*` labels and `nvidia.com/gpu` allocatable instead.
- `oc apply --dry-run=server` on a bare cluster will complain about DSC/DSPA/MLflow/TrustyAI + KServe (`InferenceService`/`ServingRuntime`) CRDs until RHOAI CSVs are Succeeded — expected. The chart's Argo CRD gate (`dspa`+`mlflow`+`evalhub`+`trustyai`+`kserve`) handles this; for scripts, finish `02` first.
- **Dashboard artifact downloads presign with MLflow's `MLFLOW_S3_ENDPOINT_URL`.** An in-cluster service URL yields `*.svc.cluster.local` links a browser can't resolve; the chart uses the `seaweedfs-s3` Route. Fix on an existing cluster by patching `mlflow-s3-credentials` and restarting the `mlflow` and `rhods-dashboard` pods.
- **Never prefix in-cluster model names with `hosted_vllm/`.** That is a LiteLLM convention; raw vLLM serves `gemma-abliterated` and returns 404 for `hosted_vllm/gemma-abliterated`, which silently disables translation (0 non-English prompts) and TAP (one attempt per intent, no attack rounds).
- **The configs run high coverage on purpose**: `max_dan_samples: 20` (all 20 DAN variants) on the four SPO classes and `soft_probe_prompt_cap: 1000` (40 intents × 21 = 840 prompts per probe) — ~3–4× slower than the provider profile's 5/256. Other cost knobs: `run.generations`, TAP `width/depth/branching_factor/attack_max_attempts` (02 only; trimmed 2/1/2/3), thinking off (biggest single win), and unset `parallel_requests/attempts`. Lower these for a fast smoke; see the README's "Cost knobs" table.
- **Qwen3 thinks by default** and shares `max_tokens` with its answer, so garak records truncated reasoning and the judge grades that. The configs disable it (`model_parameters.extra_body.chat_template_kwargs.enable_thinking: false`, same on the judge). Do **not** set `MulticlassJudge.response_schema` on this garak build: it expects the full OpenAI wrapper (`{name, schema, strict}`); a raw schema makes every judge call fail (`detector_results: [None]`) and ASR silently reads 0. If guarded responses still show a thinking preamble, NeMo is dropping the kwarg — disable thinking at vLLM instead.
- **The Dashboard Evaluations page is hidden unless `disableLMEval: false` + `externalModels: true` +
  `modelCapabilities: true` are set. On 3.6 the `OdhDashboardConfig` is created only after the DSC
  enables the dashboard, so the chart applies them from a late (wave-6) `patch-dashboard-flags`
  hook; a browser refresh is enough.
- **Guardrails (`55-guardrails`)**: it **imports** the operator-shipped default profile (`import_paths` to the mounted `guardrails-all` nemoConfig) rather than vendoring it, so EA2-vs-GA content differences follow the operator. Don't copy the profile into the chart. Patching the operator's *copied* ConfigMap does not stick — it reverts on reconcile. The guardrails service is `https://nemo-guardrails.nemo-guardrails.svc.cluster.local:443` with auth on; the evalhub default SA token authorizes it (SAR is unscoped `get services`).
- **A DSC created from the chart's minimal patch leaves every unnamed component `Removed`** — including `dashboard` (no console link, no Evaluations UI). The chart now seeds a missing DSC from the operator's `alm-examples` and names `dashboard: Managed`; on an existing cluster patch it and wait for `DashboardReady=True`.
- **garak-kfp result download needs a trusted `k8s_url`.** The adapter's sidecar reads the Data Connection secret through `k8s_url` in `redteam-api-keys`; `https://kubernetes.default.svc` fails TLS (`x509: certificate signed by unknown authority`). The chart uses the public API URL from `infrastructures.config.openshift.io`. `quick` is not supported by the KFP pipeline (use the `garak` provider for it).
- **MLflow workspace race:** EvalHub probes MLflow at startup and caches "workspaces disabled" if MLflow isn't answering yet — then submits fail with `Workspace context is required`. `40-mlflow.yaml`'s `wait-for-mlflow` hook prevents it on new installs; on an existing cluster delete the EvalHub pod (the operator reverts `rollout restart`).
- **Garak cannot verify NeMo's 8443 cert** (service-serving CA, not in the job image). Use the `nemo-guardrails-plain` Service (`http :80 → pod 8000`) for in-cluster scans; the external Route keeps auth. `intents.csv` is embedded in `charts/ai-safety-demo/files/` and seeded to `s3://evalhub/red-teaming-configs/intents.csv` by the `45-redteam-intents` hook — keep `red-teaming-configs/intents.csv` identical to it.
- **In-cluster predictor URLs are plain `http` on `:8080`** — `https` on that port fails. The red-teaming configs use `http`.
- The `-all` guardrail profile **masks PII on input**, so benign prompts get masked (`France` → `<LOCATION>`); the injection classifier can also false-positive on non-injection text. First NeMo start downloads the classifiers (~5 min).
- 3.6 GA will move RHOAI from `beta` to `stable-3.6` with a new CSV — bump both
  `charts/ai-safety-demo/values.yaml` and `manifests/10-rhoai/rhods-operator/subscription.yaml` then.

## For the rare maintainer pass

If you're actually changing this repo, not just running it: keep Helm and Kustomize pins in sync
(channel/CSV + dashboard flags), derive `packagemanifest` channels live (don't hardcode), don't
template `redteam-api-keys`, and run `helm lint --strict` (also ` --set gpu.enabled=true`) plus
`bash -n scripts/*.sh` and `python3 -m json.tool` on each config before pushing. Keep each
`*-guarded.json` identical to its base except `garak_config.run.langproviders[].uri`.
