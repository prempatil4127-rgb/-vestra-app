"""Vestra try-on GPU worker.

Pulls try-on jobs from the database, renders them with FASHN VTON 1.5 (Apache-2.0) and stores the result in the
shopper's private folder. Runs anywhere with a GPU and outbound internet; nothing connects to it.

The garment image is always a flat-lay product shot and the person image is never masked, so the human-parsing
model (non-commercial licence) is not needed: a stand-in module gives the pipeline the lookup tables it imports and
a parser that is never consulted. Its weights are never downloaded.

Environment:
  SUPABASE_URL               e.g. https://xyz.supabase.co (or http://localhost:54321 locally)
  SUPABASE_SERVICE_ROLE_KEY  service key: the worker reads and writes every shopper's try-on folder
  FASHN_WEIGHTS_DIR          folder with model.safetensors and dwpose/ (scripts/download_weights.py)
  WORKER_NAME                shown on claimed jobs (default: the machine name)
  TRYON_STEPS                diffusion steps, 20 fast / 30 balanced / 50 best (default 30)
  TRYON_IMAGE_HOSTS          extra https hosts product photos may come from, comma-separated
                             (e.g. images.unsplash.com for the demo catalog; default: our storage only)
"""

import io
import os
import socket
import sys
import time
import types

import numpy as np
import requests
from PIL import Image, ImageOps
from storage_url import storage_url

# Stand-in for fashn_human_parser. With masking disabled the pipeline only needs these names to exist; the parser's
# output is ignored (see fashn_vton.preprocessing.agnostic: disable_masking returns the image unchanged).
_hp = types.ModuleType("fashn_human_parser")
_hp.CATEGORY_TO_BODY_COVERAGE = {"tops": "upper", "bottoms": "lower", "one-pieces": "full"}
_hp.BODY_COVERAGE_TO_LABELS = {"upper": [], "lower": [], "full": []}
_hp.IDENTITY_LABELS = []
_hp.LABELS_TO_IDS = {}


class _NoParser:
    def __init__(self, *args, **kwargs):
        pass

    def predict(self, image: np.ndarray) -> np.ndarray:
        return np.zeros(image.shape[:2], dtype=np.uint8)


_hp.FashnHumanParser = _NoParser
sys.modules["fashn_human_parser"] = _hp

from fashn_vton import TryOnPipeline  # noqa: E402  (after the stand-in)

URL = os.environ["SUPABASE_URL"].rstrip("/")
KEY = os.environ["SUPABASE_SERVICE_ROLE_KEY"]
WEIGHTS = os.environ.get("FASHN_WEIGHTS_DIR", "./weights")
NAME = os.environ.get("WORKER_NAME", socket.gethostname())
STEPS = int(os.environ.get("TRYON_STEPS", "30"))
IMAGE_HOSTS = tuple(h.strip() for h in os.environ.get("TRYON_IMAGE_HOSTS", "").split(",") if h.strip())
HEADERS = {"apikey": KEY, "Authorization": f"Bearer {KEY}"}


def rpc(fn: str, args: dict | None = None):
    r = requests.post(f"{URL}/rest/v1/rpc/{fn}", json=args or {}, headers=HEADERS, timeout=30)
    r.raise_for_status()
    return r.json() if r.content else None


def download(bucket: str, path: str, public: bool = False) -> Image.Image:
    url = storage_url(URL, bucket, path, public, IMAGE_HOSTS)
    # Redirects could escape the trusted storage endpoint. Bound bytes before decoding images.
    with requests.get(url, headers=None if public else HEADERS, timeout=60,
                      allow_redirects=False, stream=True) as r:
        if r.is_redirect:
            raise ValueError('Storage redirects are not allowed')
        r.raise_for_status()
        data = bytearray()
        for chunk in r.iter_content(65536):
            data.extend(chunk)
            if len(data) > 8 * 1024 * 1024:
                raise ValueError('Image is too large')
    with Image.open(io.BytesIO(data)) as image:
        if image.width * image.height > 25_000_000:
            raise ValueError('Image dimensions are too large')
        return ImageOps.exif_transpose(image).convert("RGB")


def upload(bucket: str, path: str, image: Image.Image) -> None:
    buf = io.BytesIO()
    image.save(buf, format="JPEG", quality=90)
    r = requests.post(
        f"{URL}/storage/v1/object/{bucket}/{path}",
        files={"": ("result.jpeg", buf.getvalue(), "image/jpeg")},
        headers={**HEADERS, "x-upsert": "true"},
        timeout=60,
    )
    r.raise_for_status()


def purge_expired() -> None:
    expired = rpc("tryon_expired") or []
    if not expired:
        return
    paths = [p for e in expired for p in e["paths"]]
    r = requests.delete(f"{URL}/storage/v1/object/tryon", json={"prefixes": paths}, headers=HEADERS, timeout=60)
    r.raise_for_status()
    rpc("tryon_purge", {"p_ids": [e["id"] for e in expired]})
    print(f"deleted {len(paths)} old try-on files", flush=True)


def render(pipeline: TryOnPipeline, job: dict) -> str:
    person = download("tryon", job["person_photo"])
    garment = download("product-images", job["garment_image"], public=True)
    result = pipeline(
        person_image=person,
        garment_image=garment,
        category=job["category"],
        garment_photo_type="flat-lay",
        segmentation_free=True,
        num_timesteps=STEPS,
    ).images[0]
    path = f"{job['user_id']}/results/{job['id']}.jpeg"
    upload("tryon", path, result)
    return path


def main() -> None:
    pipeline = TryOnPipeline(weights_dir=WEIGHTS)
    print(f"{NAME}: ready on {pipeline.device}, {STEPS} steps", flush=True)
    last_purge = 0.0
    while True:
        try:
            if time.time() - last_purge > 600:
                purge_expired()
                last_purge = time.time()
            job = rpc("tryon_claim", {"p_worker": NAME})
        except requests.RequestException as e:
            print(f"backend unreachable: {e}", flush=True)
            time.sleep(10)
            continue
        if not job:
            time.sleep(2)
            continue
        started = time.time()
        try:
            path = render(pipeline, job)
            rpc("tryon_finish", {"p_job": job["id"], "p_result": path})
            print(f"{job['id']}: done in {time.time() - started:.1f}s", flush=True)
        except Exception as e:  # one bad photo must not stop the worker
            print(f"{job['id']}: failed: {e}", flush=True)
            try:
                rpc("tryon_finish", {"p_job": job["id"], "p_error": str(e)})
            except requests.RequestException:
                pass  # the job is handed out again after 10 minutes
        finally:
            try:
                import torch

                torch.cuda.empty_cache()
            except Exception:
                pass


if __name__ == "__main__":
    main()
