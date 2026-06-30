# LiteLLM proxy image.

ARG LITELLM_IMAGE_TAG=latest
FROM ghcr.io/berriai/litellm-database:${LITELLM_IMAGE_TAG}

# DEMO trade-off: the container runs as root (inherited from the upstream
# litellm-database image). That image runs Prisma client generation / `db push`
# at startup, which writes into root-owned site-packages; switching to a
# non-root USER makes Prisma fail with PermissionError (see BerriAI/litellm
# #19859). Running non-root for production requires chowning the Prisma/app
# paths and validating it per image tag. The corresponding trivy finding
# (AVD-DS-0002) is suppressed via the repo-root .trivyignore.

# Bring our LiteLLM config (Bedrock model list, callbacks, settings).
COPY config.yaml /app/config.yaml

# Entrypoint shim: assemble DATABASE_URL and start the proxy.
COPY entrypoint.sh /app/entrypoint.sh
RUN chmod +x /app/entrypoint.sh

# Container listens on 4000 by default. The CDK task definition pins the
# port via the PORT env var, which the entrypoint honors.
EXPOSE 4000

ENTRYPOINT ["/app/entrypoint.sh"]
