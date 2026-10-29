# Vestra try-on GPU worker. Build on any machine; run on a host with an NVIDIA GPU (16 GB is comfortable, 8 GB works
# at fewer steps). Weights (~2 GB) are baked into the image so a fresh GPU starts working in seconds.
#   docker build -t vestra-tryon .
#   docker run --gpus all -e SUPABASE_URL=... -e SUPABASE_SERVICE_ROLE_KEY=... vestra-tryon
FROM pytorch/pytorch:2.9.1-cuda12.8-cudnn9-runtime

RUN apt-get update && apt-get install -y --no-install-recommends git libgl1 libglib2.0-0 && rm -rf /var/lib/apt/lists/*
WORKDIR /app
# Pinned FASHN VTON 1.5 (Apache-2.0). fashn-human-parser is deliberately not installed (non-commercial licence).
RUN git clone https://github.com/fashn-AI/fashn-vton-1.5.git fashn && cd fashn && git checkout 7c0f10af3f91ad4048fe9729c470a13ef905d25a \
 && pip install --no-cache-dir safetensors huggingface_hub pillow numpy opencv-python-headless tqdm einops onnxruntime-gpu matplotlib requests \
 && pip install --no-cache-dir --no-deps -e . \
 && python scripts/download_weights.py --weights-dir /app/weights
COPY worker.py storage_url.py ./
ENV FASHN_WEIGHTS_DIR=/app/weights TRYON_STEPS=30
CMD ["python", "worker.py"]
