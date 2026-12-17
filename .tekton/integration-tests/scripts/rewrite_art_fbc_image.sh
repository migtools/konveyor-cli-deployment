#!/usr/bin/env bash
# Rewrite a private ocp-art-tenant/art-images digest ref to the public
# ocp-art-tenant/art-fbc mirror. ART publishes the identical digest to art-fbc
# after conforma passes. Other refs are printed unchanged.
# Usage: rewrite_art_fbc_image.sh <image-ref>
set -euo pipefail

IMAGE="${1:?image ref required}"
if [[ "$IMAGE" == *"/ocp-art-tenant/art-images@"* ]]; then
  REWRITTEN="${IMAGE/\/ocp-art-tenant\/art-images@/\/ocp-art-tenant\/art-fbc@}"
  echo "Rewriting FBC image art-images → art-fbc (same digest)" >&2
  echo "  from: $IMAGE" >&2
  echo "  to:   $REWRITTEN" >&2
  printf '%s\n' "$REWRITTEN"
else
  printf '%s\n' "$IMAGE"
fi
