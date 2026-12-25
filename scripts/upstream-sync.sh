#!/usr/bin/env bash
# ==============================================================================
# scripts/upstream-sync.sh
# 上流 code-interpreter の最新 main コミット検知 & lockfile 更新スクリプト
# ==============================================================================
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=scripts/lib/common.sh
source "${SCRIPT_DIR}/lib/common.sh"

PROJECT_ROOT="$(get_project_root)"
LOCK_FILE="${PROJECT_ROOT}/upstream.lock"

require_cmd git
require_cmd curl

CURRENT_SHA=$(grep -E "^CODEAPI_UPSTREAM_SHA=" "${LOCK_FILE}" | cut -d'=' -f2-)
UPSTREAM_REPO="https://github.com/LibreChat-AI/code-interpreter.git"

log_info "Querying latest commit of upstream code-interpreter main..."
LATEST_SHA=$(git ls-remote "${UPSTREAM_REPO}" refs/heads/main | awk '{print $1}')

if [[ -z "${LATEST_SHA}" ]]; then
    die "Failed to query latest commit from ${UPSTREAM_REPO}"
fi

log_info "Current pinned SHA: ${CURRENT_SHA}"
log_info "Latest upstream SHA: ${LATEST_SHA}"

if [[ "${CURRENT_SHA}" == "${LATEST_SHA}" ]]; then
    log_success "Upstream is already up-to-date at ${CURRENT_SHA}"
    exit 0
fi

# 上流公式 GHCR イメージ（5サービス）すべてが公開済みか確認する
# docs/compose のみのコミットでは公式イメージが公開されないため、未公開 SHA の取り込みを防止する
log_info "Verifying upstream GHCR image availability for sha-${LATEST_SHA}..."
GHCR_SERVICES=(api worker file-server egress-gateway tool-call-server)
for svc in "${GHCR_SERVICES[@]}"; do
    token=$(curl -sf "https://ghcr.io/token?scope=repository:librechat-ai/code-interpreter-${svc}:pull" | sed -n 's/.*"token":"\([^"]*\)".*/\1/p')
    if [[ -z "${token}" ]] || ! curl -sfI \
        -H "Authorization: Bearer ${token}" \
        -H "Accept: application/vnd.oci.image.index.v1+json, application/vnd.docker.distribution.manifest.list.v2+json, application/vnd.oci.image.manifest.v1+json, application/vnd.docker.distribution.manifest.v2+json" \
        "https://ghcr.io/v2/librechat-ai/code-interpreter-${svc}/manifests/sha-${LATEST_SHA}" >/dev/null; then
        log_warn "Upstream GHCR image code-interpreter-${svc}:sha-${LATEST_SHA} is not published. Skipping sync."
        exit 0
    fi
done
log_success "All 5 upstream GHCR images verified for sha-${LATEST_SHA}"

log_info "New upstream version detected! Verifying patch compatibility..."
WORK_DIR="$(mktemp -d)"
trap 'rm -rf "${WORK_DIR}"' EXIT

git clone --depth 1 "${UPSTREAM_REPO}" "${WORK_DIR}/code-interpreter"
(
    cd "${WORK_DIR}/code-interpreter"
    git fetch --depth 1 origin "${LATEST_SHA}"
    git checkout "${LATEST_SHA}"
    # sandbox/patches/*.patch の全パッチを適用順どおりに検証する
    for patch_file in "${PROJECT_ROOT}/sandbox/patches/"*.patch; do
        if [[ -f "${patch_file}" ]]; then
            if ! git apply "${patch_file}"; then
                die "Patch $(basename "${patch_file}") failed to apply to upstream ${LATEST_SHA}! Manual intervention required."
            fi
        fi
    done
)

log_success "All patches applied cleanly to new upstream SHA ${LATEST_SHA}"

# upstream.lock の SHA とタグを更新
sed -i "s|^CODEAPI_UPSTREAM_SHA=.*|CODEAPI_UPSTREAM_SHA=${LATEST_SHA}|" "${LOCK_FILE}"
sed -i "s|^CODEAPI_IMAGE_TAG=.*|CODEAPI_IMAGE_TAG=sha-${LATEST_SHA}|" "${LOCK_FILE}"
sed -i "s|:sha-[a-f0-9]*|:sha-${LATEST_SHA}|g" "${LOCK_FILE}"
sed -i "s|:${CURRENT_SHA:0:7}-ja1|:${LATEST_SHA:0:7}-ja1|g" "${LOCK_FILE}"

log_success "Updated ${LOCK_FILE} to ${LATEST_SHA}"
