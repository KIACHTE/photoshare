// PhotoShare SPA: Entra ID sign-in (MSAL.js) -> Azure Functions API -> Cloud Storage upload; GA4 events.
const cfg = window.APP_CONFIG;
const API_SCOPE = `api://${cfg.apiClientId}/Photos.ReadWrite`;
const $ = (id) => document.getElementById(id);

// ---------------------------------------------------------------- GA4
window.dataLayer = window.dataLayer || [];
function gtag() { dataLayer.push(arguments); }
if (cfg.gaMeasurementId) {
  const s = document.createElement("script");
  s.async = true;
  s.src = `https://www.googletagmanager.com/gtag/js?id=${cfg.gaMeasurementId}`;
  document.head.appendChild(s);
  gtag("js", new Date());
  gtag("config", cfg.gaMeasurementId);
}

// ---------------------------------------------------------------- Auth
const msalApp = new msal.PublicClientApplication({
  auth: {
    clientId: cfg.webClientId,
    authority: `https://login.microsoftonline.com/${cfg.tenantId}`,
    redirectUri: window.location.origin + "/",
  },
  cache: { cacheLocation: "sessionStorage" },
});

async function getToken() {
  const account = msalApp.getActiveAccount();
  try {
    const r = await msalApp.acquireTokenSilent({ scopes: [API_SCOPE], account });
    return r.accessToken;
  } catch (e) {
    await msalApp.acquireTokenRedirect({ scopes: [API_SCOPE], account });
  }
}

async function api(path, options = {}) {
  const token = await getToken();
  const res = await fetch(cfg.apiBaseUrl + path, {
    ...options,
    headers: { ...(options.headers || {}), Authorization: `Bearer ${token}`, "Content-Type": "application/json" },
  });
  if (!res.ok && res.status !== 204) throw new Error(`${res.status} ${await res.text()}`);
  return res.status === 204 ? null : res.json();
}

// ---------------------------------------------------------------- Gallery
async function loadPhotos() {
  const data = await api("/photos");
  const gallery = $("gallery");
  gallery.innerHTML = "";
  for (const p of data.photos) {
    const card = document.createElement("div");
    card.className = "card";
    const img = p.thumbnailUrl
      ? `<a href="${p.url}" target="_blank"><img src="${p.thumbnailUrl}" alt=""></a>`
      : `<img alt="">`;
    const dims = p.width ? ` · ${p.width}×${p.height}` : "";
    card.innerHTML = `${img}<div class="meta"></div><button>Delete</button>`;
    card.querySelector(".meta").textContent = `${p.fileName} · ${p.status}${dims}`;
    card.querySelector("button").onclick = async () => {
      await api(`/photos/${p.id}`, { method: "DELETE" });
      gtag("event", "delete_photo");
      loadPhotos();
    };
    gallery.appendChild(card);
  }
  return data.photos;
}

async function upload() {
  const file = $("file-input").files[0];
  if (!file) return;
  const status = $("status");
  try {
    status.textContent = "Requesting upload URL…";
    const { id, upload } = await api("/photos/upload-url", {
      method: "POST",
      body: JSON.stringify({ fileName: file.name, contentType: file.type }),
    });

    status.textContent = "Uploading to Google Cloud Storage…";
    // Signed PUT URL: the headers are part of the signature and must be sent as-is
    const gcsRes = await fetch(upload.url, { method: "PUT", headers: upload.headers, body: file });
    if (!gcsRes.ok) throw new Error(`Upload failed: ${gcsRes.status}`);

    // GA4 custom event (required by the assignment)
    gtag("event", "upload_photo", { file_type: file.type, file_size_kb: Math.round(file.size / 1024) });

    status.textContent = "Processing (Google Cloud function)…";
    for (let i = 0; i < 15; i++) {
      await new Promise((r) => setTimeout(r, 2000));
      const photos = await loadPhotos();
      const p = photos.find((x) => x.id === id);
      if (p && p.status !== "pending") { status.textContent = `Done: ${p.status}`; return; }
    }
    status.textContent = "Still processing, refresh later.";
  } catch (e) {
    status.textContent = "Error: " + e.message;
  }
}

// ---------------------------------------------------------------- Startup
(async () => {
  await msalApp.initialize();
  const result = await msalApp.handleRedirectPromise();
  if (result?.account) {
    msalApp.setActiveAccount(result.account);
    gtag("event", "login", { method: "entra_id" });
  }
  const account = msalApp.getActiveAccount() || msalApp.getAllAccounts()[0];

  $("login-btn").onclick = () => msalApp.loginRedirect({ scopes: [API_SCOPE] });
  $("logout-btn").onclick = () => msalApp.logoutRedirect();
  $("upload-btn").onclick = upload;

  if (account) {
    msalApp.setActiveAccount(account);
    $("user-name").textContent = account.name || account.username;
    $("logout-btn").hidden = false;
    $("app").hidden = false;
    loadPhotos().catch((e) => ($("status").textContent = "Error: " + e.message));
  } else {
    $("login-btn").hidden = false;
    $("signed-out").hidden = false;
  }
})();
