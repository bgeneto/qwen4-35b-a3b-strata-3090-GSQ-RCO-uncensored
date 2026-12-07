#!/usr/bin/env bash
# Turnkey launcher for the Qwen4-35B-A3B GSQ-RCO pack on Strata (RTX 3090 / sm_86).
#
# First start: downloads the GGUF pack (~28 GiB), splits the trunk, packs it, writes the run config,
# then serves the OpenAI/Anthropic API. Later starts reuse everything in /data (compose.yaml bind-mounts ./strata-data).
#
# Environment (all optional):
#   STRATA_PORT         port to listen on (default 8080; also used by compose.yaml on the host side)
#   STRATA_HOST         address inside the container (default 0.0.0.0 so Docker can publish the port)
#   STRATA_API_KEY      API key; when empty the server runs without a key (only safe with STRATA_BIND=127.0.0.1)
#   SERVED_MODEL_NAME   model name reported by /v1/models (default qwen4-35b-a3b-gsq-rco-uncensored)
#   CONTEXT_LENGTH      max context tokens (default 262144)
#   KV_CACHE            KV cache type: int8 | q4_0 | k8v4 | fp16 (default int8)
#   EXPERT_CACHE        GPU expert cache slots (default 10240; "auto" lets the engine size it)
#   STRATA_VISION       1 | 0: read pictures (default 1; 0 skips the mmproj download and the reader)
#   STRATA_PARALLEL     concurrent request slots (default 1; >1 needs more VRAM for the KV caches)
#   STRATA_LOW_RAM      auto | 0 | 1: mmap the experts/PLE instead of a RAM arena (default: auto by host RAM)
#   STRATA_PLE_IO       ram | mmap | direct | auto (default: ram with enough RAM, else mmap)
#   STRATA_DATA_DIR     data directory (default /data)
#   STRATA_CONFIG       use an existing run config instead of the generated one
#   STRATA_EXTRA_CONFIG       inline JSON merged into the generated config (reasoning_effort, sampling, ...)
#   STRATA_EXTRA_CONFIG_FILE  JSON override file (default: /data/configs/extra.json if it exists)
set -euo pipefail

REPO=/opt/strata

log()  { printf '\n[strata] %s\n' "$*"; }
warn() { printf '[strata] WARNING: %s\n' "$*" >&2; }
die()  { printf '[strata] ERROR: %s\n' "$*" >&2; exit 1; }

DATA_DIR="${STRATA_DATA_DIR:-/data}"
MODEL_DIR="$DATA_DIR/models"
PACK_DIR="$DATA_DIR/packs"
CONFIG_DIR="$DATA_DIR/configs"
LOG_DIR="$DATA_DIR/logs"

PORT="${STRATA_PORT:-8080}"
HOST="${STRATA_HOST:-0.0.0.0}"
KV_CACHE="${KV_CACHE:-int8}"
CONTEXT_LENGTH="${CONTEXT_LENGTH:-262144}"
MODEL_NAME="${SERVED_MODEL_NAME:-qwen4-35b-a3b-gsq-rco-uncensored}"

VISION_ON=1
case "$(printf '%s' "${STRATA_VISION:-1}" | tr 'A-Z' 'a-z')" in
  0|off|no|false) VISION_ON=0 ;;
esac

PARALLEL="${STRATA_PARALLEL:-1}"
case "$PARALLEL" in
  ''|*[!0-9]*)
    warn "STRATA_PARALLEL must be a positive whole number (got '$PARALLEL'); using 1"
    PARALLEL=1
    ;;
esac
if [ "$PARALLEL" -lt 1 ]; then
  warn "STRATA_PARALLEL must be at least 1 (got '$PARALLEL'); using 1"
  PARALLEL=1
fi

# One request keeps all 10,240 experts resident. More slots need VRAM for their KV caches, so by
# default let the engine size the cache to what fits ("auto"); set EXPERT_CACHE to override.
if [ -n "${EXPERT_CACHE:-}" ]; then
  : # explicit
elif [ "$PARALLEL" -gt 1 ]; then
  EXPERT_CACHE=auto
else
  EXPERT_CACHE=10240
fi
if [ "$PARALLEL" -gt 1 ] && [ "$EXPERT_CACHE" != "auto" ]; then
  case "${CONTEXT_LENGTH:-}" in
    ''|*[!0-9]*) ;;
    *) if [ "$CONTEXT_LENGTH" -gt 131072 ]; then
         warn "STRATA_PARALLEL=$PARALLEL with CONTEXT_LENGTH=$CONTEXT_LENGTH and EXPERT_CACHE=$EXPERT_CACHE may need more VRAM than a 24 GB card; use EXPERT_CACHE=auto or a smaller CONTEXT_LENGTH"
       fi ;;
  esac
fi

# The expert arena is ~11.3 GiB of RAM and the PLE table ~11 GiB: with headroom for the OS, a host under
# ~28 GiB must use the file-backed (mmap) mode instead. Auto-detect it, with STRATA_LOW_RAM=0/1 to force either mode.
MEM_GIB="$(awk '/^MemTotal:/ {printf "%d", $2/1024/1024}' /proc/meminfo 2>/dev/null || echo 0)"
# A container memory limit can be lower than the host's RAM: use it when it is.
for f in /sys/fs/cgroup/memory.max /sys/fs/cgroup/memory/memory.limit_in_bytes; do
  [ -r "$f" ] || continue
  lim="$(cat "$f" 2>/dev/null || true)"
  case "$lim" in ''|max|*[!0-9]*) continue ;; esac
  lim_gib=$((lim / 1073741824))
  if [ "$lim_gib" -gt 0 ] && [ "$lim_gib" -lt "$MEM_GIB" ]; then MEM_GIB="$lim_gib"; fi
done
case "${STRATA_LOW_RAM:-auto}" in
  0) LOW_RAM=0 ;;
  1) LOW_RAM=1 ;;
  *) if [ "$MEM_GIB" -ge 28 ]; then LOW_RAM=0; else LOW_RAM=1; fi ;;
esac
if [ "$LOW_RAM" -eq 1 ]; then
  PLE_IO="${STRATA_PLE_IO:-mmap}"
  EXPERT_ARGS_JSON='    "--mmap-experts",'
else
  PLE_IO="${STRATA_PLE_IO:-ram}"
  EXPERT_ARGS_JSON=''
fi

MODEL_REPO="alesha-pro/Qwen4-35B-A3B-GSQ-RCO-Uncensored-GGUF"
MAIN_GGUF="$MODEL_DIR/Qwen4-35B-A3B-GSQ-RCO-IQ3_XXS-00001-of-00002.gguf"
TRUNK_GGUF="$MODEL_DIR/Qwen4-35B-A3B-GSQ-RCO-IQ3_XXS-trunk40.gguf"
NGRAM_GGUF="$MODEL_DIR/ngram/Qwen4-35B-A3B-ngram-IQ4_NL.gguf"
MMPROJ="$MODEL_DIR/mmproj-F16.gguf"
CVEC="$MODEL_DIR/qwen4-35b-a3b-cvec-nht.gguf"
DRAFT_PACK="$MODEL_DIR/dflash2-q4_0-sel4.pack"
EXPERT_PROFILE="$MODEL_DIR/expert-profile-40x256.bin"
DRAFT_VOCAB="$REPO/terminal/data/draft_vocab.bin"

PACK="$PACK_DIR/qwen4-gsq-iq3xxs"
TOKENIZER="$PACK/tokenizer"
CONFIG="$CONFIG_DIR/strata.json"

require_file() {
  [ -f "$1" ] || die "missing required file: $1 (delete $MODEL_DIR/.download-complete and restart to download it again)"
}

# Merge user settings (reasoning_effort, sampling, api_monitor, ...) into the generated run config.
# Sources: ./strata-data/configs/extra.json (default) and/or STRATA_EXTRA_CONFIG inline JSON.
# "extra_args" appends engine flags; infrastructure keys stay managed by this script.
apply_extra_config() {
  local inline="${STRATA_EXTRA_CONFIG:-}"
  local file="${STRATA_EXTRA_CONFIG_FILE:-$CONFIG_DIR/extra.json}"
  if [ -n "${STRATA_EXTRA_CONFIG_FILE:-}" ] && [ ! -f "$file" ]; then
    die "STRATA_EXTRA_CONFIG_FILE=$file does not exist"
  fi
  if [ -z "$inline" ] && [ ! -f "$file" ]; then
    return 0
  fi
  EXTRA_INLINE="$inline" EXTRA_FILE="$file" python3 - "$CONFIG" <<'PY'
import json, os, sys

cfg_path = sys.argv[1]
protected = {"exe", "arch", "args", "cwd", "tokenizer", "vision", "host", "port", "parallel",
             "model_name", "log"}
sources = []
file = os.environ.get("EXTRA_FILE", "")
if file and os.path.isfile(file):
    try:
        with open(file, encoding="utf-8-sig") as fh:
            sources.append((file, json.load(fh)))
    except Exception as exc:  # noqa: BLE001
        print(f"[strata] ERROR: cannot read extra config {file}: {exc}", file=sys.stderr)
        sys.exit(2)
inline = os.environ.get("EXTRA_INLINE", "").strip()
if inline:
    try:
        sources.append(("STRATA_EXTRA_CONFIG", json.loads(inline)))
    except Exception as exc:  # noqa: BLE001
        print(f"[strata] ERROR: STRATA_EXTRA_CONFIG is not valid JSON: {exc}", file=sys.stderr)
        sys.exit(2)

with open(cfg_path, encoding="utf-8") as fh:
    cfg = json.load(fh)
applied = set()

def merge(dst, src):
    for key, value in src.items():
        if key == "extra_args":
            if isinstance(value, list):
                dst.setdefault("args", []).extend(str(x) for x in value)
            else:
                print("[strata] WARNING: extra config 'extra_args' must be a list; ignored", file=sys.stderr)
            continue
        if key in protected:
            print(f"[strata] WARNING: extra config {key!r} is managed by the container; ignored", file=sys.stderr)
            continue
        if isinstance(value, dict) and isinstance(dst.get(key), dict):
            merge(dst[key], value)
        else:
            dst[key] = value
        applied.add(key)

for name, obj in sources:
    if not isinstance(obj, dict):
        print(f"[strata] ERROR: extra config {name} must be a JSON object", file=sys.stderr)
        sys.exit(2)
    merge(cfg, obj)
with open(cfg_path, "w", encoding="utf-8") as fh:
    json.dump(cfg, fh, indent=2)
    fh.write("\n")
print("[strata] config overrides applied: " + ", ".join(sorted(applied)))
PY
}

mkdir -p "$MODEL_DIR" "$PACK_DIR" "$CONFIG_DIR" "$LOG_DIR"

# ---- 1. model files (resumable; huggingface_hub reuses what is already on disk)
DOWN_FILES=(
  "Qwen4-35B-A3B-GSQ-RCO-IQ3_XXS-00001-of-00002.gguf"
  "ngram/Qwen4-35B-A3B-ngram-IQ4_NL.gguf"
  "qwen4-35b-a3b-cvec-nht.gguf"
  "dflash2-q4_0-sel4.pack"
  "expert-profile-40x256.bin"
)
REQUIRED_FILES=("$MAIN_GGUF" "$NGRAM_GGUF" "$CVEC" "$DRAFT_PACK" "$EXPERT_PROFILE")
if [ "$VISION_ON" -eq 1 ]; then
  DOWN_FILES+=("mmproj-F16.gguf")
  REQUIRED_FILES+=("$MMPROJ")
fi
need_download=0
for f in "${REQUIRED_FILES[@]}"; do
  [ -f "$f" ] || need_download=1
done
[ -f "$MODEL_DIR/.download-complete" ] || need_download=1
if [ "$need_download" -eq 1 ]; then
  command -v hf >/dev/null 2>&1 || die "the 'hf' command (huggingface_hub) is not installed"
  rm -f "$MODEL_DIR/.download-complete"
  log "Downloading $MODEL_REPO (~28 GiB, resumable)..."
  hf download "$MODEL_REPO" "${DOWN_FILES[@]}" --local-dir "$MODEL_DIR"
  touch "$MODEL_DIR/.download-complete"
fi
for f in "${REQUIRED_FILES[@]}"; do
  require_file "$f"
done

# ---- 2. trunk view of the GGUF (single shard, MTP block and PLE table removed)
if [ ! -f "$TRUNK_GGUF" ]; then
  log "Splitting the trunk (one time)..."
  rm -f "$TRUNK_GGUF.part"
  python3 "$REPO/terminal/tools/qwen4_split_gguf.py" --gguf "$MAIN_GGUF" --out "$TRUNK_GGUF.part"
  mv "$TRUNK_GGUF.part" "$TRUNK_GGUF"
fi
require_file "$TRUNK_GGUF"

# ---- 3. pack + tokenizer (native_experts.txt is written last, so it is the completion marker)
if [ ! -f "$PACK/native_experts.txt" ] || [ ! -f "$TOKENIZER/vocab.json" ]; then
  log "Packing the model and exporting the tokenizer (one time)..."
  rm -rf "$PACK.part"
  python3 "$REPO/terminal/tools/iq_pack.py" --gguf "$TRUNK_GGUF" --out "$PACK.part" --compat-bf16
  rm -rf "$PACK"
  mv "$PACK.part" "$PACK"
fi
require_file "$PACK/native_experts.txt"
require_file "$TOKENIZER/vocab.json"
require_file "$TOKENIZER/chat_template.jinja"
require_file "$DRAFT_VOCAB"

# ---- 4. run config (regenerated on every start; set STRATA_CONFIG to keep your own)
if [ "$VISION_ON" -eq 1 ]; then
  VISION_ARG_JSON='    "--vision",'
  VISION_BLOCK_JSON="$(cat <<EOF
  "vision": {
    "exe": "$REPO/build-vision/bin/strata-vision",
    "mmproj": "$MMPROJ",
    "model": "$TRUNK_GGUF",
    "gpu": false
  },
EOF
)"
else
  VISION_ARG_JSON=''
  VISION_BLOCK_JSON=''
fi
if [ -z "${STRATA_CONFIG:-}" ]; then
  STRATA_CONFIG="$CONFIG"
  cat > "$CONFIG" <<EOF
{
  "exe": "$REPO/build/strata",
  "arch": "qwen4exp_q4_lite",
  "args": [
    "--pack", "$PACK",
    "--native", "$TRUNK_GGUF",
    "--ple-gguf", "$NGRAM_GGUF",
    "--ple-io", "$PLE_IO",
    "--kv", "$KV_CACHE",
    "--max-context", $CONTEXT_LENGTH,
    "--vram-reserve-mib", "128",
    "--expert-profile", "$EXPERT_PROFILE",
    "--expert-cache", "$EXPERT_CACHE",
$EXPERT_ARGS_JSON
    "--draft", "dflash2",
    "--draft-model", "$DRAFT_PACK",
    "--draft-tap", "block-input",
    "--draft-conf", "0.35",
    "--mtp-draft-vocab", "$DRAFT_VOCAB",
    "--spec", "8",
    "--draft-cap", "64",
    "--lookup-max-t", "64",
    "--lookup-sizes", "16,32,48,64",
    "--prefill", "512",
$VISION_ARG_JSON
    "--control-vector-scaled", "$CVEC:1.0",
    "--cvec-mode", "project",
    "--control-vector-layer-range", "1", "39"
  ],
$VISION_BLOCK_JSON
  "cwd": "$REPO",
  "tokenizer": "$TOKENIZER",
  "model_name": "$MODEL_NAME",
  "log": "$LOG_DIR/strata.log",
  "host": "$HOST",
  "port": $PORT,
  "parallel": $PARALLEL
}
EOF
  apply_extra_config
fi
[ -f "$STRATA_CONFIG" ] || die "STRATA_CONFIG=$STRATA_CONFIG does not exist"

# ---- 5. serve
# Defaults from this pack's measured 1x RTX 3090 recipe (all overridable).
export CUDA_DEVICE_ORDER="${CUDA_DEVICE_ORDER:-PCI_BUS_ID}"
export STRATA_NO_ARENA_THP="${STRATA_NO_ARENA_THP:-1}"
export STRATA_GDN_SPLIT="${STRATA_GDN_SPLIT:-16}"
export STRATA_MOE_SH9="${STRATA_MOE_SH9:-0}"

if [ "$LOW_RAM" -eq 1 ]; then
  log "Low-RAM mode (${MEM_GIB} GiB): experts and PLE table are file-backed (mmap), expert cache $EXPERT_CACHE slots"
fi
if [ "$VISION_ON" -eq 1 ]; then
  log "Vision: on"
else
  log "Vision: off (text only)"
fi
if [ "$PARALLEL" -gt 1 ]; then
  log "Parallel request slots: $PARALLEL (expert cache: $EXPERT_CACHE)"
fi

API_KEY="${STRATA_API_KEY:-}"
if [ -z "$API_KEY" ]; then
  # server.py refuses an empty --api-key, and an empty STRATA_API_KEY makes it refuse too: leave both out
  unset STRATA_API_KEY
  warn "No STRATA_API_KEY set: the API is served without authentication. Keep STRATA_BIND=127.0.0.1 or set a key."
fi

log "Starting Strata on $HOST:$PORT (model: $MODEL_NAME)"
if [ -n "$API_KEY" ]; then
  exec python3 "$REPO/terminal/serve/server.py" \
    --engine strata --config "$STRATA_CONFIG" \
    --host "$HOST" --port "$PORT" --api-key "$API_KEY"
else
  exec python3 "$REPO/terminal/serve/server.py" \
    --engine strata --config "$STRATA_CONFIG" \
    --host "$HOST" --port "$PORT"
fi
