# All published nginx tags of ONE Ubuntu version, built together: the core stage of
# Dockerfile_nginx runs once and every tag is a small layer on top of it.
#
#   VERSION=26.04 docker buildx bake -f docker-bake.hcl                 build the five tags
#   VERSION=26.04 docker buildx bake -f docker-bake.hcl imagick         build one of them
#
# CI builds, checks and publishes them with .github/scripts/publish-nginx.sh.
# To add a tag: a stage in Dockerfile_nginx, its name in VARIANTS here, and the same name in
# NGINX_VARIANTS (and NGINX_LEAVES, see there) in .github/workflows/security-update.yml.

variable "REPO" { default = "ghcr.io/smol-kitten" }
variable "VERSION" { default = "24.04" }

# CI passes both base images pinned by digest, and the digests again for the labels.
variable "UBUNTU_IMAGE" { default = "${REPO}/ubuntu-base:${VERSION}" }
variable "BUILDER_IMAGE" { default = "${REPO}/prep_base:${VERSION}" }
variable "BASE_DIGEST" { default = "unknown" }
variable "BUILDER_DIGEST" { default = "unknown" }
# Same value in all tags of one build; the daily check rebuilds a version whose tags differ in it.
variable "BUILD_ID" { default = "local" }

variable "VARIANTS" {
  default = ["core", "cron", "imagick", "imagick-cron", "redis-memcached-cron"]
}

group "default" {
  targets = VARIANTS
}

target "nginx" {
  name       = variant
  matrix     = { variant = VARIANTS }
  context    = "."
  dockerfile = "Dockerfile_nginx"
  target     = variant
  tags       = ["${REPO}/nginx:${VERSION}${variant == "core" ? "" : "-${variant}"}"]
  args = {
    UBUNTU_IMAGE  = UBUNTU_IMAGE
    BUILDER_IMAGE = BUILDER_IMAGE
  }
  # The daily security update compares these with the registry (.github/scripts/rebuild-decision.sh).
  labels = {
    "webcore.base.digest"    = BASE_DIGEST
    "webcore.builder.digest" = BUILDER_DIGEST
    "webcore.build.id"       = BUILD_ID
  }
}
