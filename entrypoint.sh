#!/bin/bash
set -e

DATA=/data
MODEL_DIR=$DATA/models
PACK_DIR=$DATA/packs
CONFIG_DIR=$DATA/configs

mkdir -p "$MODEL_DIR" "$PACK_DIR" "$CONFIG_DIR"

# Download se não existir
if [ ! -f "$MODEL_DIR/Qwen4-35B-A3B-GSQ-RCO-IQ3_XXS-00001-of-00002.gguf" ]; then
  echo "Baixando pack GSQ-RCO..."
  hf download alesha-pro/Qwen4-35B-A3B-GSQ-RCO-Uncensored-GGUF \
    Qwen4-35B-A3B-GSQ-RCO-IQ3_XXS-00001-of-00002.gguf \
    ngram/Qwen4-35B-A3B-ngram-IQ4_NL.gguf \
    mmproj-F16.gguf \
    qwen4-35b-a3b-cvec-nht.gguf \
    dflash2-q4_0-sel4.pack \
    expert-profile-40x256.bin \
    --include "configs/*" \
    --local-dir "$MODEL_DIR"
fi

# Split + pack (uma vez)
if [ ! -d "$PACK_DIR/qwen4-gsq-iq3xxs" ]; then
  echo "Preparando trunk + pack..."
  python3 terminal/tools/qwen4_split_gguf.py \
    --gguf "$MODEL_DIR/Qwen4-35B-A3B-GSQ-RCO-IQ3_XXS-00001-of-00002.gguf" \
    --out "$MODEL_DIR/Qwen4-35B-A3B-GSQ-RCO-IQ3_XXS-trunk40.gguf"

  python3 terminal/tools/iq_pack.py \
    --gguf "$MODEL_DIR/Qwen4-35B-A3B-GSQ-RCO-IQ3_XXS-trunk40.gguf" \
    --out "$PACK_DIR/qwen4-gsq-iq3xxs" --compat-bf16
fi

# Ajusta config básico (você pode expandir)
CONFIG="$CONFIG_DIR/strata.json"
if [ ! -f "$CONFIG" ]; then
  cat > "$CONFIG" <<EOF
{
  "exe": "/opt/strata/build/strata",
  "model_name": "${SERVED_MODEL_NAME:-qwen4-35b-a3b-gsq}",
  "port": ${STRATA_PORT:-8080},
  "args": [
    "--pack", "$PACK_DIR/qwen4-gsq-iq3xxs",
    "--native", "$MODEL_DIR/Qwen4-35B-A3B-GSQ-RCO-IQ3_XXS-trunk40.gguf",
    "--ple-gguf", "$MODEL_DIR/ngram/Qwen4-35B-A3B-ngram-IQ4_NL.gguf",
    "--ple-io", "ram",
    "--kv", "${KV_CACHE:-int8}",
    "--max-context", "${CONTEXT_LENGTH:-262144}",
    "--expert-profile", "$MODEL_DIR/expert-profile-40x256.bin",
    "--expert-cache", "10240",
    "--vision"
  ]
}
EOF
fi

export CUDA_VISIBLE_DEVICES=${GPU_ID:-0}

exec python3 terminal/serve/server.py \
  --engine strata \
  --config "$CONFIG" \
  --port "${STRATA_PORT:-8080}" \
  --api-key "${STRATA_API_KEY:-}"
