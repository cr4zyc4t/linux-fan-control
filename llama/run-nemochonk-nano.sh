#!/usr/bin/env bash
# Run NemoChonk-Nano-95B-A7B-Preview (UD-Q4_K_XL) + MTP Q8_0 drafter + Pixtral vision (CPU)
# across both GPUs with layer split, 512K Q8_0 KV cache, and 100% PCIe MoE expert streaming.
#
# Layout & key choices (2x RTX 3080 20GB, 94 GiB RAM):
# - Layer split 62:38 (-sm layer -ts 62,38) with -fitt 400 (--fit-target 400 MiB per GPU):
#   leaves ~400 MiB truly allocatable VRAM (~800 MiB below 20,480 MiB in nvidia-smi, since
#   NVIDIA reserves ~406 MiB per card) and balances CUDA0 and CUDA1 evenly, giving -ub 2048
#   and ~25.7 GiB total decode MoE cache (~14.3 GiB base + ~11.4 GiB borrowed compute).
# - MTP drafter pinned to CUDA1 (-devd CUDA1): matches target model.dev_output(), keeping
#   h_nextn hidden states GPU-resident on CUDA1 (zero host copy per prefill/verify step).
#   Draft ubatch is capped at 512 (--spec-draft-n-ubatch 512) to spare CUDA1 VRAM for the
#   MoE cache without slowing down the fully VRAM-resident 1-layer MTP head.
# - MoE expert cache (-cmoe --moe-cache-fit --moe-cache-cpu-share 0 -lm dio):
#   loads all 28 layers' routed experts (~44.6 GiB) into pinned CUDA host memory via Direct
#   I/O (avoids duplicating 45 GiB in the Linux page cache), fills all remaining VRAM on
#   both GPUs with cached experts, auto-sizes -b/-ub (borrowing compute buffers during
#   decode on CUDA), and streams 100% of cache misses over PCIe via in-graph DMA.
# - Vision projector (Pixtral) forced to CPU (-mmdev none --no-mmproj-offload) to keep
#   maximum VRAM available for the MoE expert cache.
# - Sampling follows Mistral 5 / Unsloth defaults (temp=1.0, top_p=1.0, min_p=0.005, with
#   --top-k 0 to disable llama.cpp's default top-k=40).
set -euo pipefail

LLAMA_SERVER="${LLAMA_SERVER:-/home/toanvq/llama/llama.cpp/build/bin/llama-server}"
# Per-model container subfolder on NVMe (/mnt/data/hf-models), copied from the Hugging Face
# cache on USB /dev/sda to avoid UAS 30s read timeouts.
MODEL_DIR="${MODEL_DIR:-/mnt/data/hf-models/NemoChonk-Nano-95B-A7B-Preview}"
MODEL="${MODEL:-$MODEL_DIR/NemoChonk-Nano-95B-A7B-Preview-UD-Q4_K_XL-00001-of-00002.gguf}"
DRAFT="${DRAFT:-$MODEL_DIR/mtp-NemoChonk-Nano-95B-A7B-Preview-Q8_0.gguf}"
MMPROJ="${MMPROJ:-$MODEL_DIR/mmproj-F16.gguf}"
HOST="${HOST:-127.0.0.1}"
PORT="${PORT:-8889}"
TENSOR_SPLIT="${TENSOR_SPLIT:-62,38}"
# Target allocatable free margin per GPU (MiB). Note: nvidia-smi reserves ~406 MiB/GPU,
# so FIT_TARGET=400 leaves ~400 MiB truly free (~800 MiB below 20,480 MiB in nvidia-smi).
FIT_TARGET="${FIT_TARGET:-400}"

# Default to both physical GPUs (CUDA0, CUDA1). An explicitly set value wins.
export CUDA_VISIBLE_DEVICES="${CUDA_VISIBLE_DEVICES:-0,1}"

required_files=("$LLAMA_SERVER" "$MODEL" "$DRAFT" "$MMPROJ")
if [[ "$MODEL" == *-00001-of-00002.gguf ]]; then
    required_files+=("${MODEL%-00001-of-00002.gguf}-00002-of-00002.gguf")
fi

for f in "${required_files[@]}"; do
    [[ -f "$f" ]] || { echo "missing file: $f" >&2; exit 1; }
done

# Vision projector (Pixtral) forced to CPU (never offloaded to GPU).
vision_args=(-mm "$MMPROJ" -mmdev none --no-mmproj-offload)

exec "$LLAMA_SERVER" \
    -m "$MODEL" \
    -dev CUDA0,CUDA1 -mg 0 -sm layer -ts "$TENSOR_SPLIT" -ngl 99 \
    -cmoe --moe-cache-fit -fitt "$FIT_TARGET" --moe-cache-cpu-share 0 -lm dio \
    -c 524288 -np 1 \
    -ctk q8_0 -ctv q8_0 -fa on \
    -cram 16384 \
    "${vision_args[@]}" \
    --spec-type draft-mtp -md "$DRAFT" -devd CUDA1 -ngld 99 \
    --spec-draft-n-max 4 --spec-draft-p-min 0.6 --spec-draft-n-ubatch 512 \
    -ctkd q4_0 -ctvd q4_0 \
    --temp 1.0 --top-p 1.0 --top-k 0 --min-p 0.005 \
    --host "$HOST" --port "$PORT" \
    "$@"
