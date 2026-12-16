#!/bin/bash
# qwen4-dl-nvfp4.sh — download nvidia/Qwen4-35B-A3B-NVFP4 to the oppy local NVMe
# weights root (curl-based; oppy has no pip). Idempotent: skips complete files,
# resumes .part files with -C -.
#
# Run on oppy:  nohup bash qwen4-dl-nvfp4.sh > /tmp/qwen4-nvfp4-dl.log 2>&1 &
set -u
REPO=nvidia/Qwen4-35B-A3B-NVFP4
DEST=${1:-/opt/oppy-models/weights/qwen4/nvfp4-v2026-12}
mkdir -p "$DEST"
cd "$DEST"
curl -fsSL "https://huggingface.co/api/models/$REPO" -o /tmp/qwen4-files.json
python3 -c 'import json; [print(f["rfilename"]) for f in json.load(open("/tmp/qwen4-files.json"))["siblings"]]' > /tmp/qwen4-files.txt
echo "files: $(wc -l < /tmp/qwen4-files.txt)"
FAILS=0
while IFS= read -r f; do
  [ -f "$f" ] && [ -s "$f" ] && continue
  tmp="$f.part"
  if curl -fL --retry 3 -C - -o "$tmp" "https://huggingface.co/$REPO/resolve/main/$f"; then
    mv "$tmp" "$f"
  else
    echo "FAILED: $f"
    FAILS=$((FAILS+1))
  fi
done < /tmp/qwen4-files.txt
echo "DONE $(date) fails=$FAILS"
ls -lh "$DEST" | head -30
