# llama-benchy run: Muse-Glimmer-1.5-30B + DFlash-2

Server config comes from `../run-muse-glimmer.sh` as currently edited:

- context `-c 288768` (max that fits 20 GB VRAM)
- `-ctk/-ctv q8_0`, `-fa on`
- `--spec-type draft-dflash2`, `--spec-draft-n-max 7`
- draft KV: `-ctkd/-ctvd q4_0`
- `CUDA0` only, vision projector on CPU, `-np 1`
- `--api-key` set by the systemd unit (`toanvq-llama-muse.service`)

Output naming rule: every file written under `benchy/` must include the model name and a
timestamp (`YYYYMMDD-HHMMSS`) so successive runs never overwrite each other:

```bash
MODEL=muse-glimmer
TS=$(date +%Y%m%d-%H%M%S)
RESULT="benchy/result-${MODEL}-${TS}.md"
LOG="benchy/bench-${MODEL}-${TS}.log"
SERVER_LOG="benchy/server-${MODEL}-${TS}.log"
```

Set `API_KEY` to the key passed to the server's `--api-key` (the one in
`../toanvq-llama-muse.service`).

Command used (run from `/home/toanvq/llama/scripts`):

```bash
mkdir -p benchy
MODEL=muse-glimmer
TS=$(date +%Y%m%d-%H%M%S)
RESULT="benchy/result-${MODEL}-${TS}.md"
LOG="benchy/bench-${MODEL}-${TS}.log"
SERVER_LOG="benchy/server-${MODEL}-${TS}.log"
PORT=8889 ./run-muse-glimmer.sh --api-key "$API_KEY" >"$SERVER_LOG" 2>&1 &
SERVER_PID=$!
for i in $(seq 1 90); do
    curl -sf http://127.0.0.1:8889/health >/dev/null && break
    sleep 1
done
uvx llama-benchy \
    --base-url http://127.0.0.1:8889/v1 \
    --api-key "$API_KEY" \
    --model "$MODEL" \
    --tokenizer meta-models/Muse-Glimmer-1.5-30B \
    --pp 2048 --tg 128 \
    --depth 32768 131072 \
    --runs 1 \
    --enable-prefix-caching \
    --latency-mode generation \
    --format md \
    --save-result "$RESULT" 2>&1 | tee "$LOG"
kill "$SERVER_PID" 2>/dev/null || true
wait "$SERVER_PID" 2>/dev/null || true
```

To benchmark against a server that is already running (no start/stop), run just:

```bash
MODEL=muse-glimmer
TS=$(date +%Y%m%d-%H%M%S)
RESULT="benchy/result-${MODEL}-${TS}.md"
LOG="benchy/bench-${MODEL}-${TS}.log"
uvx llama-benchy \
    --base-url http://127.0.0.1:8889/v1 \
    --api-key "$API_KEY" \
    --model "$MODEL" \
    --tokenizer meta-models/Muse-Glimmer-1.5-30B \
    --pp 2048 --tg 128 \
    --depth 32768 131072 \
    --runs 1 \
    --enable-prefix-caching \
    --latency-mode generation \
    --format md \
    --save-result "$RESULT" 2>&1 | tee "$LOG"
```

Outputs:

- `benchy/result-<model>-<timestamp>.md` — benchmark table
- `benchy/bench-<model>-<timestamp>.log` — full llama-benchy console output
- `benchy/server-<model>-<timestamp>.log` — llama-server log (first command only)

`--enable-prefix-caching` benchmarks the cached conversation/context path (`ctx_pp` / `ctx_tg`)
at depths of 32768 and 131072 tokens (128K); depth 0 (fresh prompt) is skipped.

`--tokenizer meta-models/Muse-Glimmer-1.5-30B` loads the exact `tokenizer.json` from the HF
model repo for prompt construction (the GGUF repo has no standalone `tokenizer.json`), so
prompt token counts match the server's tokenizer. Throughput numbers come from the server's
streamed token IDs/usage.
