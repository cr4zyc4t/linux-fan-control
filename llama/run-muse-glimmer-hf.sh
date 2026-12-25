#!/usr/bin/env bash
# Run Muse-Glimmer-1.5-30B (Q4_K_XL) + DFlash-2 drafter + Uncensored LoRA on physical GPU 1.
# CUDA_VISIBLE_DEVICES remaps that card to logical CUDA0, used by -dev/-devd below.
set -euo pipefail

LLAMA_SERVER="${LLAMA_SERVER:-/home/toanvq/llama/llama.cpp/build/bin/llama-server}"
SNAPSHOT="/home/toanvq/.cache/huggingface/hub/models--unsloth--Muse-Glimmer-1.5-30B-GGUF/snapshots/ed6648bec6218743a833b54606b4ab8a6fce0d87"
MODEL="${MODEL:-$SNAPSHOT/Muse-Glimmer-1.5-30B-UD-Q4_K_XL.gguf}"
DRAFT="${DRAFT:-$SNAPSHOT/dflash-Muse-Glimmer-1.5-30B-Q4_K_M.gguf}"
# The Q8_0 mmproj lives in its own snapshot (the main snapshot has no Q8_0 file).
MMPROJ_SNAPSHOT="/home/toanvq/.cache/huggingface/hub/models--unsloth--Muse-Glimmer-1.5-30B-GGUF/snapshots/3fd47b689ebdc2e160b537717cae869a85e1811a"
MMPROJ="${MMPROJ:-$MMPROJ_SNAPSHOT/mmproj-Muse-Glimmer-1.5-30B-Q8_0.gguf}"
LORA="${LORA:-/home/toanvq/.cache/huggingface/hub/models--AtomicChat--Muse-Glimmer-1.5-30B-Uncensored-GGUF/snapshots/e7a89419e5ef0e888720dd2eca9c7e76fdbfb9a2/Muse-Glimmer-1.5-30B-Uncensored-LoRA.gguf}"
LORA_SCALE="${LORA_SCALE:-1.0}"
HOST="${HOST:-127.0.0.1}"
PORT="${PORT:-8889}"
# Per-image token cap; default is 1024 (32x32 cap for this projector), model max is 4096.
IMAGE_MAX_TOKENS="${IMAGE_MAX_TOKENS:-2048}"

# Default to physical GPU 0 (logical CUDA0). An explicitly set value wins.
export CUDA_VISIBLE_DEVICES="${CUDA_VISIBLE_DEVICES:-0}"

for f in "$LLAMA_SERVER" "$MODEL" "$DRAFT" "$MMPROJ" "$LORA"; do
    [[ -f "$f" ]] || { echo "missing file: $f" >&2; exit 1; }
done

# Vision projector is forced to CPU (never offloaded to CUDA0).
vision_args=(-mm "$MMPROJ" -mmdev none --no-mmproj-offload --image-max-tokens "$IMAGE_MAX_TOKENS")

exec "$LLAMA_SERVER" \
    -m "$MODEL" --lora-scaled "$LORA:$LORA_SCALE" \
    -dev CUDA0 -mg 0 -sm none -ngl 99 \
    -c 288768 -b 4096 -ub 1024 -np 1 \
    -ctk q8_0 -ctv q8_0 -fa on \
    -cram 16384 \
    "${vision_args[@]}" \
    --spec-type draft-dflash2 -md "$DRAFT" -devd CUDA0 -ngld 99 \
    --spec-draft-n-max 7 -ctkd q4_0 -ctvd q4_0 \
    --temp 1.0 --top-p 0.95 --top-k 64 --min-p 0 \
    --host "$HOST" --port "$PORT" \
    "$@"
