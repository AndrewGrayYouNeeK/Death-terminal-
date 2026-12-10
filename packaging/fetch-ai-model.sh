#!/usr/bin/env bash
# Fetch the built-in AI model (Qwen2.5-Coder 0.5B Instruct, Q4_K_M GGUF,
# Apache-2.0) and its license for release packages, pinned by revision and
# SHA-256. The model is never committed to git.
#
#   dir=$(bash packaging/fetch-ai-model.sh <dir>)
#   zig build release -Dpackages=true -Dai-model-dir="$dir"
#
# Keep these in sync with src/ai/builtin.zig (model_url, model_sha256).
set -euo pipefail

DIR=${1:?dir}
REV=ebb2015119c907b064c512bf053e945850b5875f
BASE="https://huggingface.co/Qwen/Qwen2.5-Coder-0.5B-Instruct-GGUF/resolve/$REV"
MODEL=qwen2.5-coder-0.5b-instruct-q4_k_m.gguf
MODEL_SHA=1d9614638d18024d0fbb36575a15f1302a3adf044df10345688ec4f6e1c4ff32
LICENSE_SHA=832dd9e00a68dd83b3c3fb9f5588dad7dcf337a0db50f7d9483f310cd292e92e

mkdir -p "$DIR"
fetch() { # url dest sha
  if [ -f "$2" ] && echo "$3  $2" | sha256sum -c --status 2>/dev/null; then return 0; fi
  curl -fL --retry 4 --retry-delay 5 -o "$2.part" "$1" >&2
  if ! echo "$3  $2.part" | sha256sum -c --status; then
    echo "checksum mismatch for $1" >&2
    rm -f "$2.part"
    exit 1
  fi
  mv "$2.part" "$2"
}
fetch "$BASE/$MODEL" "$DIR/$MODEL" "$MODEL_SHA"
fetch "$BASE/LICENSE" "$DIR/LICENSE-qwen2.5-coder.txt" "$LICENSE_SHA"
cd "$DIR" && pwd
