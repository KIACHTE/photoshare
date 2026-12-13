"""PhotoShare thumbnailer - Cloud Run function (2nd gen) triggered by
Cloud Storage "object finalized" events (Eventarc).

For each new object under uploads/:
  1. download the image and read its dimensions
  2. write a JPEG thumbnail to thumbnails/<user>/<photo>.jpg
  3. tell the Azure API (POST /api/photos/callback) that the photo is ready
Objects outside uploads/ (e.g. the thumbnails we write) are ignored, so the
function cannot trigger itself in a loop.
"""

import io
import json
import logging
import os
import urllib.request

import functions_framework
from google.cloud import secretmanager, storage
from PIL import Image, ImageOps

log = logging.getLogger("thumbnailer")
logging.basicConfig(level=logging.INFO)

THUMB_SIZE = (320, 320)
_clients: dict = {}


def _storage():
    if "gcs" not in _clients:
        _clients["gcs"] = storage.Client()
    return _clients["gcs"]


def _callback_secret() -> str:
    if "secret" not in _clients:
        sm = secretmanager.SecretManagerServiceClient()
        name = f"{os.environ['CALLBACK_SECRET_ID']}/versions/latest"
        _clients["secret"] = sm.access_secret_version(name=name).payload.data.decode()
    return _clients["secret"]


def thumbnail_key_for(key: str) -> str:
    """uploads/<user>/<photo>.<ext> -> thumbnails/<user>/<photo>.jpg"""
    rest = key[len("uploads/"):]
    return "thumbnails/" + rest.rsplit(".", 1)[0] + ".jpg"


def _notify(payload: dict) -> None:
    req = urllib.request.Request(
        os.environ["CALLBACK_URL"],
        data=json.dumps(payload).encode(),
        method="POST",
        headers={"Content-Type": "application/json", "X-Callback-Secret": _callback_secret()},
    )
    with urllib.request.urlopen(req, timeout=10) as resp:
        log.info("callback %s -> HTTP %s", payload["key"], resp.status)


def process(bucket_name: str, key: str) -> dict:
    bucket = _storage().bucket(bucket_name)
    data = bucket.blob(key).download_as_bytes()

    img = ImageOps.exif_transpose(Image.open(io.BytesIO(data)))
    width, height = img.size
    img.thumbnail(THUMB_SIZE)
    if img.mode not in ("RGB", "L"):
        img = img.convert("RGB")

    buf = io.BytesIO()
    img.save(buf, format="JPEG", quality=85)
    thumb_key = thumbnail_key_for(key)
    bucket.blob(thumb_key).upload_from_string(buf.getvalue(), content_type="image/jpeg")

    return {
        "key": key,
        "status": "ready",
        "thumbnailKey": thumb_key,
        "size": len(data),
        "width": width,
        "height": height,
    }


@functions_framework.cloud_event
def on_upload(cloud_event):
    data = cloud_event.data
    bucket, key = data["bucket"], data["name"]
    if not key.startswith("uploads/"):
        return  # thumbnails/ etc. - not ours to process
    log.info("processing gs://%s/%s", bucket, key)
    try:
        result = process(bucket, key)
    except Exception as e:  # bad image etc. -> mark as failed in the app
        log.exception("processing failed")
        result = {"key": key, "status": "failed", "error": str(e)}
    _notify(result)
