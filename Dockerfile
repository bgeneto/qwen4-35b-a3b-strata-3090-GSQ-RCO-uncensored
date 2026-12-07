FROM nvidia/cuda:12.8.0-devel-ubuntu24.04

# Strata commit validated with this pack (override with --build-arg STRATA_COMMIT=main to track upstream)
ARG STRATA_COMMIT=6328e2f1e9a0a959a34080ea510818c6107efbd3
# Parallel compile jobs. Empty = one job per 3 GiB of RAM (capped at nproc), so a CUDA build does not OOM.
ARG BUILD_JOBS=

ENV DEBIAN_FRONTEND=noninteractive \
    PYTHONUNBUFFERED=1 \
    PYTHONNOUSERSITE=1 \
    CMAKE_BUILD_TYPE=Release

RUN apt-get update && apt-get install -y --no-install-recommends \
    git cmake ninja-build python3 python3-pip python3-venv \
    ca-certificates build-essential libgomp1 libatomic1 libnuma1 zlib1g \
    && rm -rf /var/lib/apt/lists/*

# Runtime + preparation packages: the server, the GGUF splitter/packer and huggingface_hub
RUN pip3 install --break-system-packages --no-cache-dir \
    huggingface_hub numpy regex jinja2 pyyaml tqdm psutil requests pillow zstandard

WORKDIR /opt/strata
RUN git clone https://github.com/alesha-pro/Strata.git . \
    && git checkout "$STRATA_COMMIT"

# Build engine (sm_86 = RTX 3090). STRATA_PORTABLE keeps the CPU kernels at an AVX2 baseline so the
# image also runs on a different x86-64 host than the one that built it.
RUN set -e; \
    jobs="${BUILD_JOBS:-}"; \
    if [ -z "$jobs" ]; then \
      mem_gib=$(awk '/^MemTotal:/ {print int($2/1024/1024)}' /proc/meminfo); \
      jobs=$(( mem_gib / 3 )); \
      [ "$jobs" -gt "$(nproc)" ] && jobs=$(nproc); \
      [ "$jobs" -lt 1 ] && jobs=1; \
    fi; \
    echo "building with $jobs jobs"; \
    cmake -S engine -B build -G Ninja \
      -DCMAKE_BUILD_TYPE=Release \
      -DSTRATA_ENABLE_CUDA=ON \
      -DCMAKE_CUDA_ARCHITECTURES=86 \
      -DSTRATA_GEOMETRY=q4_lite \
      -DSTRATA_WINDOW_MAX_T=64 \
      -DSTRATA_PORTABLE=ON \
      -DSTRATA_BUILD_TESTS=OFF \
    && cmake --build build --target strata -j "$jobs"

# CPU vision encoder (0 MiB VRAM; reads pictures for the multimodal path)
RUN set -e; \
    jobs="${BUILD_JOBS:-}"; \
    if [ -z "$jobs" ]; then \
      mem_gib=$(awk '/^MemTotal:/ {print int($2/1024/1024)}' /proc/meminfo); \
      jobs=$(( mem_gib / 3 )); \
      [ "$jobs" -gt "$(nproc)" ] && jobs=$(nproc); \
      [ "$jobs" -lt 1 ] && jobs=1; \
    fi; \
    cmake -S terminal/tools/vision -B build-vision -G Ninja \
      -DCMAKE_BUILD_TYPE=Release \
      -DSTRATA_PORTABLE=ON \
    && cmake --build build-vision --target strata-vision -j "$jobs"

COPY entrypoint.sh /entrypoint.sh
COPY strata-wrapper.sh /usr/local/bin/strata
RUN chmod +x /entrypoint.sh /usr/local/bin/strata

VOLUME ["/data"]
EXPOSE 8080

# First start downloads ~28 GiB and packs the model before /health answers.
HEALTHCHECK --interval=30s --timeout=10s --start-period=2h --retries=3 \
  CMD python3 -c "import os,sys,urllib.request; sys.exit(0 if urllib.request.urlopen('http://127.0.0.1:%s/health' % os.environ.get('STRATA_PORT','8080'), timeout=5).status == 200 else 1)"

STOPSIGNAL SIGTERM
ENTRYPOINT ["/entrypoint.sh"]
