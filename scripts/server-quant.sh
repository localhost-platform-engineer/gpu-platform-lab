#!/usr/bin/env bash
# Prints the quantization of the model a backend is serving RIGHT NOW (e.g. q4_k_m),
# read from llama.cpp's /v1/models, which reports the GGUF file name as the model id.
# Used by `make bench` so a benchmark can't be labelled with the wrong quantization.
#   usage: scripts/server-quant.sh in-cluster|native
set -euo pipefail
case "${1:-}" in
  in-cluster) host=model.localtest.me ;;
  native)     host=model-gpu.localtest.me ;;
  *) echo "usage: $0 in-cluster|native" >&2; exit 2 ;;
esac

if ! body=$(curl -sf -m 5 "http://$host/v1/models"); then
  echo "Backend '$1' isn't answering at http://$host/v1/models." >&2
  [ "$1" = native ] && echo "Start it first: make native-up NATIVE_SLOTS=32" >&2
  exit 1
fi

# id looks like "/models/qwen2.5-1.5b-instruct-q4_k_m.gguf" -> "q4_k_m"
echo "$body" | python3 -c '
import json, re, sys
model_id = json.load(sys.stdin)["data"][0]["id"].lower()
m = re.search(r"-(q\d[a-z0-9_]*|f16|bf16|f32)\.gguf$", model_id)
print(m.group(1) if m else "unknown")
'
