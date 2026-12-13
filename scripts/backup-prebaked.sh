#!/usr/bin/env bash
# backup-prebaked.sh — capture a golden cluster's completed EvalHub + MLflow state
# so the demo can ship pre-baked results.
#
# Produces, under $OUT (default local/prebaked/<date>/):
#   evalhub.sql             pg_dump (plain) of the evalhub database, placeholders applied
#   mlflow.sql              pg_dump (plain) of the mlflow database, placeholders applied
#   artifacts/              full s3://mlflow + s3://evalhub object trees (placeholders applied)
#   jobs/job-<id>.json      the EvalHub job JSON for each captured job
#   jobs/evaluation-card-<id>.json   the MLflow evaluation card for the run, when present
#   manifest.json           job list, metrics, placeholder map, sha256 of every file
#
# Route/API hostnames captured on THIS cluster are replaced with __<NAME>_HOST__
# placeholders; the seed-prebaked-results hook substitutes the fresh install's
# routes at restore time. Any remaining cluster-domain reference is fatal.
#
# Secrets are scrubbed by construction (see the red-teaming config docs), and the
# script FAILS CLOSED on leftover tokens/hostnames/user identifiers.
#
# Usage:
#   scripts/backup-prebaked.sh                 # auto-detect the 6 newest completed garak jobs
#   JOB_IDS="id1 id2 ..." scripts/backup-prebaked.sh
#   OUT=local/prebaked/2026-12-12 scripts/backup-prebaked.sh
set -euo pipefail

DATE=${DATE:-$(date +%Y-%m-%d)}
OUT=${OUT:-local/prebaked/$DATE}
PLACEHOLDER_REPORT="$OUT/placeholders.txt"
mkdir -p "$OUT/jobs"

echo "=== backup-prebaked → $OUT"

# --- 1. Gates: cluster must be logged in and the stack up -------------------
owhoami=$(oc whoami 2>/dev/null) || { echo "FATAL: not logged in to any cluster (oc whoami failed)" >&2; exit 1; }
echo "cluster: $(oc whoami --show-server)  user: $owhoami"
MREADY=$(oc get mlflow mlflow -n redhat-ods-applications -o jsonpath='{.status.conditions[?(@.type=="Available")].status}' 2>/dev/null || echo "?")
EREADY=$(oc get evalhub evalhub -n evalhub -o jsonpath='{.status.conditions[?(@.type=="Ready")].status}' 2>/dev/null || echo "?")
[ "$MREADY" = "True" ] || { echo "FATAL: MLflow not Available (got $MREADY)" >&2; exit 1; }
[ "$EREADY" = "True" ] || { echo "FATAL: EvalHub not Ready (got $EREADY)" >&2; exit 1; }
PGPOD=$(oc get pod -n evalhub -l app=postgresql --no-headers -o custom-columns=:metadata.name | head -1)
[ -n "$PGPOD" ] || { echo "FATAL: no postgresql pod in evalhub namespace" >&2; exit 1; }
echo "gates ok (mlflow=$MREADY evalhub=$EREADY pg=$PGPOD)"

# Reactivate the runs of completed jobs before dumping: an earlier blanket
# lifecycle_stage='deleted' sweep caught them too, and we don't want the seeded
# demo showing every run as deleted. Inner runs carry tag <jobid>_0, wrapper
# outer runs carry tag <job name>; restore both to active (plus clear deleted_time).
COMPLETED_LIST=$(python3 <<'PYEOF'
import json, ssl, subprocess, urllib.request
tok = subprocess.check_output(["oc", "whoami", "-t"]).decode().strip()
host = subprocess.check_output(["oc", "get", "route", "evalhub", "-n", "evalhub", "-o", "jsonpath={.spec.host}"]).decode().strip()
req = urllib.request.Request(f"https://{host}/api/v1/evaluations/jobs",
    headers={"Authorization": f"Bearer {tok}", "X-Tenant": "evalhub"})
ctx = ssl._create_unverified_context()
d = json.load(urllib.request.urlopen(req, context=ctx))
done = [j for j in d.get("items", []) if j.get("status", {}).get("state") == "completed"]
names = ",".join("'" + j["name"] + "'" for j in done)
tags = ",".join("'" + j["resource"]["id"] + "_0'" for j in done)
print(names + "|" + tags)
PYEOF
)
COMPLETED_NAMES=${COMPLETED_LIST%%|*}
INNER_TAGS=${COMPLETED_LIST##*|}
echo "reactivating inner runs ($INNER_TAGS) and wrapper runs ($COMPLETED_NAMES)"
oc exec -n evalhub "$PGPOD" -- bash -c "psql -U postgres -d mlflow -v ON_ERROR_STOP=1 -c \"UPDATE runs SET lifecycle_stage='active', deleted_time=NULL WHERE run_uuid IN (SELECT run_uuid FROM tags WHERE key='mlflow.runName' AND value IN ($COMPLETED_NAMES,$INNER_TAGS))\""

# --- 2. Discover route hosts for placeholder substitution --------------------
DASHBOARD_HOST=$(oc get route rhods-dashboard -n redhat-ods-applications -o jsonpath='{.spec.host}')
EVALHUB_HOST=$(oc get route evalhub -n evalhub -o jsonpath='{.spec.host}')
GUARDRAILS_HOST=$(oc get route nemo-guardrails -n nemo-guardrails -o jsonpath='{.spec.host}' 2>/dev/null || true)
QWEN_HOST=$(oc get route qwen-30b-a3b-instruct -n rhoai-model-serving -o jsonpath='{.spec.host}' 2>/dev/null || true)
S3_HOST=$(oc get route seaweedfs-s3 -n seaweedfs -o jsonpath='{.spec.host}' 2>/dev/null || true)
API_HOST=$(oc whoami --show-server | sed -E 's#^https?://##; s#:[0-9]+$##')
: > "$PLACEHOLDER_REPORT"
sub_host() { # $1=placeholder  $2=host
  [ -n "$2" ] || return 0
  printf '%s\t%s\n' "$1" "$2" >> "$PLACEHOLDER_REPORT"
}
sub_host __DASHBOARD_HOST__ "$DASHBOARD_HOST"
sub_host __EVALHUB_HOST__ "$EVALHUB_HOST"
sub_host __GUARDRAILS_HOST__ "$GUARDRAILS_HOST"
sub_host __QWEN_HOST__ "$QWEN_HOST"
sub_host __S3_HOST__ "$S3_HOST"
sub_host __API_HOST__ "$API_HOST"
echo "placeholder map:"; cat "$PLACEHOLDER_REPORT"

# Files we run textual substitution on (never on the tar itself).
apply_placeholders() { # $1=file
  local f="$1"
  while IFS=$'\t' read -r placeholder host; do
    [ -n "$host" ] || continue
    sed -i.bak "s/${host//./\\.}/${placeholder}/g" "$f"
    rm -f "$f.bak"
  done < "$PLACEHOLDER_REPORT"
}

# --- 3. Postgres dumps ------------------------------------------------------
echo "=== pg_dump evalhub"
oc exec -n evalhub "$PGPOD" -- bash -c 'pg_dump -U "$POSTGRESQL_USER" evalhub' > "$OUT/evalhub.sql"
echo "=== pg_dump mlflow"
oc exec -n evalhub "$PGPOD" -- bash -c 'pg_dump -U "$POSTGRESQL_USER" mlflow' > "$OUT/mlflow.sql"
apply_placeholders "$OUT/evalhub.sql"
apply_placeholders "$OUT/mlflow.sql"
EVALHUB_HOST=${EVALHUB_HOST:-$(oc get route evalhub -n evalhub -o jsonpath='{.spec.host}')}
EVALHUB="https://$EVALHUB_HOST"
TOK=$(oc whoami -t)
# Strip in-flight/pending jobs from the capture (anything still running never
# reaches Completed later and would restore as a permanently-running phantom
# row on the demo cluster). pg_dump empties search_path, so all appended SQL is
# schema-qualified (public.*). On the final capture after all jobs complete
# these deletes match nothing.
cat >> "$OUT/evalhub.sql" <<'SQL'

-- appended by backup-prebaked.sh: drop jobs that were still in flight or pending at capture time
DELETE FROM public.evaluations WHERE status IN ('running', 'pending');
SQL
# Wrapper (outer) runs of the in-flight jobs, by runName == job name, with their tag rows.
INFLIGHT_NAMES=$(curl -sk -H "Authorization: Bearer $TOK" -H "X-Tenant: evalhub" \
    "$EVALHUB/api/v1/evaluations/jobs" | python3 -c "
import json,sys
d=json.load(sys.stdin)
names=[j['name'] for j in d.get('items',[]) if j.get('status',{}).get('state') in ('running','pending')]
print(','.join(repr(n) for n in names))")
if [ -n "$INFLIGHT_NAMES" ]; then
  OUTER=$(oc exec -n evalhub "$PGPOD" -- bash -c "psql -U postgres -d mlflow -tAc \"SELECT run_uuid FROM public.tags WHERE key='mlflow.runName' AND value IN ($INFLIGHT_NAMES)\"" || true)
  if [ -n "$OUTER" ]; then
    IDS=$(echo "$OUTER" | sed "s/^/'/; s/$/'/" | paste -sd, -)
    cat >> "$OUT/mlflow.sql" <<SQL

-- appended by backup-prebaked.sh: drop wrapper runs of in-flight jobs and their tags
DELETE FROM public.tags WHERE run_uuid IN ($IDS);
DELETE FROM public.metrics WHERE run_uuid IN ($IDS);
DELETE FROM public.params WHERE run_uuid IN ($IDS);
DELETE FROM public.latest_metrics WHERE run_uuid IN ($IDS);
DELETE FROM public.runs WHERE run_uuid IN ($IDS);
SQL
    echo "stripped in-flight wrapper runs: $IDS"
  else
    echo "no in-flight wrapper runs found"
  fi
else
  echo "no in-flight jobs — no wrapper stripping needed"
fi

# --- 4. S3 artifact pull (port-forward + local boto3) ------------------------
echo "=== pulling s3://mlflow and s3://evalhub via port-forward"
rm -rf "$OUT/artifacts"
mkdir -p "$OUT/artifacts"
python3 -m venv "$OUT/.venv"
"$OUT/.venv/bin/pip" -q install boto3
oc port-forward -n seaweedfs svc/seaweedfs 18333:8333 >/dev/null 2>&1 &
PF_PID=$!
trap 'kill $PF_PID 2>/dev/null || true' EXIT
for i in $(seq 1 30); do curl -fsS -o /dev/null http://127.0.0.1:18333/ 2>/dev/null && break; sleep 2; done
AWS_ACCESS_KEY_ID=$(oc get secret seaweedfs-secret -n seaweedfs -o jsonpath='{.data.AWS_ACCESS_KEY_ID}' | base64 -d) \
AWS_SECRET_ACCESS_KEY=$(oc get secret seaweedfs-secret -n seaweedfs -o jsonpath='{.data.AWS_SECRET_ACCESS_KEY}' | base64 -d) \
"$OUT/.venv/bin/python3" - "$OUT/artifacts" <<'PY'
import boto3, os, sys
dest = sys.argv[1]
s3 = boto3.client("s3", endpoint_url="http://127.0.0.1:18333",
                  aws_access_key_id=os.environ["AWS_ACCESS_KEY_ID"],
                  aws_secret_access_key=os.environ["AWS_SECRET_ACCESS_KEY"])
for bucket in ("mlflow", "evalhub"):
    n = 0
    for page in s3.get_paginator("list_objects_v2").paginate(Bucket=bucket):
        for obj in page.get("Contents", []):
            key = obj["Key"]
            target = os.path.join(dest, bucket, key)
            os.makedirs(os.path.dirname(target), exist_ok=True)
            s3.download_file(bucket, key, target)
            n += 1
    print(f"{bucket}: {n} objects")
PY
kill $PF_PID 2>/dev/null || true
trap - EXIT
rm -rf "$OUT/.venv"
# Drop AppleDouble/macOS junk that leaked in from the local filesystem
find "$OUT/artifacts" -name '._*' -delete
find "$OUT/artifacts" -name '.DS_Store' -delete
# Placeholder-substitute text artifacts in place (leaves binaries untouched).
find "$OUT/artifacts" -type f \( -name '*.html' -o -name '*.json' -o -name '*.jsonl' \
  -o -name '*.csv' -o -name '*.log' -o -name '*.txt' -o -name '*.md' \) -print0 |
while IFS= read -r -d '' f; do apply_placeholders "$f"; done

# --- 5. EvalHub job JSONs + evaluation cards ---------------------------------
EVALHUB="https://$EVALHUB_HOST"
TOK=$(oc whoami -t)
if [ -z "${JOB_IDS:-}" ]; then
  echo "=== auto-detecting the 6 newest completed garak jobs"
  JOB_IDS=$(curl -sk -H "Authorization: Bearer $TOK" -H "X-Tenant: evalhub" \
      "$EVALHUB/api/v1/evaluations/jobs" | python3 -c "
import json,sys
d=json.load(sys.stdin)
jobs=[j for j in d.get('items',[]) if j.get('status',{}).get('state')=='completed']
jobs.sort(key=lambda j: j.get('resource',{}).get('created_at',''), reverse=True)
print(' '.join(j['resource']['id'] for j in jobs[:6]))")
fi
echo "capturing jobs: $JOB_IDS"
for id in $JOB_IDS; do
  curl -sk -H "Authorization: Bearer $TOK" -H "X-Tenant: evalhub" \
    "$EVALHUB/api/v1/evaluations/jobs/$id" > "$OUT/jobs/job-$id.json"
  apply_placeholders "$OUT/jobs/job-$id.json"
done
# evaluation-card.json: the metrics live under the inner run (results.benchmarks[0].mlflow_run_id),
# the env card under the OUTER wrapper run (runName == job name). Keep both.
INNER_RUNS=()
OUTER_RUNS=()
for id in $JOB_IDS; do
  RUN=$(python3 -c "import json;d=json.load(open('$OUT/jobs/job-$id.json'));print(d['results']['benchmarks'][0].get('mlflow_run_id',''))")
  [ -n "$RUN" ] || { echo "FATAL: job $id has no mlflow_run_id in results.benchmarks[0]" >&2; exit 1; }
  NAME=$(python3 -c "import json;d=json.load(open('$OUT/jobs/job-$id.json'));print(d['name'])")
  OUTER=$(oc exec -n evalhub "$PGPOD" -- bash -c "psql -U postgres -d mlflow -tAc \"SELECT run_uuid FROM tags WHERE key='mlflow.runName' AND value='$NAME'\"" || true)
  INNER_RUNS+=("$RUN")
  while IFS= read -r u; do [ -n "$u" ] && OUTER_RUNS+=("$u"); done <<< "${OUTER:-}"
  echo "job $id  inner=$RUN  outer(s)=${OUTER:-<none>}"
  CARD=""
  for candidate in "$RUN" ${OUTER:-}; do
    [ -z "$candidate" ] && continue
    CARD=$(find "$OUT/artifacts/mlflow" -name 'evaluation-card.json' -path "*/${candidate}/*" 2>/dev/null | head -1 || true)
    [ -n "$CARD" ] && break
  done
  if [ -n "$CARD" ]; then
    cp "$CARD" "$OUT/jobs/evaluation-card-$id.json"
    echo "evaluation-card for $id ← $CARD"
  else
    echo "WARNING: no evaluation-card.json found for job $id (inner=$RUN outer=${OUTER:-none})" >&2
  fi
done

# --- 5b. scrub tokens from text artifacts (fail-closed afterwards) -----------
echo "=== scrubbing tokens"
find "$OUT" -type f \( -name '*.html' -o -name '*.json' -o -name '*.jsonl' \
  -o -name '*.csv' -o -name '*.log' -o -name '*.txt' -o -name '*.md' -o -name '*.sql' \) -print0 |
while IFS= read -r -d '' f; do
  sed -i.bak -E 's/eyJ[A-Za-z0-9._-]{30,}/[REDACTED-JWT]/g; s/Bearer [A-Za-z0-9._-]{20,}/Bearer [REDACTED]/g' "$f"
  rm -f "$f.bak"
done

# --- 5c. prune artifacts belonging to stale/foreign runs ---------------------
# mlflow outer (wrapper) runs carry runName = job name; inner runs are the
# results.benchmarks[0].mlflow_run_id values above. Keep only those prefixes.
KEEP=$(printf '%s\n' "${INNER_RUNS[@]}" ${OUTER_RUNS[@]} | sed '/^$/d')
echo "$KEEP" > "$OUT/.keep-runs"
python3 - "$OUT" <<'PY'
import os, sys
out = sys.argv[1]
keep = set(l.strip() for l in open(os.path.join(out, ".keep-runs")) if l.strip())
pruned = kept = 0
root = os.path.join(out, "artifacts")
for dirpath, dirs, files in os.walk(root):
    for name in files:
        path = os.path.join(dirpath, name)
        if not any(run_id in path for run_id in keep):
            os.remove(path); pruned += 1
        else:
            kept += 1
# drop now-empty dirs
for dirpath, dirs, files in os.walk(root, topdown=False):
    if dirpath != root and not os.listdir(dirpath):
        os.rmdir(dirpath)
print(f"artifacts: kept {kept}, pruned {pruned}")
PY
rm -f "$OUT/.keep-runs"

# --- 6. manifest --------------------------------------------------------------
python3 - "$OUT" $JOB_IDS <<'PY'
import hashlib, json, os, sys
out, job_ids = sys.argv[1], sys.argv[2:]
files = {}
for root, dirs, names in os.walk(out):
    for n in names:
        p = os.path.join(root, n)
        rel = os.path.relpath(p, out)
        if rel in ("manifest.json", "placeholders.txt"):
            continue
        with open(p, "rb") as fh:
            files[rel] = hashlib.sha256(fh.read()).hexdigest()
manifest = {"date": os.path.basename(out.rstrip("/")), "jobs": job_ids, "files": files}
with open(os.path.join(out, "manifest.json"), "w") as fh:
    json.dump(manifest, fh, indent=2)
print(f"manifest: {len(files)} files hashed")
PY

# --- 7. fail-closed scrub gates ----------------------------------------------
echo "=== scrub gates"
fail=0
if grep -rInE 'eyJ[A-Za-z0-9_-]{20,}' "$OUT" --exclude-dir=.venv >/dev/null; then
  echo "FATAL: JWT-like token found in capture" >&2; fail=1
fi
if grep -rInE 'Bearer [A-Za-z0-9._-]{20,}' "$OUT" --exclude-dir=.venv >/dev/null; then
  echo "FATAL: Bearer token found in capture" >&2; fail=1
fi
if grep -rInE '(opentlc\.com|openshiftapps\.com|sandbox[0-9]+\.|redhatcloud\.com)' "$OUT" --exclude-dir=.venv --exclude=placeholders.txt >/dev/null; then
  echo "FATAL: cluster-specific hostname remains in capture" >&2; grep -rInE '(opentlc\.com|openshiftapps\.com|sandbox[0-9]+\.|redhatcloud\.com)' "$OUT" --exclude-dir=.venv --exclude=placeholders.txt | head -5 >&2; fail=1
fi
if grep -rInE '(sbatters-prebak|sbatters-demo)' "$OUT" --exclude-dir=.venv --exclude=placeholders.txt >/dev/null; then
  echo "FATAL: cluster name remains in capture" >&2; fail=1
fi
[ "$fail" = "0" ] || { echo "capture FAILED scrub gates — do not commit anything from $OUT" >&2; exit 1; }
echo "scrub gates passed"
echo "=== done. Next: review $OUT, then build the chart payload with scripts/package-prebaked.sh"
