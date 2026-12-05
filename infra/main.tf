terraform {
  required_version = ">= 1.0"

  required_providers {
    google = {
      source  = "hashicorp/google"
      version = "~> 5.0"
    }
    time = {
      source  = "hashicorp/time"
      version = "~> 0.9"
    }
  }
}

provider "google" {
  project = var.project_id
  region  = var.region
}

# -----------------------------------------------------------------------------
# Enable required GCP APIs
# -----------------------------------------------------------------------------
resource "google_project_service" "compute" {
  project            = var.project_id
  service            = "compute.googleapis.com"
  disable_on_destroy = false
}

resource "google_project_service" "storage" {
  project            = var.project_id
  service            = "storage.googleapis.com"
  disable_on_destroy = false
}

resource "google_project_service" "dns" {
  count = var.manage_dns ? 1 : 0

  project            = var.project_id
  service            = "dns.googleapis.com"
  disable_on_destroy = false
}

# Wait for Compute API to propagate (can take 1-2 min after enable)
resource "time_sleep" "compute_api_propagation" {
  create_duration = "90s"

  depends_on = [google_project_service.compute]
}

# -----------------------------------------------------------------------------
# Storage bucket for static website
# -----------------------------------------------------------------------------
resource "google_storage_bucket" "website" {
  name          = var.bucket_name
  location      = var.region
  force_destroy = true

  depends_on = [google_project_service.storage]

  uniform_bucket_level_access = true

  website {
    main_page_suffix = "index.html"
    not_found_page   = "404.html"
  }

  cors {
    origin          = ["*"]
    method          = ["GET", "HEAD"]
    response_header = ["*"]
    max_age_seconds = 3600
  }
}

# Make bucket contents publicly readable (for static site)
resource "google_storage_bucket_iam_member" "public_read" {
  bucket = google_storage_bucket.website.name
  role   = "roles/storage.objectViewer"
  member = "allUsers"
}

# -----------------------------------------------------------------------------
# Upload landing page files to bucket
# -----------------------------------------------------------------------------
locals {
  landing_path  = "${path.module}/../apps/landing"
  landing_files = fileset(local.landing_path, "**/*")
  content_types = {
    "html"  = "text/html"
    "css"   = "text/css"
    "js"    = "application/javascript"
    "json"  = "application/json"
    "png"   = "image/png"
    "jpg"   = "image/jpeg"
    "jpeg"  = "image/jpeg"
    "svg"   = "image/svg+xml"
    "ico"   = "image/x-icon"
    "woff2" = "font/woff2"
    "woff"  = "font/woff"
    "txt"   = "text/plain; charset=utf-8"
    "xml"   = "application/xml"
  }
}

resource "google_storage_bucket_object" "landing" {
  for_each = local.landing_files

  name   = each.key
  bucket = google_storage_bucket.website.name
  source = "${local.landing_path}/${each.key}"
  content_type = try(
    local.content_types[lower(regex("[^.]+$", each.key))],
    "application/octet-stream"
  )
  cache_control = "public, max-age=3600"
}

# -----------------------------------------------------------------------------
# Load Balancer + Custom Domain + SSL (optional)
# -----------------------------------------------------------------------------
resource "google_compute_global_address" "lb_ip" {
  name = "tinwiser-website-ip"

  depends_on = [time_sleep.compute_api_propagation]
}

resource "google_compute_backend_bucket" "website" {
  name        = "tinwiser-website-backend"
  bucket_name = google_storage_bucket.website.name
  enable_cdn  = true

  # Security headers (also improves reputation with URL-filtering vendors)
  custom_response_headers = [
    "Strict-Transport-Security: max-age=31536000; includeSubDomains",
    "X-Content-Type-Options: nosniff",
    "X-Frame-Options: DENY",
    "Referrer-Policy: strict-origin-when-cross-origin",
    "Permissions-Policy: camera=(), microphone=(), geolocation=()",
    "Content-Security-Policy: default-src 'self'; script-src 'self'; style-src 'self' 'unsafe-inline' https://fonts.googleapis.com; font-src 'self' https://fonts.gstatic.com; img-src 'self' data:; connect-src 'self'; frame-ancestors 'none'; base-uri 'self'; form-action 'self'",
  ]

  depends_on = [time_sleep.compute_api_propagation]
}

resource "google_compute_url_map" "website" {
  name            = "tinwiser-website-map"
  default_service = google_compute_backend_bucket.website.id

  host_rule {
    hosts        = ["*"]
    path_matcher = "tinwiser-paths"
  }

  # Redirect www to the apex domain (one canonical host)
  host_rule {
    hosts        = ["www.${var.domain}"]
    path_matcher = "www-redirect"
  }

  path_matcher {
    name = "www-redirect"

    default_url_redirect {
      host_redirect          = var.domain
      https_redirect         = true
      redirect_response_code = "MOVED_PERMANENTLY_DEFAULT"
      strip_query            = false
    }
  }

  # Rewrite / to /index.html (backend bucket doesn't serve directory indexes)
  path_matcher {
    name            = "tinwiser-paths"
    default_service = google_compute_backend_bucket.website.id

    route_rules {
      priority = 1
      match_rules {
        full_path_match = "/"
      }
      route_action {
        url_rewrite {
          path_prefix_rewrite = "/index.html"
        }
      }
      service = google_compute_backend_bucket.website.id
    }
  }
}

resource "google_compute_managed_ssl_certificate" "website" {
  count = var.enable_ssl ? 1 : 0

  name = "tinwiser-website-cert"

  managed {
    domains = [var.domain, "www.${var.domain}"]
  }

  depends_on = [time_sleep.compute_api_propagation]
}

# HTTPS proxy (when SSL enabled)
resource "google_compute_target_https_proxy" "website" {
  count = var.enable_ssl ? 1 : 0

  name             = "tinwiser-website-https-proxy"
  url_map          = google_compute_url_map.website.id
  ssl_certificates = [google_compute_managed_ssl_certificate.website[0].id]
}

# URL map for HTTP -> HTTPS redirect (preserves host and path)
resource "google_compute_url_map" "http_redirect" {
  count = var.enable_ssl ? 1 : 0

  name = "tinwiser-website-http-redirect"

  depends_on = [time_sleep.compute_api_propagation]

  default_url_redirect {
    https_redirect         = true
    redirect_response_code = "MOVED_PERMANENTLY_DEFAULT"
    strip_query            = false
  }
}

resource "google_compute_target_http_proxy" "http_redirect_proxy" {
  count = var.enable_ssl ? 1 : 0

  name    = "tinwiser-website-http-redirect-proxy"
  url_map = google_compute_url_map.http_redirect[0].id
}

# HTTPS forwarding rule
resource "google_compute_global_forwarding_rule" "https" {
  count = var.enable_ssl ? 1 : 0

  name                  = "tinwiser-website-https"
  ip_protocol           = "TCP"
  port_range            = "443"
  target                = google_compute_target_https_proxy.website[0].id
  ip_address            = google_compute_global_address.lb_ip.address
  load_balancing_scheme = "EXTERNAL_MANAGED"
}

# HTTP forwarding rule (redirects to HTTPS)
resource "google_compute_global_forwarding_rule" "http" {
  count = var.enable_ssl ? 1 : 0

  name                  = "tinwiser-website-http"
  ip_protocol           = "TCP"
  port_range            = "80"
  target                = google_compute_target_http_proxy.http_redirect_proxy[0].id
  ip_address            = google_compute_global_address.lb_ip.address
  load_balancing_scheme = "EXTERNAL_MANAGED"
}

# When SSL disabled, use simple HTTP
resource "google_compute_target_http_proxy" "website_http_only" {
  count = var.enable_ssl ? 0 : 1

  name    = "tinwiser-website-http-proxy"
  url_map = google_compute_url_map.website.id
}

resource "google_compute_global_forwarding_rule" "http_only" {
  count = var.enable_ssl ? 0 : 1

  name                  = "tinwiser-website-http"
  ip_protocol           = "TCP"
  port_range            = "80"
  target                = google_compute_target_http_proxy.website_http_only[0].id
  ip_address            = google_compute_global_address.lb_ip.address
  load_balancing_scheme = "EXTERNAL_MANAGED"
}

# -----------------------------------------------------------------------------
# Cloud DNS records (when manage_dns = true, requires existing zone)
# -----------------------------------------------------------------------------
data "google_dns_managed_zone" "website" {
  count = var.manage_dns ? 1 : 0

  name    = var.dns_zone_name
  project = var.project_id
}

resource "google_dns_record_set" "root" {
  count = var.manage_dns ? 1 : 0

  name         = data.google_dns_managed_zone.website[0].dns_name
  managed_zone = data.google_dns_managed_zone.website[0].name
  type         = "A"
  ttl          = 300
  rrdatas      = [google_compute_global_address.lb_ip.address]

  depends_on = [google_project_service.dns]
}

resource "google_dns_record_set" "www" {
  count = var.manage_dns ? 1 : 0

  name         = "www.${data.google_dns_managed_zone.website[0].dns_name}"
  managed_zone = data.google_dns_managed_zone.website[0].name
  type         = "A"
  ttl          = 300
  rrdatas      = [google_compute_global_address.lb_ip.address]

  depends_on = [google_project_service.dns]
}

# Mail (Zoho): MX, SPF, DMARC and DKIM. Values match what Zoho issued; change
# them only alongside the mail provider's settings.
locals {
  zoho_dkim_public_key = "MIGfMA0GCSqGSIb3DQEBAQUAA4GNADCBiQKBgQCSJ8FAwiPiiHL5piHLwqOzark3JacqkYk00f1ym1yFgrrdwH9wh3zxIIutnirCz4mfGBCA/SnYyzj6ztbpJGU7G/TuJIkgb0/jNCWcJiAq/KM1EysXq/H2utYkABu84xmU1wQc/jp7rze/By9hdn768yct4bQf2ssLe5gJNVb3kwIDAQAB"
}

resource "google_dns_record_set" "mx" {
  count = var.manage_dns ? 1 : 0

  name         = data.google_dns_managed_zone.website[0].dns_name
  managed_zone = data.google_dns_managed_zone.website[0].name
  type         = "MX"
  ttl          = 300
  rrdatas      = ["10 mx.zoho.eu.", "20 mx2.zoho.eu.", "50 mx3.zoho.eu."]
}

resource "google_dns_record_set" "root_txt" {
  count = var.manage_dns ? 1 : 0

  name         = data.google_dns_managed_zone.website[0].dns_name
  managed_zone = data.google_dns_managed_zone.website[0].name
  type         = "TXT"
  ttl          = 300
  rrdatas = [
    "\"zoho-verification=zb34802896.zmverify.zoho.eu\"",
    "\"v=spf1 include:zohomail.eu ~all\"",
  ]
}

resource "google_dns_record_set" "dmarc" {
  count = var.manage_dns ? 1 : 0

  name         = "_dmarc.${data.google_dns_managed_zone.website[0].dns_name}"
  managed_zone = data.google_dns_managed_zone.website[0].name
  type         = "TXT"
  ttl          = 300
  rrdatas      = ["\"v=DMARC1; p=none; rua=mailto:hello@tinwiser.com\""]
}

resource "google_dns_record_set" "dkim" {
  count = var.manage_dns ? 1 : 0

  name         = "zmail._domainkey.${data.google_dns_managed_zone.website[0].dns_name}"
  managed_zone = data.google_dns_managed_zone.website[0].name
  type         = "TXT"
  ttl          = 300
  rrdatas      = ["\"v=DKIM1; k=rsa; p=${local.zoho_dkim_public_key}\""]
}
