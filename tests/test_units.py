"""Fast unit tests run on every pull request (no cloud access needed)."""

import importlib.util
import io
import pathlib
import sys
from unittest import mock

import pytest

ROOT = pathlib.Path(__file__).resolve().parents[1]
KEY = "uploads/u1/11111111-1111-1111-1111-111111111111.png"


def _load(name, path):
    spec = importlib.util.spec_from_file_location(name, path)
    mod = importlib.util.module_from_spec(spec)
    sys.modules[name] = mod
    spec.loader.exec_module(mod)
    return mod


@pytest.fixture(scope="module")
def fn():
    return _load("gcp_main", ROOT / "gcp_function" / "main.py")


@pytest.fixture(scope="module")
def api():
    return _load("function_app", ROOT / "api" / "function_app.py")


# ---------------------------------------------------------------- Google Cloud function
def test_thumbnail_key(fn):
    assert fn.thumbnail_key_for("uploads/u1/abc.png") == "thumbnails/u1/abc.jpg"


def test_process_makes_thumbnail(fn):
    from PIL import Image

    buf = io.BytesIO()
    Image.new("RGB", (1200, 800), "red").save(buf, format="PNG")
    bucket = mock.MagicMock()
    bucket.blob.return_value.download_as_bytes.return_value = buf.getvalue()
    fn._clients["gcs"] = mock.MagicMock(bucket=mock.MagicMock(return_value=bucket))

    out = fn.process("bucket", KEY)

    assert out["status"] == "ready"
    assert (out["width"], out["height"]) == (1200, 800)
    assert out["thumbnailKey"] == "thumbnails/u1/11111111-1111-1111-1111-111111111111.jpg"
    bucket.blob.return_value.upload_from_string.assert_called_once()


def test_event_outside_uploads_is_ignored(fn):
    event = mock.Mock(data={"bucket": "b", "name": "thumbnails/u1/x.jpg"})
    with mock.patch.object(fn, "process") as process, mock.patch.object(fn, "_notify") as notify:
        fn.on_upload(event)
    process.assert_not_called()
    notify.assert_not_called()


# ---------------------------------------------------------------- API
def test_key_regex(api):
    m = api.KEY_RE.match("uploads/user-oid/11111111-1111-1111-1111-111111111111.jpg")
    assert m and m["user"] == "user-oid"
    assert api.KEY_RE.match("thumbnails/x/y.jpg") is None
    assert api.KEY_RE.match("uploads/../evil.jpg") is None


def test_missing_token_is_rejected(api):
    req = mock.Mock(headers={})
    with pytest.raises(api.AuthError):
        api._authenticate(req)


def test_list_photos_returns_401_without_token(api):
    import azure.functions as func

    req = func.HttpRequest(method="GET", url="/api/photos", headers={}, body=b"")
    resp = api.list_photos(req)
    assert resp.status_code == 401


def test_callback_rejects_wrong_secret(api):
    import azure.functions as func

    api._cache["cb_secret"] = "right"
    req = func.HttpRequest(
        method="POST", url="/api/photos/callback", headers={"X-Callback-Secret": "wrong"}, body=b"{}"
    )
    assert api.processing_callback(req).status_code == 403


def test_signed_url_matches_google_reference(api):
    """Our dependency-free V4 signer must produce exactly what Google's own
    library produces (google-cloud-storage is installed for the function)."""
    import datetime as dt
    import hashlib

    import google.auth.credentials as gac
    from google.cloud.storage import _signing

    sa = "photoshare-api@example.iam.gserviceaccount.com"

    def sign(b):
        return hashlib.sha256(b"k" + b).digest()

    class FakeSigner(gac.Signing, gac.Credentials):
        signer_email = sa
        signer = None

        def sign_bytes(self, message):
            return sign(message)

        def refresh(self, request):
            pass

    now = dt.datetime(2026, 12, 13, 21, 0, 0)
    headers = {"Content-Type": "image/png", "x-goog-content-length-range": "1,10485760"}
    key = "uploads/oid-123/11111111-1111-1111-1111-111111111111.png"
    reference = _signing.generate_signed_url_v4(
        FakeSigner(),
        resource=f"/bucket/{key}",
        expiration=600,
        api_access_endpoint="https://storage.googleapis.com",
        method="PUT",
        content_type="image/png",
        headers={"x-goog-content-length-range": "1,10485760"},
        _request_timestamp=now.strftime("%Y%m%dT%H%M%SZ"),
    )
    assert api.build_signed_url("PUT", "bucket", key, sa, now, 600, headers, sign) == reference
