"""PhotoShare API - Azure Functions (Python v2 programming model).

HTTP routes (all JSON):
  GET    /api/photos              list the signed-in user's photos
  POST   /api/photos/upload-url   create a pending photo + Cloud Storage signed PUT URL
  DELETE /api/photos/{id}         delete a photo (GCS objects + DB record)
  POST   /api/photos/callback     called by the Google Cloud function after processing
Timer:
  cleanup_pending                 hourly: drop uploads that never completed
"""

import datetime as dt
import hmac
import json
import logging
import os
import re
import uuid

import azure.functions as func
import jwt
from azure.cosmos import CosmosClient
from azure.cosmos import exceptions as cosmos_exc
from azure.identity import DefaultAzureCredential
from azure.keyvault.secrets import SecretClient
from google.auth import identity_pool
from google.auth.transport.requests import Request as GoogleRequest
from google.cloud import storage

log = logging.getLogger("photoshare")
app = func.FunctionApp(http_auth_level=func.AuthLevel.ANONYMOUS)  # we validate JWTs ourselves

TENANT_ID = os.environ.get("TENANT_ID", "")
API_CLIENT_ID = os.environ.get("API_CLIENT_ID", "")
REQUIRED_SCOPE = "Photos.ReadWrite"
MAX_UPLOAD_BYTES = 10 * 1024 * 1024
ALLOWED_TYPES = {"image/jpeg": "jpg", "image/png": "png", "image/webp": "webp", "image/gif": "gif"}
KEY_RE = re.compile(r"^uploads/(?P<user>[^/]+)/(?P<photo>[0-9a-f-]{36})\.[a-z]+$")

# ---------------------------------------------------------------------------
# Lazily created clients (reused across invocations on a warm instance)
# ---------------------------------------------------------------------------
_cache: dict = {}


def _credential():
    if "cred" not in _cache:
        # Uses the user-assigned managed identity (AZURE_CLIENT_ID app setting)
        _cache["cred"] = DefaultAzureCredential()
    return _cache["cred"]


def _container():
    if "container" not in _cache:
        client = CosmosClient(os.environ["COSMOS_ENDPOINT"], credential=_credential())
        db = client.get_database_client(os.environ["COSMOS_DATABASE"])
        _cache["container"] = db.get_container_client(os.environ["COSMOS_CONTAINER"])
    return _cache["container"]


def _callback_secret() -> str:
    if "cb_secret" not in _cache:
        kv = SecretClient(vault_url=os.environ["KEY_VAULT_URL"], credential=_credential())
        _cache["cb_secret"] = kv.get_secret("callback-secret").value
    return _cache["cb_secret"]


def _jwks():
    if "jwks" not in _cache:
        _cache["jwks"] = jwt.PyJWKClient(
            f"https://login.microsoftonline.com/{TENANT_ID}/discovery/v2.0/keys"
        )
    return _cache["jwks"]


class _EntraTokenSupplier(identity_pool.SubjectTokenSupplier):
    """Hands Google STS an Entra ID token of the Function's managed identity."""

    def get_subject_token(self, context, request):
        return _credential().get_token(f"{API_CLIENT_ID}/.default").token


def _gcp_credentials():
    """Google credentials via Workload Identity Federation: Entra token ->
    Google STS -> impersonate the photoshare-api service account.
    No Google keys are stored anywhere."""
    if "gcp_creds" not in _cache:
        n = os.environ["GCP_PROJECT_NUMBER"]
        pool, provider = os.environ["GCP_WIF_POOL"], os.environ["GCP_WIF_PROVIDER"]
        _cache["gcp_creds"] = identity_pool.Credentials(
            audience=f"//iam.googleapis.com/projects/{n}/locations/global/workloadIdentityPools/{pool}/providers/{provider}",
            subject_token_type="urn:ietf:params:oauth:token-type:jwt",
            token_url="https://sts.googleapis.com/v1/token",
            subject_token_supplier=_EntraTokenSupplier(),
            service_account_impersonation_url=(
                "https://iamcredentials.googleapis.com/v1/projects/-/serviceAccounts/"
                f"{os.environ['GCP_SA_EMAIL']}:generateAccessToken"
            ),
            scopes=["https://www.googleapis.com/auth/cloud-platform"],
        )
    return _cache["gcp_creds"]


def _bucket():
    if "bucket" not in _cache:
        client = storage.Client(project=os.environ["GCP_PROJECT_ID"], credentials=_gcp_credentials())
        _cache["bucket"] = client.bucket(os.environ["GCS_BUCKET"])
    return _cache["bucket"]


def _signing_args() -> dict:
    """V4 URLs are signed by the IAM signBlob API using the federated token."""
    creds = _gcp_credentials()
    if not creds.valid:
        creds.refresh(GoogleRequest())
    return {"version": "v4", "service_account_email": os.environ["GCP_SA_EMAIL"], "access_token": creds.token}


# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------
class AuthError(Exception):
    pass


def _json(body, status=200):
    return func.HttpResponse(json.dumps(body, default=str), status_code=status, mimetype="application/json")


def _authenticate(req: func.HttpRequest) -> dict:
    """Validate the Entra ID access token sent by the SPA."""
    header = req.headers.get("Authorization", "")
    if not header.startswith("Bearer "):
        raise AuthError("missing bearer token")
    token = header[7:]
    try:
        key = _jwks().get_signing_key_from_jwt(token).key
        claims = jwt.decode(
            token,
            key,
            algorithms=["RS256"],
            audience=[API_CLIENT_ID, f"api://{API_CLIENT_ID}"],
            issuer=f"https://login.microsoftonline.com/{TENANT_ID}/v2.0",
            options={"require": ["exp", "iss", "aud"]},
        )
    except jwt.PyJWTError as e:
        raise AuthError(str(e)) from e
    if REQUIRED_SCOPE not in claims.get("scp", "").split():
        raise AuthError("missing scope")
    return claims


def _presigned_get(key: str | None):
    if not key:
        return None
    return _bucket().blob(key).generate_signed_url(
        method="GET", expiration=dt.timedelta(minutes=15), **_signing_args()
    )


def _now():
    return dt.datetime.now(dt.UTC).isoformat()


# ---------------------------------------------------------------------------
# HTTP routes
# ---------------------------------------------------------------------------
@app.route(route="photos", methods=["GET"])
def list_photos(req: func.HttpRequest) -> func.HttpResponse:
    try:
        user = _authenticate(req)
    except AuthError as e:
        return _json({"error": "unauthorized", "detail": str(e)}, 401)

    items = list(
        _container().query_items(
            "SELECT * FROM c WHERE c.userId = @u ORDER BY c.createdAt DESC",
            parameters=[{"name": "@u", "value": user["oid"]}],
            partition_key=user["oid"],
        )
    )
    photos = [
        {
            "id": i["id"],
            "fileName": i["fileName"],
            "status": i["status"],
            "size": i.get("size"),
            "width": i.get("width"),
            "height": i.get("height"),
            "createdAt": i["createdAt"],
            "url": _presigned_get(i["objectKey"]) if i["status"] == "ready" else None,
            "thumbnailUrl": _presigned_get(i.get("thumbnailKey")) if i["status"] == "ready" else None,
        }
        for i in items
    ]
    return _json({"user": user.get("name"), "photos": photos})


@app.route(route="photos/upload-url", methods=["POST"])
def create_upload(req: func.HttpRequest) -> func.HttpResponse:
    try:
        user = _authenticate(req)
    except AuthError as e:
        return _json({"error": "unauthorized", "detail": str(e)}, 401)

    try:
        body = req.get_json()
    except ValueError:
        return _json({"error": "invalid json"}, 400)
    content_type = body.get("contentType", "")
    file_name = str(body.get("fileName", "photo"))[:200]
    if content_type not in ALLOWED_TYPES:
        return _json({"error": f"only {', '.join(ALLOWED_TYPES)} allowed"}, 400)

    photo_id = str(uuid.uuid4())
    key = f"uploads/{user['oid']}/{photo_id}.{ALLOWED_TYPES[content_type]}"

    _container().create_item(
        {
            "id": photo_id,
            "userId": user["oid"],
            "fileName": file_name,
            "contentType": content_type,
            "objectKey": key,
            "status": "pending",
            "createdAt": _now(),
        }
    )

    # Signed PUT URL. Google enforces the content type and the size range
    # because both headers are part of the signature.
    headers = {"Content-Type": content_type, "x-goog-content-length-range": f"1,{MAX_UPLOAD_BYTES}"}
    url = _bucket().blob(key).generate_signed_url(
        method="PUT",
        expiration=dt.timedelta(minutes=10),
        content_type=content_type,
        headers={"x-goog-content-length-range": headers["x-goog-content-length-range"]},
        **_signing_args(),
    )
    post = {"url": url, "method": "PUT", "headers": headers}
    return _json({"id": photo_id, "upload": post}, 201)


@app.route(route="photos/{photo_id}", methods=["DELETE"])
def delete_photo(req: func.HttpRequest) -> func.HttpResponse:
    try:
        user = _authenticate(req)
    except AuthError as e:
        return _json({"error": "unauthorized", "detail": str(e)}, 401)

    photo_id = req.route_params.get("photo_id")
    try:
        item = _container().read_item(photo_id, partition_key=user["oid"])
    except cosmos_exc.CosmosResourceNotFoundError:
        return _json({"error": "not found"}, 404)

    for key in filter(None, [item.get("objectKey"), item.get("thumbnailKey")]):
        blob = _bucket().blob(key)
        if blob.exists():
            blob.delete()
    _container().delete_item(photo_id, partition_key=user["oid"])
    return func.HttpResponse(status_code=204)


@app.route(route="photos/callback", methods=["POST"])
def processing_callback(req: func.HttpRequest) -> func.HttpResponse:
    """Google Cloud function -> Azure. Authenticated with a shared secret kept
    in Azure Key Vault and Google Secret Manager (never in code)."""
    given = req.headers.get("X-Callback-Secret", "")
    if not hmac.compare_digest(given, _callback_secret()):
        return _json({"error": "forbidden"}, 403)

    try:
        body = req.get_json()
    except ValueError:
        return _json({"error": "invalid json"}, 400)
    m = KEY_RE.match(body.get("key", ""))
    if not m:
        return _json({"error": "bad key"}, 400)

    try:
        item = _container().read_item(m["photo"], partition_key=m["user"])
    except cosmos_exc.CosmosResourceNotFoundError:
        return _json({"error": "not found"}, 404)

    if body.get("status") == "failed":
        item["status"] = "failed"
        item["error"] = str(body.get("error", ""))[:500]
    else:
        item.update(
            status="ready",
            thumbnailKey=body.get("thumbnailKey"),
            size=body.get("size"),
            width=body.get("width"),
            height=body.get("height"),
            processedAt=_now(),
        )
    _container().replace_item(item["id"], item)
    log.info("photo %s -> %s", item["id"], item["status"])
    return _json({"ok": True})


# ---------------------------------------------------------------------------
# Timer: remove records whose upload never finished (>24h pending)
# ---------------------------------------------------------------------------
@app.timer_trigger(schedule="0 0 * * * *", arg_name="timer", run_on_startup=False)
def cleanup_pending(timer: func.TimerRequest) -> None:
    cutoff = (dt.datetime.now(dt.UTC) - dt.timedelta(hours=24)).isoformat()
    stale = _container().query_items(
        "SELECT c.id, c.userId FROM c WHERE c.status = 'pending' AND c.createdAt < @t",
        parameters=[{"name": "@t", "value": cutoff}],
        enable_cross_partition_query=True,
    )
    n = 0
    for s in stale:
        _container().delete_item(s["id"], partition_key=s["userId"])
        n += 1
    log.info("cleanup_pending removed %d stale records", n)
