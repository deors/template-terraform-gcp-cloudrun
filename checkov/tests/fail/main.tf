# Deliberately non-compliant: every custom policy must fail here.

resource "google_service_account" "runtime" {
  account_id = "run-fixture"
}

resource "google_cloud_run_v2_service" "public_default_identity" {
  name     = "fixture"
  location = "europe-west1"
  ingress  = "INGRESS_TRAFFIC_ALL"

  template {
    service_account = "123456789012-compute@developer.gserviceaccount.com"
    containers {
      image = "us-docker.pkg.dev/cloudrun/container/hello"
    }
  }
}

resource "google_cloud_run_v2_service" "no_identity" {
  name     = "fixture-no-identity"
  location = "europe-west1"
  ingress  = "INGRESS_TRAFFIC_INTERNAL_AND_CLOUD_LOAD_BALANCING"

  template {
    containers {
      image = "us-docker.pkg.dev/cloudrun/container/hello"
    }
  }
}

resource "google_cloud_run_v2_service_iam_member" "public" {
  location = "europe-west1"
  name     = "fixture"
  role     = "roles/run.invoker"
  member   = "allUsers"
}

resource "google_iap_web_cloud_run_service_iam_member" "public" {
  location               = "europe-west1"
  cloud_run_service_name = "fixture"
  role                   = "roles/iap.httpsResourceAccessor"
  member                 = "allAuthenticatedUsers"
}

resource "google_cloud_run_v2_service_iam_binding" "public" {
  location = "europe-west1"
  name     = "fixture"
  role     = "roles/run.invoker"
  members  = ["user:someone@example.com", "allUsers"]
}

resource "google_iap_web_cloud_run_service_iam_binding" "public" {
  location               = "europe-west1"
  cloud_run_service_name = "fixture"
  role                   = "roles/iap.httpsResourceAccessor"
  members                = ["allAuthenticatedUsers"]
}

resource "google_compute_region_ssl_policy" "weak" {
  name            = "ssl-weak"
  region          = "europe-west1"
  profile         = "COMPATIBLE"
  min_tls_version = "TLS_1_0"
}

resource "google_compute_region_ssl_policy" "tls12" {
  name            = "ssl-tls12"
  region          = "europe-west1"
  profile         = "RESTRICTED"
  min_tls_version = "TLS_1_2"
}

resource "google_compute_ssl_policy" "weak_profile" {
  name            = "ssl-weak-profile"
  profile         = "COMPATIBLE"
  min_tls_version = "TLS_1_2"
}

resource "google_compute_region_target_https_proxy" "no_policy" {
  name    = "thps-fixture"
  region  = "europe-west1"
  url_map = "projects/p/regions/europe-west1/urlMaps/um-fixture"
}

resource "google_logging_project_bucket_config" "short" {
  project        = "p"
  location       = "europe-west1"
  bucket_id      = "short"
  retention_days = 30
}
