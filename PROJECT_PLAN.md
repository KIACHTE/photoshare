# Multi-Cloud Web Application: Requirements Analysis & Technical Plan

> Source: `assignment_req/1.png` (mandatory components) and `assignment_req/2.png` (cost rules and deliverables).

---

## 1. Assignment summary

Build and deploy a **small but complete web application** on **at least two cloud providers**. You pick the topic (booking system, photo gallery, study planner, small shop…). Keep the features modest. **The grade is about the cloud architecture, not the size of the app.**

You must:
- implement **11 mandatory components** (a missing one loses that criterion's points),
- keep the **total cost under USD 30**, ideally zero,
- hand in a **GitHub repo** (code, Terraform, workflows, README) and a **demo video of at most 10 minutes**.

If the project can't be shown working in the video, it's graded on the repository only.

---

## 2. Mandatory components checklist

| # | Component | Requirement | Key constraint |
|---|-----------|-------------|----------------|
| 1 | **Multi-cloud** | Use ≥ 2 providers (Azure / AWS / GCP) | Each provider hosts ≥ 1 **real** component, and the two **must talk to each other** |
| 2 | **Web interface** | A browser front end | e.g. Azure Static Web Apps, S3 + CloudFront, Firebase Hosting |
| 3 | **Backend** | An API the front end calls | e.g. App Service, Container Apps, Cloud Run, Lambda + API Gateway |
| 4 | **Database** | Persistent data | e.g. Azure SQL free offer, Cosmos DB free tier, Firestore, DynamoDB |
| 5 | **Serverless function** | ≥ 1 function triggered by an **event** (upload, queue, timer), **not only HTTP** | e.g. Azure Functions, Lambda, Cloud Run functions |
| 6 | **Object storage** | Files uploaded/produced by the app | Bucket/container must be **private** |
| 7 | **Secrets** | No secrets in code, repo, or plain app settings | Key Vault / Secrets Manager / Secret Manager |
| 8 | **Authentication** | Sign-in with **Microsoft Entra ID** | The **backend validates the token** |
| 9 | **Analytics** | **Google Analytics 4** on the front end | ≥ 1 **custom event**, e.g. `gtag('event','upload_photo')` |
| 10 | **Infrastructure as Code** | **All** resources on both clouds via **Terraform** with **remote state** | Anything made by hand must be **listed and justified in the README**. Suggested: `infra/` with one stack per cloud |
| 11 | **CI/CD** | **GitHub Actions**: PR → checks + `terraform plan`; merge to `main` → deploy | Cloud access through **OIDC** (no long-lived keys) |

---

## 3. Recommended design: "PhotoShare", a small photo gallery

A photo gallery is the most natural fit. An upload gives you the event-triggered function (#5) and object storage (#6) for free, and makes the custom GA4 event easy to show (`upload_photo`).

**Split: Azure + AWS**
- **Azure** hosts the front end, API, database, secrets and identity. Entra ID is native to Azure, so this keeps auth simple.
- **AWS** hosts the private photo storage and the event-driven processing function.
- **Cross-cloud link:** the Azure API issues S3 pre-signed URLs, and the AWS Lambda calls back into the Azure API. That's real two-way communication between the clouds.

### 3.1 Component mapping

| Component | Service | Cloud | Why |
|-----------|---------|-------|-----|
| Web interface | **Azure Static Web Apps** (Free) | Azure | Free hosting, HTTPS, global CDN |
| Backend API | **Azure Functions** (HTTP triggers, Flex/Consumption plan) | Azure | Scales to zero; free grant of 1M executions/month |
| Database | **Azure Cosmos DB** (free tier, NoSQL API) | Azure | 1000 RU/s + 25 GB free for good (one free-tier account per subscription) |
| Secrets | **Azure Key Vault** + **AWS SSM Parameter Store (SecureString)** or Secrets Manager | Both | Function App reads secrets through Key Vault references and managed identity |
| Authentication | **Microsoft Entra ID** app registrations (SPA + API) | Azure | Required; SPA uses MSAL.js and the API validates the JWT |
| Object storage | **Amazon S3** private bucket (Block Public Access ON) | AWS | Free tier 5 GB; access only through pre-signed URLs |
| Event function | **AWS Lambda** triggered by **S3 `ObjectCreated`** | AWS | Makes a thumbnail and extracts metadata, then notifies the Azure API |
| Analytics | **Google Analytics 4** (gtag.js) | Google (SaaS) | Required; custom event `upload_photo` |
| IaC | **Terraform**: `azurerm`, `azuread`, `aws` providers | Both | Remote state: Azure Storage backend + S3 backend |
| CI/CD | **GitHub Actions** + **OIDC** to Azure and AWS | GitHub | No stored cloud credentials |

### 3.2 Architecture diagram

```mermaid
flowchart LR
    U[User browser] -->|HTTPS| SWA[Azure Static Web Apps<br/>SPA + MSAL.js + GA4]
    U -->|sign-in| ENTRA[Microsoft Entra ID]
    U -->|gtag events| GA4[Google Analytics 4]
    SWA -->|Bearer JWT| API[Azure Functions API<br/>validates Entra token]
    API --> COSMOS[(Cosmos DB<br/>free tier)]
    API -->|managed identity| KV[Azure Key Vault]
    API -->|pre-signed PUT/GET URL| S3[(Amazon S3<br/>private bucket)]
    U -->|direct upload via pre-signed URL| S3
    S3 -->|ObjectCreated event| L[AWS Lambda<br/>thumbnail + metadata]
    L -->|writes thumbnail| S3
    L -->|reads callback secret| SSM[AWS SSM / Secrets Manager]
    L -->|POST /api/photos/callback| API

    subgraph Azure
      SWA
      API
      COSMOS
      KV
      ENTRA
    end
    subgraph AWS
      S3
      L
      SSM
    end
```

### 3.3 Main data flows

1. **Sign-in:** the SPA uses MSAL.js to sign in with Entra ID and gets an access token for the API scope (`api://<api-client-id>/Photos.ReadWrite`).
2. **List photos:** `GET /api/photos` with Bearer token. The API validates the JWT, queries Cosmos DB, and returns metadata plus short-lived pre-signed GET URLs.
3. **Upload:**
   1. The SPA calls `POST /api/photos/upload-url`. The API checks the token, writes a `pending` record to Cosmos, and returns a pre-signed S3 PUT URL.
   2. The browser `PUT`s the file straight to S3. The SPA fires `gtag('event','upload_photo', {...})`.
   3. S3 `ObjectCreated` triggers the Lambda. It makes a thumbnail under `thumbnails/` and reads the size and dimensions.
   4. The Lambda calls `POST /api/photos/callback`, authenticated with a shared secret from SSM/Secrets Manager (or better: an Entra client-credentials token). The API marks the record `ready`.
4. **Delete (optional):** the API deletes the S3 objects and the Cosmos document.

### 3.4 How Azure reaches AWS without static keys (pick one)

| Option | How it works | Complexity |
|--------|--------------|------------|
| **A (simple)** | IAM user with a narrow S3 policy. Its access key is stored in **Key Vault** and exposed to the Function App via a `@Microsoft.KeyVault(...)` reference | Low. Keys are still long-lived, but never in code or plain settings |
| **B (best practice)** | The Function App's **managed identity** gets an Entra token. AWS IAM **OIDC identity provider** for `sts.windows.net/<tenant>`, then `AssumeRoleWithWebIdentity` | Medium, and impressive in the demo |

Recommendation: start with **A** and upgrade to **B** if time allows.

> Watch out: S3 Event Notifications can't trigger Lambda when the object key prefix also matches the output. Write thumbnails under a different prefix (`thumbnails/`) and filter the trigger on `uploads/`, or you get an infinite loop.

---

## 4. Repository layout

```
photoshare/
├── frontend/                 # SPA (React/Vite or plain JS) + MSAL.js + gtag
├── api/                      # Azure Functions (Node/Python) – HTTP API
├── lambda/                   # AWS Lambda – S3 event processor
├── infra/
│   ├── bootstrap/            # (optional) state backends + OIDC trust – applied once, documented
│   ├── azure/                # azurerm + azuread stack (backend "azurerm")
│   └── aws/                  # aws stack (backend "s3")
├── .github/workflows/
│   ├── pr.yml                # lint, test, terraform fmt/validate/plan
│   └── deploy.yml            # on push to main: apply + deploy
├── docs/                     # architecture diagram, cost screenshots
└── README.md
```

---

## 5. Implementation steps

### Phase 0: Accounts and cost guardrails (do this first)
1. Create or activate **Azure for Students** (USD 100 credit) and an **AWS** account (free tier).
2. Create a **budget alert (e.g. USD 5)** on **both** accounts *before building anything*. Azure: Cost Management → Budgets. AWS: Billing → Budgets.
3. Create a **GA4 property** plus a web data stream, and note the Measurement ID `G-XXXX`.
4. Create the **GitHub repo**. Add `.gitignore` entries for `*.tfstate`, `.terraform/`, `.env`, `local.settings.json`, `*.tfvars` with real values.

### Phase 1: Bootstrap (the only manual or one-off part, documented in the README)
These are chicken-and-egg resources that Terraform's remote state and CI rely on:
1. **Azure state backend:** resource group + storage account + `tfstate` container.
2. **AWS state backend:** S3 bucket (versioned, encrypted). Use native locking with `use_lockfile = true` (Terraform ≥ 1.10), so you don't need a DynamoDB table.
3. **GitHub OIDC → Azure:** an Entra app registration (or user-assigned managed identity) with **federated credentials** for
   `repo:<org>/<repo>:pull_request` and `repo:<org>/<repo>:ref:refs/heads/main`. Grant it **Contributor** plus **User Access Administrator** (or RBAC Admin) on the subscription/RG, and the Graph permission `Application.ReadWrite.OwnedBy` if Terraform manages app registrations.
4. **GitHub OIDC → AWS:** IAM OIDC provider `token.actions.githubusercontent.com` plus an IAM role whose trust policy limits `sub` to your repo.
5. Budget alerts (if made by hand in Phase 0).

> You can write `infra/bootstrap/` as Terraform with **local state**, applied once by hand. Either way, **list every bootstrap resource in the README and justify it** (required).

### Phase 2: Terraform, AWS stack (`infra/aws`)
- `aws_s3_bucket` + `aws_s3_bucket_public_access_block` (all true) + SSE + CORS (allow `PUT`/`GET` from the SWA origin).
- `aws_lambda_function` (Python/Node; zip packaged by `archive_file`, or built in CI). For thumbnails use Pillow (Python layer) or `sharp` (Node).
- `aws_iam_role` for Lambda: `s3:GetObject` on `uploads/*`, `s3:PutObject` on `thumbnails/*`, CloudWatch Logs, `ssm:GetParameter`.
- `aws_lambda_permission` + `aws_s3_bucket_notification` (filter prefix `uploads/`).
- `aws_ssm_parameter` (SecureString) for the callback secret. Generate its value with `random_password`, so it never sits in code. Note: it does end up in state, which is one reason the state must be private and encrypted.
- IAM principal (user or role) for the Azure API: `s3:PutObject`/`GetObject`/`DeleteObject` on the bucket only.
- `aws_budgets_budget` (optional, if not made by hand).
- Outputs: bucket name, region, IAM role ARN, etc. The Azure stack reads them through `terraform_remote_state` or pipeline variables.

### Phase 3: Terraform, Azure stack (`infra/azure`)
- `azurerm_resource_group`
- `azurerm_static_web_app` (Free SKU)
- `azurerm_storage_account` (needed by Functions) + `azurerm_service_plan` + `azurerm_linux_function_app` (or `azurerm_function_app_flex_consumption`) with **system-assigned managed identity**
- `azurerm_cosmosdb_account` (`free_tier_enabled = true`, serverless is not allowed together with free tier) + SQL database + container (`/userId` partition key)
- `azurerm_key_vault` (RBAC mode) + role assignment *Key Vault Secrets User* for the Function's identity + secrets (Cosmos key or, better, use **Cosmos RBAC with managed identity** and skip the key; AWS creds for option A; callback secret)
- Function App settings use `@Microsoft.KeyVault(SecretUri=...)` references, so no plaintext secrets.
- `azuread_application` ×2 (API exposing scope `Photos.ReadWrite`; SPA with redirect URIs = SWA URL + localhost) + `azuread_service_principal`
- CORS on the Function App for the SWA origin
- `azurerm_consumption_budget_resource_group` (optional)
- Outputs: SWA hostname, Function URL, client IDs, tenant ID

### Phase 4: Backend API (`api/`)
Endpoints (all need `Authorization: Bearer <token>` except the callback):

| Method | Route | Purpose |
|--------|-------|---------|
| GET | `/api/photos` | List the user's photos (with pre-signed GET URLs) |
| POST | `/api/photos/upload-url` | Create a pending record + return a pre-signed PUT URL |
| DELETE | `/api/photos/{id}` | Delete the photo and its record |
| POST | `/api/photos/callback` | Called by Lambda; checks the shared secret or an Entra app token |

Token validation (required): fetch the JWKS from `https://login.microsoftonline.com/<tenant>/discovery/v2.0/keys`. Check **signature, `iss`, `aud` (API client ID / App ID URI), `exp`, and the `scp` scope**. Libraries: `jose` / `jsonwebtoken` + `jwks-rsa` (Node) or `PyJWT` + `PyJWKClient` (Python). Use the `oid` claim as `userId`.

### Phase 5: Lambda (`lambda/`)
1. Parse the S3 event and fetch the object.
2. Make a thumbnail (e.g. 256 px), then write it to `thumbnails/<same-key>`.
3. Read the callback secret from SSM/Secrets Manager and cache it across invocations.
4. `POST` to the Azure callback with `{key, size, width, height, thumbnailKey}`.

### Phase 6: Front end (`frontend/`)
- MSAL.js (`@azure/msal-browser` / `msal-react`): login, `acquireTokenSilent` for the API scope.
- Pages: Login → Gallery (grid of thumbnails) → Upload.
- GA4: `gtag.js` snippet with the Measurement ID injected at **build time** (an env var in CI; the ID is public, not a secret).
- Custom events: `upload_photo` (required), optionally `delete_photo`, `login`.
- `staticwebapp.config.json` for SPA routing fallback.

### Phase 7: CI/CD (`.github/workflows/`)

**`pr.yml`** (on `pull_request` → `main`)
```yaml
permissions: { id-token: write, contents: read, pull-requests: write }
jobs:
  checks:  # lint + unit tests for frontend/api/lambda, frontend build
  plan:    # matrix [azure, aws]
    - azure/login@v2 (client-id, tenant-id, subscription-id – OIDC)
    - aws-actions/configure-aws-credentials@v4 (role-to-assume – OIDC)
    - hashicorp/setup-terraform
    - terraform fmt -check, init, validate, plan -no-color
    - post plan output as PR comment
```

**`deploy.yml`** (on `push` → `main`)
1. OIDC login to both clouds.
2. `terraform apply -auto-approve` for **aws** first, then **azure** (Azure needs AWS outputs).
3. Build and deploy the **API**: `Azure/functions-action` or `az functionapp deployment source config-zip`.
4. Build the **frontend** with the Terraform outputs (client ID, API URL, GA ID) and deploy to SWA. Fetch the SWA deployment token **at runtime** with `az staticwebapp secrets list` after the OIDC login, so no stored token is needed.
5. The Lambda code is deployed by Terraform (zip hash triggers the update).

> GitHub repo **variables** (not secrets) hold non-sensitive IDs: `AZURE_CLIENT_ID`, `AZURE_TENANT_ID`, `AZURE_SUBSCRIPTION_ID`, `AWS_ROLE_ARN`, `GA_MEASUREMENT_ID`. Nothing sensitive is stored in GitHub. Set **branch protection** on `main` (PR required, checks must pass).

### Phase 8: Hardening and verification
- [ ] S3: Block Public Access on; a direct object URL returns **403**
- [ ] API returns **401** without a token, or with a token whose audience is wrong
- [ ] No secrets in git history: run `gitleaks detect` or `trufflehog git file://.`
- [ ] Function App settings show only Key Vault references
- [ ] GA4 **Realtime** view shows `upload_photo`
- [ ] The whole environment can be rebuilt from scratch: `terraform destroy` → `apply` works

---

## 6. Cost plan (target: USD 0, hard cap: USD 30)

| Service | Free allowance | Expected cost |
|---------|----------------|---------------|
| Azure Static Web Apps (Free) | 100 GB bandwidth | $0 |
| Azure Functions (Consumption/Flex) | 1M executions + 400k GB-s/mo | $0 |
| Azure Storage (Functions + tfstate) | small | ~$0.01–0.10 |
| Cosmos DB free tier | 1000 RU/s, 25 GB | $0 |
| Key Vault | $0.03 per 10k operations | ~$0.01 |
| Entra ID | free tier | $0 |
| S3 | 5 GB (12-month free tier / credits) | ~$0 |
| Lambda | 1M requests + 400k GB-s/mo | $0 |
| SSM Parameter Store (standard) | free | $0 (Secrets Manager would be $0.40/secret/month) |
| GA4, GitHub Actions (public repo) | free | $0 |

**Avoid:** NAT gateways, AKS/EKS, VMs, provisioned SQL, App Service Basic+ plans, Cosmos DB without the free-tier flag.
**Run `terraform destroy`** when you're not working on it and after recording. Take a **screenshot of actual costs** for the README (Azure Cost analysis + AWS Cost Explorer).

---

## 7. Deliverables checklist

### GitHub repository (public or shared with the instructor)
- [ ] Application code (`frontend/`, `api/`, `lambda/`)
- [ ] Terraform code (`infra/`), one stack per cloud, remote state
- [ ] Workflows (`.github/workflows/`)
- [ ] **No secrets anywhere in the history**
- [ ] **README** containing:
  - [ ] Architecture diagram
  - [ ] Which component runs on which cloud **and why**
  - [ ] How to deploy (bootstrap → variables → push)
  - [ ] **Manually created resources, listed and justified**
  - [ ] Cost estimate + **screenshot of the actual cost**
  - [ ] Each member's contribution
  - [ ] Link to the demo video

### Demo video (≤ 10 min; YouTube unlisted / OneDrive / Google Drive)
| Time | Content |
|------|---------|
| 0:00–1:00 | The idea + architecture diagram |
| 1:00–5:00 | Running app: **Entra sign-in** → gallery from **DB** → **upload** → show the **Lambda run** (CloudWatch log) and the thumbnail appearing → **GA4 Realtime** showing `upload_photo` |
| 5:00–9:00 | Terraform code walkthrough; **one pipeline run**: open a PR → plan comment → merge → deploy; **secrets in Key Vault / SSM** (and plaintext missing from app settings) |
| 9:00–10:00 | Costs (screenshots) + what you'd improve (e.g. option B cross-cloud federation, CDN for images, IaC tests) |

---

## 8. Grading risks and gotchas

| Risk | Mitigation |
|------|-----------|
| Clouds don't "really talk" | Pre-signed URLs (Azure → AWS) **and** the Lambda callback (AWS → Azure) show it in both directions |
| Function triggered only by HTTP | The Lambda is triggered by an **S3 event**; you could add an Azure timer function as a bonus (e.g. nightly cleanup of `pending` records) |
| Secret in plain app settings | Use Key Vault references / managed identity only; check in the portal |
| Backend doesn't actually validate the token | Show the 401 response in the video |
| Hand-made resources not documented | README section "Manually created resources" |
| CI uses stored cloud keys | OIDC only, for `azure/login` and `configure-aws-credentials` |
| Terraform state in repo | Remote backends; `.gitignore` for `*.tfstate*` |
| Cosmos free tier already used in the subscription | Fall back to Azure SQL free offer or DynamoDB (on-demand, free tier) |
| Cost overrun | Budget alerts first, scale-to-zero services, `terraform destroy` |
| GA4 event not visible | Use GA4 **DebugView** / Realtime; turn off ad blockers while recording |
| S3 CORS blocks browser upload | Allow `PUT` from the SWA origin + `localhost` dev origin; expose `ETag` |

---

## 9. Suggested timeline (team of 2–3)

| Week | Milestone |
|------|-----------|
| 1 | Phase 0–1: accounts, budgets, bootstrap, OIDC; repo skeleton |
| 2 | Phase 2–3: Terraform stacks applied from CI |
| 3 | Phase 4–6: API + Lambda + frontend working end to end |
| 4 | Phase 7–8: pipelines polished, hardening, README, cost screenshot, video, `terraform destroy` |
