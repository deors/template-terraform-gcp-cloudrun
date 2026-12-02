locals {
  prefix = lower("${var.name}-${var.environment}")

  base_labels = merge(var.labels, {
    application = lower(var.name)
    environment = var.environment
    managed-by  = "opentofu"
    platform    = "platform-engineering"
  })

  # Connector names are capped at 25 chars: "vpcc-" + 12 + "-" + "staging".
  app_short      = trimsuffix(substr(lower(var.name), 0, 12), "-")
  connector_name = "vpcc-${local.app_short}-${var.environment}"

  private_zone_domain = var.private_zone_domain != "" ? var.private_zone_domain : "${lower(var.name)}.${var.environment}.internal."

  custom_domain    = var.main_domain != ""
  app_fqdn         = local.custom_domain ? "${lower(var.name)}.${var.environment}.${var.main_domain}" : ""
  private_app_zone = local.custom_domain && var.private_app_dns

  public_zone_name = local.custom_domain ? one([
    for z in data.google_dns_managed_zones.this[0].managed_zones : z.name
    if z.dns_name == "${var.main_domain}." && z.visibility == "public"
  ]) : null

  flow_log_config = {
    aggregation_interval = "INTERVAL_5_MIN"
    flow_sampling        = var.flow_log_sampling
    metadata             = "INCLUDE_ALL_METADATA"
  }

  # private.googleapis.com VIP range.
  google_apis_cidr = "199.36.153.8/30"
}

# ──────────────────────────────────────────────────────────────────────────────
# VPC network and subnets
# ──────────────────────────────────────────────────────────────────────────────

resource "google_compute_network" "this" {
  project                 = var.project_id
  name                    = "vpc-${local.prefix}"
  auto_create_subnetworks = false
  routing_mode            = "REGIONAL"
}

resource "google_compute_subnetwork" "app" {
  project       = var.project_id
  name          = "snet-app-${local.prefix}"
  region        = var.region
  network       = google_compute_network.this.id
  ip_cidr_range = var.app_subnet_cidr

  private_ip_google_access = true

  log_config {
    aggregation_interval = local.flow_log_config.aggregation_interval
    flow_sampling        = local.flow_log_config.flow_sampling
    metadata             = local.flow_log_config.metadata
  }
}

resource "google_compute_subnetwork" "services" {
  project       = var.project_id
  name          = "snet-services-${local.prefix}"
  region        = var.region
  network       = google_compute_network.this.id
  ip_cidr_range = var.services_subnet_cidr

  private_ip_google_access = true

  log_config {
    aggregation_interval = local.flow_log_config.aggregation_interval
    flow_sampling        = local.flow_log_config.flow_sampling
    metadata             = local.flow_log_config.metadata
  }
}

# Dedicated /28 required by the Serverless VPC Access connector.
resource "google_compute_subnetwork" "connector" {
  project       = var.project_id
  name          = "snet-vpcc-${local.prefix}"
  region        = var.region
  network       = google_compute_network.this.id
  ip_cidr_range = var.connector_cidr

  private_ip_google_access = true

  log_config {
    aggregation_interval = local.flow_log_config.aggregation_interval
    flow_sampling        = local.flow_log_config.flow_sampling
    metadata             = local.flow_log_config.metadata
  }
}

# Required by regional Application Load Balancers (internal and external).
resource "google_compute_subnetwork" "proxy_only" {
  count = local.custom_domain ? 1 : 0

  project       = var.project_id
  name          = "snet-proxy-${local.prefix}"
  region        = var.region
  network       = google_compute_network.this.id
  ip_cidr_range = var.proxy_only_subnet_cidr
  purpose       = "REGIONAL_MANAGED_PROXY"
  role          = "ACTIVE"

  lifecycle {
    precondition {
      condition     = local.public_zone_name != null
      error_message = "main_domain is set but no public Cloud DNS zone for it exists in the project."
    }
  }
}

# ──────────────────────────────────────────────────────────────────────────────
# Firewall
# Cloud Run sends all egress through the connector, whose instances are subject
# to these rules. Logged deny-all rules at priority 65000 close both directions;
# the allow rules above them open only specific ranges.
# ──────────────────────────────────────────────────────────────────────────────

resource "google_compute_firewall" "allow_internal_app" {
  project = var.project_id
  name    = "fw-allow-internal-app-${local.prefix}"
  network = google_compute_network.this.id

  direction     = "INGRESS"
  priority      = 1000
  source_ranges = [var.connector_cidr, var.app_subnet_cidr]

  allow {
    protocol = "tcp"
    ports    = [tostring(var.app_port), "443", "53"]
  }

  allow {
    protocol = "udp"
    ports    = ["53"]
  }

  log_config {
    metadata = "INCLUDE_ALL_METADATA"
  }
}

# Google Cloud Load Balancing health-check ranges.
resource "google_compute_firewall" "allow_lb_health_checks" {
  project = var.project_id
  name    = "fw-allow-lb-hc-${local.prefix}"
  network = google_compute_network.this.id

  direction     = "INGRESS"
  priority      = 1000
  source_ranges = ["130.211.0.0/22", "35.191.0.0/16"]

  allow {
    protocol = "tcp"
    ports    = [tostring(var.app_port)]
  }

  log_config {
    metadata = "INCLUDE_ALL_METADATA"
  }
}

# Same effect as the implied deny, but logged.
resource "google_compute_firewall" "deny_all_ingress" {
  project = var.project_id
  name    = "fw-deny-all-ingress-${local.prefix}"
  network = google_compute_network.this.id

  direction     = "INGRESS"
  priority      = 65000
  source_ranges = ["0.0.0.0/0"]

  deny {
    protocol = "all"
  }

  log_config {
    metadata = "INCLUDE_ALL_METADATA"
  }
}

# Backing services and the internal load balancer address in the VPC subnets.
resource "google_compute_firewall" "allow_egress_internal" {
  project = var.project_id
  name    = "fw-allow-egress-internal-${local.prefix}"
  network = google_compute_network.this.id

  direction          = "EGRESS"
  priority           = 1000
  destination_ranges = [var.app_subnet_cidr, var.services_subnet_cidr]

  allow {
    protocol = "tcp"
    ports    = [tostring(var.app_port), "443", "53"]
  }

  allow {
    protocol = "udp"
    ports    = ["53"]
  }

  log_config {
    metadata = "INCLUDE_ALL_METADATA"
  }
}

# Google APIs through Private Google Access; the googleapis.com private zone
# below resolves every API hostname into this range.
resource "google_compute_firewall" "allow_egress_google_apis" {
  project = var.project_id
  name    = "fw-allow-egress-gapis-${local.prefix}"
  network = google_compute_network.this.id

  direction          = "EGRESS"
  priority           = 1000
  destination_ranges = [local.google_apis_cidr]

  allow {
    protocol = "tcp"
    ports    = ["443"]
  }

  log_config {
    metadata = "INCLUDE_ALL_METADATA"
  }
}

# Approved external destinations, reached through Cloud NAT.
resource "google_compute_firewall" "allow_egress_approved" {
  count = length(var.egress_allowed_cidrs) > 0 ? 1 : 0

  project = var.project_id
  name    = "fw-allow-egress-approved-${local.prefix}"
  network = google_compute_network.this.id

  direction          = "EGRESS"
  priority           = 1000
  destination_ranges = var.egress_allowed_cidrs

  allow {
    protocol = "tcp"
    ports    = var.egress_allowed_ports
  }

  log_config {
    metadata = "INCLUDE_ALL_METADATA"
  }
}

# Replaces the implied allow-all egress; logged.
resource "google_compute_firewall" "deny_all_egress" {
  project = var.project_id
  name    = "fw-deny-all-egress-${local.prefix}"
  network = google_compute_network.this.id

  direction          = "EGRESS"
  priority           = 65000
  destination_ranges = ["0.0.0.0/0"]

  deny {
    protocol = "all"
  }

  log_config {
    metadata = "INCLUDE_ALL_METADATA"
  }
}

# ──────────────────────────────────────────────────────────────────────────────
# Cloud Router + Cloud NAT
# ──────────────────────────────────────────────────────────────────────────────

resource "google_compute_router" "this" {
  project = var.project_id
  name    = "cr-${local.prefix}"
  region  = var.region
  network = google_compute_network.this.id
}

resource "google_compute_router_nat" "this" {
  project = var.project_id
  name    = "nat-${local.prefix}"
  router  = google_compute_router.this.name
  region  = var.region

  nat_ip_allocate_option             = "AUTO_ONLY"
  source_subnetwork_ip_ranges_to_nat = "LIST_OF_SUBNETWORKS"

  subnetwork {
    name                    = google_compute_subnetwork.app.id
    source_ip_ranges_to_nat = ["ALL_IP_RANGES"]
  }

  subnetwork {
    name                    = google_compute_subnetwork.services.id
    source_ip_ranges_to_nat = ["ALL_IP_RANGES"]
  }

  subnetwork {
    name                    = google_compute_subnetwork.connector.id
    source_ip_ranges_to_nat = ["ALL_IP_RANGES"]
  }

  log_config {
    enable = true
    filter = "ERRORS_ONLY"
  }
}

# ──────────────────────────────────────────────────────────────────────────────
# Cloud DNS private zone
# ──────────────────────────────────────────────────────────────────────────────

resource "google_dns_managed_zone" "private" {
  project     = var.project_id
  name        = "zone-${local.prefix}"
  dns_name    = local.private_zone_domain
  description = "Private zone for ${local.prefix} internal services"
  visibility  = "private"

  private_visibility_config {
    networks {
      network_url = google_compute_network.this.id
    }
  }

  labels = local.base_labels
}

# Resolves googleapis.com to the private.googleapis.com VIPs so API calls stay
# within the Google APIs egress rule.
resource "google_dns_managed_zone" "google_apis" {
  project     = var.project_id
  name        = "zone-gapis-${local.prefix}"
  dns_name    = "googleapis.com."
  description = "Private Google Access for ${local.prefix}"
  visibility  = "private"

  private_visibility_config {
    networks {
      network_url = google_compute_network.this.id
    }
  }

  labels = local.base_labels
}

resource "google_dns_record_set" "google_apis_a" {
  project      = var.project_id
  managed_zone = google_dns_managed_zone.google_apis.name
  name         = "private.googleapis.com."
  type         = "A"
  ttl          = 300
  rrdatas      = [for i in range(4) : cidrhost(local.google_apis_cidr, i)]
}

resource "google_dns_record_set" "google_apis_cname" {
  project      = var.project_id
  managed_zone = google_dns_managed_zone.google_apis.name
  name         = "*.googleapis.com."
  type         = "CNAME"
  ttl          = 300
  rrdatas      = ["private.googleapis.com."]
}

data "google_dns_managed_zones" "this" {
  count   = local.custom_domain ? 1 : 0
  project = var.project_id
}

# Split-horizon zone: the application FQDN resolves only inside the VPC.
resource "google_dns_managed_zone" "private_app" {
  count = local.private_app_zone ? 1 : 0

  project     = var.project_id
  name        = "zone-app-${local.prefix}"
  dns_name    = "${local.app_fqdn}."
  description = "Private zone for the ${local.prefix} application FQDN"
  visibility  = "private"

  private_visibility_config {
    networks {
      network_url = google_compute_network.this.id
    }
  }

  labels = local.base_labels
}

# ──────────────────────────────────────────────────────────────────────────────
# Serverless VPC Access connector
# ──────────────────────────────────────────────────────────────────────────────

resource "google_vpc_access_connector" "this" {
  project = var.project_id
  name    = local.connector_name
  region  = var.region

  subnet {
    name = google_compute_subnetwork.connector.name
  }

  min_instances = var.connector_min_instances
  max_instances = var.connector_max_instances
}
