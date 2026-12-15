#!/bin/sh
set -eu
if [ -z "${CICD_IMAGE_REPOSITORY:-}" ]; then
  echo "SimpiCI: no CICD_IMAGE_REPOSITORY; skipping image build" >&2
  exit 78
fi
image="$(printf '%s' "$CICD_IMAGE_REPOSITORY" | tr '[:upper:]' '[:lower:]')"
if docker info 2>&1 | grep -qi podman; then
  DOCKER_BUILDKIT=0 docker build --file Containerfile --tag "$image:$CICD_COMMIT" .
else
  docker build --file Containerfile --tag "$image:$CICD_COMMIT" .
fi
