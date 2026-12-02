# Compliant counterpart of ../fail: every custom policy must pass here.

resource "google_service_account" "runtime" {
  account_id = "run-fixture"
}

resource "google_cloud_run_v2_service" "this" {
  name     = "fixture"
  location = "europe-west1"
  ingress  = "INGRESS_TRAFFIC_INTERNAL_LOAD_BALANCER"

  template {
    service_account = google_service_account.runtime.email
    containers {
      image = "us-docker.pkg.dev/cloudrun/container/hello"
    }
  }
}

resource "google_cloud_run_v2_service_iam_member" "invoker" {
  location = "europe-west1"
  name     = "fixture"
  role     = "roles/run.invoker"
  member   = "group:app-users@example.com"
}

resource "google_iap_web_cloud_run_service_iam_member" "accessor" {
  location               = "europe-west1"
  cloud_run_service_name = "fixture"
  role                   = "roles/iap.httpsResourceAccessor"
  member                 = "group:app-users@example.com"
}

resource "google_cloud_run_v2_service_iam_binding" "invoker" {
  location = "europe-west1"
  name     = "fixture"
  role     = "roles/run.invoker"
  members  = ["group:app-users@example.com"]
}

resource "google_iap_web_cloud_run_service_iam_binding" "accessor" {
  location               = "europe-west1"
  cloud_run_service_name = "fixture"
  role                   = "roles/iap.httpsResourceAccessor"
  members                = ["group:app-users@example.com"]
}

resource "google_compute_region_ssl_policy" "this" {
  name            = "ssl-fixture"
  region          = "europe-west1"
  profile         = "RESTRICTED"
  min_tls_version = "TLS_1_2"
}

resource "google_compute_ssl_policy" "this" {
  name            = "ssl-fixture-global"
  profile         = "MODERN"
  min_tls_version = "TLS_1_3"
}

resource "google_compute_region_target_https_proxy" "this" {
  name       = "thps-fixture"
  region     = "europe-west1"
  url_map    = "projects/p/regions/europe-west1/urlMaps/um-fixture"
  ssl_policy = google_compute_region_ssl_policy.this.id
}

resource "google_logging_project_bucket_config" "this" {
  project        = "p"
  location       = "europe-west1"
  bucket_id      = "logs"
  retention_days = 90
}
