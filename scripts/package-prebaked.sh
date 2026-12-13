#!/usr/bin/env bash
# package-prebaked.sh — turn a captured local/prebaked/<date>/ into the chart
# payload at charts/ai-safety-demo/files/prebaked/ so the seed-prebaked-results
# hook can restore it at install time.
#
# The payload is a single gzip tarball split into ~500 KiB chunks (ConfigMap
# objects cap at ~1 MiB). The hook mounts every chunk and reassembles.
#
# Usage: scripts/package-prebaked.sh local/prebaked/2026-12-12
set -euo pipefail

IN="${1:?usage: package-prebaked.sh local/prebaked/<date>}"
[ -f "$IN/manifest.json" ] || { echo "FATAL: $IN/manifest.json not found — run backup-prebaked.sh first" >&2; exit 1; }
DEST="charts/ai-safety-demo/files/prebaked"
echo "=== packaging $IN → $DEST"

# Re-run the fail-closed scrub gates on the captured tree before committing it.
if grep -rInE 'eyJ[A-Za-z0-9._-]{30,}|Bearer [A-Za-z0-9._-]{20,}' "$IN" --exclude-dir=.venv --exclude=placeholders.txt >/dev/null; then
  echo "FATAL: token found in $IN — refusing to package" >&2; exit 1
fi
if find "$IN" -name '._*' | grep -q .; then
  echo "FATAL: AppleDouble files remain in $IN — refusing to package" >&2; exit 1
fi
if grep -rInE '(opentlc\.com|openshiftapps\.com|sandbox[0-9]+\.|redhatcloud\.com|sbatters-prebak|sbatters-demo)' "$IN" --exclude-dir=.venv --exclude=placeholders.txt >/dev/null; then
  echo "FATAL: cluster-specific hostname/name remains in $IN — refusing to package" >&2; exit 1
fi

rm -rf "$DEST"
mkdir -p "$DEST"

TARBALL="$DEST/.payload.tar.gz.tmp"
tar -czf "$TARBALL" -C "$IN" evalhub.sql mlflow.sql artifacts jobs manifest.json
echo "tarball: $(du -h "$TARBALL" | cut -f1)"

CHUNK=491520  # 480 KiB — keeps each file under the pre-commit hook's 500 KB limit
split -b "$CHUNK" -d -a 3 "$TARBALL" "$DEST/payload.tar.gz.part-"
rm "$TARBALL"

# Keep the manifest loose so reviewers can see what is in the payload.
cp "$IN/manifest.json" "$DEST/manifest.json"

echo "chunks:"; ls -lh "$DEST"
echo
echo "Next steps:"
echo "  git add charts/ai-safety-demo/files/prebaked"
echo "  (chart files/ are binary — no meaningful diff)"
echo "  git commit on the feature branch"
