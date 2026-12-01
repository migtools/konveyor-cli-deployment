#!/usr/bin/env bash
# Install the oras CLI into TOOL_DIR.
#
# GitHub release downloads redirect to a URL whose JWT lasts a few minutes.
# That asset host answers HTTP 618 (jwt:expired) when the token is already
# dead. Each attempt starts again at the release URL so it receives a new token.
set -euo pipefail

install_oras() {
  local tool_dir="${TOOL_DIR:-/tmp/mta-cli-e2e-tools}"
  local version="${ORAS_VERSION:-1.2.0}"
  local url="https://github.com/oras-project/oras/releases/download/v${version}/oras_${version}_linux_amd64.tar.gz"
  local attempt max="${ORAS_DOWNLOAD_ATTEMPTS:-5}"
  local pause="${ORAS_RETRY_SLEEP:-2}"
  mkdir -p "$tool_dir"
  export PATH="${tool_dir}:${PATH}"
  if [[ -x "${tool_dir}/oras" ]] || command -v oras >/dev/null 2>&1; then
    return 0
  fi
  echo "Installing oras into ${tool_dir}..." >&2
  for ((attempt = 1; attempt <= max; attempt++)); do
    rm -f "${tool_dir}/oras"
    if curl -fsSL --max-time 60 "$url" | tar -xz -C "$tool_dir" oras; then
      chmod +x "${tool_dir}/oras"
      return 0
    fi
    echo "oras download failed (attempt ${attempt}/${max}); retrying" >&2
    if (( attempt < max && pause > 0 )); then
      sleep $((pause * attempt))
    fi
  done
  echo "ERROR: could not download oras ${version}" >&2
  return 1
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  install_oras
fi
