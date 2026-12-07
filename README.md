# Qwen4-35B-A3B GSQ-RCO on Strata (RTX 3090, sm_86)

A turnkey Docker image that builds the [Strata](https://github.com/alesha-pro/Strata) engine from source for
`sm_86`, downloads the **Qwen4-35B-A3B-GSQ-RCO-Uncensored** pack, prepares it, and serves an OpenAI /
Anthropic compatible API with:

- 256K context on `int8` KV
- DFlash 2 speculative decoding
- CPU vision encoder (reads pictures with 0 MiB of VRAM)
- the uncensored control vector active on every request

Everything is persisted in `./strata-data/` inside the repo (gitignored), so the ~28 GiB download and the one-time
split/pack step happen only on the first start.

## Quick start

```bash
cp .env.example .env
# edit .env: set a real STRATA_API_KEY (openssl rand -hex 24)
# optional: sampling / reasoning_effort overrides
cp strata-data/configs/extra.json.example strata-data/configs/extra.json
docker compose up -d --build
docker compose logs -f
```

The first start downloads the pack and packs the model (several minutes). When it is ready:

```bash
curl -s http://127.0.0.1:8080/v1/models \
  -H "Authorization: Bearer $STRATA_API_KEY"

curl -s http://127.0.0.1:8080/v1/chat/completions \
  -H "Authorization: Bearer $STRATA_API_KEY" \
  -H "Content-Type: application/json" \
  -d '{"model":"qwen4-35b-a3b-gsq-rco-uncensored","max_tokens":128,
       "messages":[{"role":"user","content":"Reply with exactly one word: pong"}]}'
```

## Monitoring

The Terminal is included in the image. A wrapper points it at the running server and passes the API key automatically:

```bash
docker exec strata-qwen4 strata monitor --once          # one snapshot
docker exec strata-qwen4 strata monitor --once --json   # same, JSON
docker exec -it strata-qwen4 strata monitor             # live TUI
```

Without the wrapper: `/opt/strata/terminal/bin/strata monitor --once --url http://127.0.0.1:8080`.

## Configuration

All settings are environment variables (see `.env.example`):

| Variable | Default | Meaning |
|---|---|---|
| `STRATA_PORT` | `8080` | host and container port |
| `STRATA_BIND` | `127.0.0.1` | host interface to publish on (`0.0.0.0` exposes it to the LAN) |
| `STRATA_API_KEY` | empty | bearer / `x-api-key` key; empty = no auth |
| `SERVED_MODEL_NAME` | `qwen4-35b-a3b-gsq-rco-uncensored` | id reported by `/v1/models` |
| `CONTEXT_LENGTH` | `262144` | max context tokens |
| `KV_CACHE` | `int8` | `int8`, `q4_0`, `k8v4` or `fp16` |
| `STRATA_VISION` | `1` | `1` reads pictures, `0` starts text-only (and skips the mmproj download) |
| `STRATA_PARALLEL` | `1` | concurrent request slots; the expert cache becomes `auto` so 2+ slots fit |
| `EXPERT_CACHE` | `10240` (or `auto` when parallel > 1) | GPU expert slots; a number forces it |
| `STRATA_PLE_IO` | `ram` (or `mmap` on low-RAM hosts) | n-gram (PLE) table: `ram`, `mmap`, `direct` or `auto` |
| `STRATA_LOW_RAM` | `auto` | `1` forces file-backed experts (auto: on hosts with <28 GiB RAM) |
| `GPU_ID` | `0` | host GPU reserved by compose |
| `STRATA_CONFIG` | generated | use your own run config JSON |

Examples:

```bash
# text only (no mmproj, no picture reader)
STRATA_VISION=0 docker compose up -d

# two concurrent requests at the default 256K: the expert cache shrinks to fit (DFlash2 stays on)
STRATA_PARALLEL=2 docker compose up -d

# faster per-request: keep all experts resident and lower the context instead
STRATA_PARALLEL=2 CONTEXT_LENGTH=65536 docker compose up -d
```

### Sampling and reasoning effort

The run config is regenerated on every start, so put persistent overrides in
`./strata-data/configs/extra.json` (automatically merged), or pass `STRATA_EXTRA_CONFIG` as inline JSON.
A tracked template is provided:

```bash
cp strata-data/configs/extra.json.example strata-data/configs/extra.json
```

Then edit `extra.json` (it is gitignored; the `.example` is not):

```json
{
  "reasoning_effort": "xhigh",
  "sampling": {
    "temperature": 0.7,
    "top_p": 0.8,
    "top_k": 20,
    "repetition_penalty": 1.05
  }
}
```

- `reasoning_effort` is the thinking level for requests that do not name one (`none`, `low`, `medium`, `high`, `xhigh` for Qwen4).
- `sampling` supplies defaults for fields a request leaves out (temperature, top_p, top_k, min_p, repetition_penalty, frequency_penalty, presence_penalty, penalty_last_n, seed).
- `"extra_args": [...]` appends engine flags to the generated arguments.
- Restart with `docker compose up -d` to apply the file. Settings managed by the container (`args`, `vision`, `port`, `parallel`, paths) cannot be overridden there.

## Requirements

- NVIDIA driver with CUDA 12.8+ support (the image ships the CUDA 12.8 runtime)
- [NVIDIA Container Toolkit](https://docs.nvidia.com/datacenter/cloud-native/container-toolkit/)
  and Docker / Docker Compose
- at least ~60 GiB free in `./strata-data/` for the download, trunk and pack

## How it works

1. `Dockerfile` clones a pinned Strata commit and compiles the CUDA engine (`sm_86`) and the CPU
   vision encoder.
2. `entrypoint.sh` downloads the GGUF pack with `hf`, splits the trunk
   (`terminal/tools/qwen4_split_gguf.py`), builds the native pack + tokenizer (`terminal/tools/iq_pack.py`),
   writes `/data/configs/strata.json` (including the `tokenizer` and `vision` sections), and runs
   `terminal/serve/server.py`.
3. Finished steps are marked (`.download-complete`, `native_experts.txt`, `tokenizer/vocab.json`), so a
   restart or an interrupted first start resumes instead of redoing them.

To rebuild the prepared files from scratch, remove `./strata-data/packs` and
`./strata-data/models/.download-complete` (or the whole `./strata-data` directory).
