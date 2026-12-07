FROM nvidia/cuda:12.8.0-devel-ubuntu24.04

ENV DEBIAN_FRONTEND=noninteractive \
    PYTHONUNBUFFERED=1 \
    CMAKE_BUILD_TYPE=Release

RUN apt-get update && apt-get install -y --no-install-recommends \
    git cmake ninja-build python3 python3-pip python3-venv \
    ca-certificates build-essential libgomp1 \
    && rm -rf /var/lib/apt/lists/*

RUN pip3 install --break-system-packages --no-cache-dir \
    huggingface_hub numpy regex jinja2 pyyaml psutil requests pillow

WORKDIR /opt/strata
RUN git clone --depth 1 https://github.com/alesha-pro/Strata.git .

# Build engine (sm_86 = RTX 3090)
RUN cmake -S engine -B build -G Ninja \
    -DCMAKE_BUILD_TYPE=Release \
    -DSTRATA_ENABLE_CUDA=ON \
    -DCMAKE_CUDA_ARCHITECTURES=86 \
    -DSTRATA_GEOMETRY=q4_lite \
    -DSTRATA_WINDOW_MAX_T=64 \
    && cmake --build build --target strata -j$(nproc)

# Optional CPU vision
RUN cmake -S terminal/tools/vision -B build-vision -G Ninja -DCMAKE_BUILD_TYPE=Release \
    && cmake --build build-vision --target strata-vision -j$(nproc)

COPY entrypoint.sh /entrypoint.sh
RUN chmod +x /entrypoint.sh

VOLUME ["/data"]
EXPOSE 8080
ENTRYPOINT ["/entrypoint.sh"]
