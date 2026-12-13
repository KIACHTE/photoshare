// Copy to config.js for local testing. In CI, config.js is generated from Terraform outputs.
window.APP_CONFIG = {
  tenantId: "<tenant id>",
  webClientId: "<photoshare-web client id>",
  apiClientId: "<photoshare-api client id>",
  apiBaseUrl: "https://func-photoshare-xxxx.azurewebsites.net/api",
  gaMeasurementId: "G-XXXXXXXXXX",
};
