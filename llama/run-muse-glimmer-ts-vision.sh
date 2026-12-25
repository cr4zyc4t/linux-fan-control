#!/usr/bin/env bash
# Run Muse-Glimmer-1.5-30B (Q4_K_XL) + DFlash-2 drafter on both GPUs with tensor split (-sm tensor)
# and the vision projector (mmproj) offloaded to GPU.
# Uses the llama.cpp-dflash2-tp worktree build so DFlash-2 runs under -sm tensor across both GPUs
# (-devd CUDA0,CUDA1), keeping DFlash target features GPU-resident in the Meta() device buffer
# (no host copies).
# Tensor split is what uses NCCL + CUDA P2P between the cards; -ub 2048 follows the P2P guide
# for RTX 30 cards. --spec-draft-n-ubatch 512 trims the draft compute buffer (~1.5 GiB/GPU saved)
# at no measurable prompt-speed cost.
# Offloading mmproj (~2.6 GiB total with --image-max-tokens 2048: ~2.0 GiB weights + ~0.67 GiB
# compute/output buffers) onto CUDA1 requires lowering the shared KV pool from 1100K
# (see run-muse-glimmer-ts.sh) to 780K (-c 798720, capped at 512K per slot across 2 slots),
# leaving ~0.8 GiB free VRAM on CUDA1 and ~3.3 GiB free on CUDA0.
# CUDA_VISIBLE_DEVICES lists the physical GPUs in that order, so the -dev/-devd/-mmdev order
# below matches it.
set -euo pipefail

LLAMA_SERVER="${LLAMA_SERVER:-/home/toanvq/llama/llama.cpp-dflash2-tp/build/bin/llama-server}"
# One container subfolder per model under /mnt/data/hf-models (NVMe), so future
# models get their own directory instead of cluttering the shared root. Copied
# from the Hugging Face cache (USB /dev/sda): cold page-cache loads from the USB
# drive stall on UAS 30s timeouts.
MODEL_DIR="${MODEL_DIR:-/mnt/data/hf-models/Muse-Glimmer-1.5-30B}"
MODEL="${MODEL:-$MODEL_DIR/Muse-Glimmer-1.5-30B-UD-Q4_K_XL.gguf}"
DRAFT="${DRAFT:-$MODEL_DIR/dflash-Muse-Glimmer-1.5-30B-Q4_K_M.gguf}"
MMPROJ="${MMPROJ:-$MODEL_DIR/mmproj-Muse-Glimmer-1.5-30B-Q8_0.gguf}"
LORA="${LORA:-$MODEL_DIR/Muse-Glimmer-1.5-30B-Uncensored-LoRA.gguf}"
LORA_SCALE="${LORA_SCALE:-1.0}"
MMPROJ_DEVICE="${MMPROJ_DEVICE:-CUDA1}"
# Per-image token cap; default is 1024 (32x32 cap for this projector), model max is 4096.
IMAGE_MAX_TOKENS="${IMAGE_MAX_TOKENS:-2048}"
HOST="${HOST:-127.0.0.1}"
PORT="${PORT:-8889}"

# Default to both physical GPUs (CUDA0, CUDA1). An explicitly set value wins.
export CUDA_VISIBLE_DEVICES="${CUDA_VISIBLE_DEVICES:-0,1}"

# P2P guide: try NCCL reading from the other card on 2x RTX 30 AMD CPU lanes and measure
# (NCCL_P2P_READ_ENABLE=0 ./run-muse-glimmer-ts-vision.sh to compare). The guide warns it
# slowed llama.cpp prompts on two other CPU-lane machines, so keep whichever times faster.
export NCCL_P2P_READ_ENABLE="${NCCL_P2P_READ_ENABLE:-1}"

for f in "$LLAMA_SERVER" "$MODEL" "$DRAFT" "$MMPROJ" "$LORA"; do
    [[ -f "$f" ]] || { echo "missing file: $f" >&2; exit 1; }
done

# Vision projector offloaded to a single GPU (default CUDA1).
vision_args=(-mm "$MMPROJ" -mmdev "$MMPROJ_DEVICE" --mmproj-offload --image-max-tokens "$IMAGE_MAX_TOKENS")

exec "$LLAMA_SERVER" \
    -m "$MODEL" \
    -dev CUDA0,CUDA1 -mg 0 -sm tensor -ngl 99 \
    -c 798720 -b 4096 -ub 2048 -np 2 -kvu --kv-unified-per-slot 524288 \
    -ctk q8_0 -ctv q8_0 -fa on \
    -cram 32768 \
    "${vision_args[@]}" \
    --spec-type draft-dflash2 -md "$DRAFT" -devd CUDA0,CUDA1 -ngld 99 \
    --spec-draft-n-max 7 --spec-draft-n-ubatch 512 -ctkd q4_0 -ctvd q4_0 \
    --temp 1.0 --top-p 0.95 --top-k 64 --min-p 0 \
    --host "$HOST" --port "$PORT" \
    "$@"
