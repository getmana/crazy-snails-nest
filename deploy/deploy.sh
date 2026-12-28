#!/usr/bin/env bash
# Deploys one image tag. Runs on the server, next to compose.yaml; copied there by
# .github/workflows/deploy.yml. By hand: ./deploy.sh <image-tag>
set -euo pipefail

cd "$(dirname "$0")"

# The shell value wins over the one in .env
export API_IMAGE_TAG="${1:?usage: ./deploy.sh <image-tag>}"

docker compose pull --quiet api caddy

# First, because a broken Caddyfile fails here and changes nothing else
docker compose exec -T caddy caddy reload --config /etc/caddy/Caddyfile

# The old API keeps serving while this runs. If it fails, the old API stays.
docker compose run --rm -T migrate

# Pin the tag, so a later manual `docker compose up -d` starts this version, not `latest`
printf 'API_IMAGE_TAG=%s\n' "$API_IMAGE_TAG" > .env

docker compose up -d

docker image prune --all --force --filter 'until=336h'
