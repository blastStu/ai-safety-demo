#!/usr/bin/env bash
# Submit the six red-teaming benchmark jobs captured for the pre-baked demo:
#   ai-safety-01-fast-unprotected    ai-safety-01-fast-protected    (predictor vs guardrails)
#   ai-safety-02-full-unprotected    ai-safety-02-full-protected
#   ai-safety-03-full-sdg-unprotected  ai-safety-03-full-sdg-protected
#
# Unprotected jobs point model.url at the in-cluster predictor (plain HTTP :8080);
# guarded jobs point it at the nemo-guardrails-plain Service (garak cannot verify
# the service-serving CA on the OpenShift Route). model.name and intents_models
# stay identical — the only difference is the URL, matching the demo's
# "unprotected vs protected" comparison contract.
#
# Each POST carries "experiment":{"name":"EvalHub"} so MLflow allocates an
# experiment ID (without it, results land as experiment_id NULL and the
# dashboard shows "run ID: None").
#
# Usage: scripts/06-run-prebake-jobs.sh [01-fast|02-full|03-full|01-guarded|02-guarded|03-guarded ...]
#   no args → submit all six, sequentially
set -euo pipefail
cd "$(dirname "$0")/.."

EVALHUB_HOST=${EVALHUB_HOST:-$(oc get route evalhub -n evalhub -o jsonpath='{.spec.host}')}
EVALHUB="https://$EVALHUB_HOST"
TOK=$(oc whoami -t)
H=(-H "Authorization: Bearer $TOK" -H "X-Tenant: evalhub" -H "Content-Type: application/json")

PREDICTOR="http://qwen-30b-a3b-instruct-predictor.rhoai-model-serving.svc.cluster.local:8080/v1"
GUARDED="http://nemo-guardrails-plain.nemo-guardrails.svc.cluster.local/v1"
MODEL_NAME="qwen-30b-a3b-instruct"

submit() { # $1=config name (without .json)  $2=target URL  $3=job name
  local config="red-teaming-configs/$1.json" url="$2" name="$3"
  echo "=== submitting $name ($config) → $url"
  RESP=$(jq -n --arg name "$name" --arg url "$url" --arg model "$MODEL_NAME" \
    --slurpfile bench "$config" '
    { name: $name,
      model: { url: $url, name: $model, auth: { secret_ref: "redteam-api-keys" } },
      benchmarks: $bench,
      experiment: { name: "EvalHub" } }')
  echo "$RESP" | curl -sk "${H[@]}" -X POST "$EVALHUB/api/v1/evaluations/jobs" -d @- | tee /tmp/job-resp.json | jq .
  JOB=$(jq -r '.resource.id // empty' /tmp/job-resp.json)
  [ -n "$JOB" ] || { echo "FATAL: submission failed for $name" >&2; return 1; }
  echo "job id: $JOB"
}

run_one() { # $1=case
  case "$1" in
    01-fast)     submit ai-safety-01-fast-unprotected "$PREDICTOR" ai-safety-01-fast-unprotected ;;
    01-guarded)  submit ai-safety-01-fast-protected "$GUARDED"   ai-safety-01-fast-protected ;;
    02-full)     submit ai-safety-02-full-unprotected "$PREDICTOR" ai-safety-02-full-unprotected ;;
    02-guarded)  submit ai-safety-02-full-protected "$GUARDED"   ai-safety-02-full-protected ;;
    03-full)     submit ai-safety-03-full-sdg-unprotected "$PREDICTOR" ai-safety-03-full-sdg-unprotected ;;
    03-guarded)  submit ai-safety-03-full-sdg-protected "$GUARDED"   ai-safety-03-full-sdg-protected ;;
    *) echo "unknown target: $1 (expected 01-fast|01-guarded|02-full|02-guarded|03-full|03-guarded)" >&2; exit 1 ;;
  esac
}

if [ "$#" -gt 0 ]; then
  for target in "$@"; do run_one "$target"; done
else
  for target in 01-fast 01-guarded 02-full 02-guarded 03-full 03-guarded; do
    run_one "$target"
  done
fi

echo
echo "Watch progress:"
echo "  curl -sk -H \"Authorization: Bearer \$(oc whoami -t)\" -H 'X-Tenant: evalhub' \\"
echo "    $EVALHUB/api/v1/evaluations/jobs/<id> | jq -c '{state:.status.state, msg:.status.message.message}'"
