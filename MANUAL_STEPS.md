# Manual steps (things only you can do)

Status: ✅ = done.

## 1. Tools ✅ (+ Google Cloud CLI)
```powershell
winget install --id Google.CloudSDK -e
```

## 2. Accounts
- ✅ Azure: Azure for Students, you are Owner + Global Administrator.
- ✅ GA4: Measurement ID `G-7W8P8HBZK0`
- ✅ GitHub CLI signed in (`KIACHTE`)
- [ ] **Google Cloud**: free trial activated, project `photoshare` created, billing linked.
  ```powershell
  gcloud auth login
  gcloud auth application-default login
  gcloud config set project <PROJECT_ID>
  gcloud auth application-default set-quota-project <PROJECT_ID>
  gcloud services enable cloudresourcemanager.googleapis.com serviceusage.googleapis.com --project <PROJECT_ID>
  ```
- AWS: abandoned (account restricted). The old "New project" account can be closed later.

## 3. Bootstrap ⏱ 5 min
Fill in `gcp_project_id` and `gcp_billing_account` in `infra/bootstrap/terraform.tfvars`, then:
```powershell
cd C:\Users\MONSTER\cloud_project\infra\bootstrap
terraform init -upgrade
terraform apply
```
After it succeeds, delete `aws_cleanup.tf` and the `aws = ...` line in `main.tf` (`required_providers`).

## 4. Push the code and set the GitHub variables ⏱ 5 min
```powershell
cd C:\Users\MONSTER\cloud_project
git init -b main
git add .
git commit -m "Initial commit"
gh repo create photoshare --public --source . --push

terraform -chdir=infra/bootstrap output -raw gh_cli_commands   # run every printed line
gh variable set GA_MEASUREMENT_ID --body G-7W8P8HBZK0
```
The first push runs **Deploy**. If it ran before the variables were set, open the Actions tab and re-run it.

## 5. After the first deploy
- [ ] Open the site URL (shown in the Deploy run summary), sign in, and upload a photo.
- [ ] GA4 → Reports → Realtime: check that `upload_photo` shows up. Turn off your ad blocker.
- [ ] GitHub → Settings → Branches: protect `main` (require a PR and passing checks).
- [ ] For the video: open a small PR (e.g. a README change) → plan comment → merge → deploy.
- [ ] Take cost screenshots (Azure Cost Management + Google Cloud Billing) and save them to `docs/`.
- [ ] Fill in the team contributions + video link in README.md.
- [ ] **Run the "Destroy environment" workflow** when you're done.

## Known things to watch for
| Symptom | Fix |
|---|---|
| Azure Policy "location not allowed" | Only italynorth, austriaeast, polandcentral, spaincentral, denmarkeast are allowed |
| `MissingSubscriptionRegistration` | `az provider register -n Microsoft.Web` (or the namespace in the error) |
| GCP "API not enabled / has not been used" right after enabling | Wait 1-2 minutes and re-run; API enablement takes time to propagate |
| GCP budget error about currency | Set `gcp_budget_currency` to your billing account's currency (e.g. `TRY`) |
| Upload works but the photo stays "pending" | Check the function logs: Cloud Console → Cloud Run → `photoshare-kia26-thumbnailer` → Logs |
