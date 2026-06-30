#!/bin/sh
# Compose DATABASE_URL from the individual DB_* env vars that ECS injects
# from Secrets Manager, then exec the LiteLLM proxy.
#
# The upstream litellm-database image runs Prisma migrations on startup
# when DATABASE_URL is set, so we must set it before exec'ing litellm.
set -eu

: "${DB_HOST:?DB_HOST is required}"
: "${DB_PORT:?DB_PORT is required}"
: "${DB_NAME:?DB_NAME is required}"
: "${DB_USER:?DB_USER is required}"
: "${DB_PASSWORD:?DB_PASSWORD is required}"

# URL-encode the password in case it contains special characters.
ENC_PASSWORD=$(python3 -c \
  "import os,urllib.parse; print(urllib.parse.quote(os.environ['DB_PASSWORD'],safe=''))")

export DATABASE_URL="postgresql://${DB_USER}:${ENC_PASSWORD}@${DB_HOST}:${DB_PORT}/${DB_NAME}"

PORT="${PORT:-4000}"
CONFIG_PATH="${LITELLM_CONFIG_PATH:-/app/config.yaml}"

echo "[entrypoint] LiteLLM starting on 0.0.0.0:${PORT}"
exec litellm --config "${CONFIG_PATH}" --port "${PORT}" --host 0.0.0.0
