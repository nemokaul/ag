#!/usr/bin/env bash
# ==============================================================================
# Unified Bootstrap Installer (gh-proxy.org routed)
#
# Usage:
#   curl -fsSL https://pathto/install.sh | bash
#   curl -fsSL https://pathto/install.sh | bash -s -- [OPTIONS]
#
# What this script does (in optimal order):
#   1. Preflight checks (OS/arch, curl, tar, unzip, git)
#   2. Configure Git + gh-proxy.org (routes all github.com traffic via proxy)
#   3. Install uv (via gh-proxy.org)
#   4. Install bun (via gh-proxy.org)
#   5. Install fnm & Node.js 26 (via gh-proxy.org)
#   6. Install xibe (via gh-proxy.org) & set XIBE_INSECURE=1
#   7. Install gdown (romnn/gdown-rs binary via gh-proxy.org)
#   8. Install deepwiki-cli & xibe deepwiki-cli skill plugin (via gh-proxy.org)
#   9. Create ~/.xibe/AGENTS.md (global xibe guidance)
#  10. Clone private repo into ~/Documents/alt-mdcn-rcmd-systm, set git author & download dbs/
#
# Options:
#   --skip-clone            Skip cloning the private GitHub repository
#   --skip-dbs              Skip downloading Google Drive files into dbs/
#   --test-file-id <ID>     Download a single Google Drive file ID into dbs/
#   --no-modify-shell       Do not persist PATH / env vars in shell rc files
#   --install-prefix <DIR>  Override install prefix for uv/gdown/xibe
#   -h, --help              Show this help message
#
# Environment overrides:
#   GH_PROXY          Proxy origin (default: https://gh-proxy.org)
#   NODE_VERSION      Node.js version for fnm (default: 26)
#   REPO_URL          Private Git repo URL
#   REPO_DIR          Clone destination directory
#   GDRIVE_FOLDER_ID  Google Drive folder ID to download into dbs/
# ==============================================================================

set -euo pipefail

# ------------------------------------------------------------------------------
# Configuration
# ------------------------------------------------------------------------------
GH_PROXY="${GH_PROXY:-https://gh-proxy.org}"
GH_PROXY="${GH_PROXY%/}"
GH_BASE="${GH_PROXY}/https://github.com"
GH_API_BASE="${GH_PROXY}/https://api.github.com"

NODE_VERSION="${NODE_VERSION:-26}"
REPO_URL="${REPO_URL:-https://github.com/nemokaul/alt-mdcn-rcmd-systm.git}"
REPO_NAME="$(basename "$REPO_URL" .git)"
REPO_DIR="${REPO_DIR:-${HOME}/Documents/${REPO_NAME}}"
GIT_USER_NAME="${GIT_USER_NAME:-nemokaul}"
GIT_USER_EMAIL="${GIT_USER_EMAIL:-nemo@email.com}"
GDRIVE_FOLDER_ID="${GDRIVE_FOLDER_ID:-1g6hD0rX1ZxoJ7Ovr9mTs5ISe_l_G-aul}"
GDRIVE_FOLDER_URL="https://drive.google.com/drive/folders/${GDRIVE_FOLDER_ID}"
DBS_DIR="${REPO_DIR}/dbs"

FALLBACK_UV_VERSION="0.14.0"
FALLBACK_GDOWN_VERSION="v0.1.1"
FALLBACK_DEEPWIKI_VERSION="v0.2.0"

SKIP_CLONE=0
SKIP_DBS=0
NO_MODIFY_SHELL=0
TEST_FILE_ID=""
INSTALL_PREFIX=""

# ------------------------------------------------------------------------------
# Logging helpers
# ------------------------------------------------------------------------------
if [[ -t 1 ]]; then
    C_RESET='\033[0m'
    C_BOLD='\033[1m'
    C_BLUE='\033[1;34m'
    C_GREEN='\033[1;32m'
    C_YELLOW='\033[1;33m'
    C_RED='\033[1;31m'
    C_DIM='\033[0;2m'
else
    C_RESET=''
    C_BOLD=''
    C_BLUE=''
    C_GREEN=''
    C_YELLOW=''
    C_RED=''
    C_DIM=''
fi

step()  { printf "\n${C_BLUE}==>${C_RESET} ${C_BOLD}%s${C_RESET}\n" "$*"; }
info()  { printf "${C_DIM}    %s${C_RESET}\n" "$*"; }
ok()    { printf "${C_GREEN}  ✓ %s${C_RESET}\n" "$*"; }
warn()  { printf "${C_YELLOW}  ! %s${C_RESET}\n" "$*" >&2; }
die()   { printf "${C_RED}  ✗ ERROR: %s${C_RESET}\n" "$*" >&2; exit 1; }
have()  { command -v "$1" >/dev/null 2>&1; }

# Rewrite any https://github.com/ or https://api.github.com/ URL through GH_PROXY
proxy_url() {
    local url="$1"
    case "$url" in
        "${GH_PROXY}/"*)
            printf '%s' "$url"
            ;;
        https://github.com/*|https://api.github.com/*|https://raw.githubusercontent.com/*)
            printf '%s/%s' "$GH_PROXY" "$url"
            ;;
        *)
            printf '%s' "$url"
            ;;
    esac
}

# Cleanup temp directory on exit
TEMP_DIR="$(mktemp -d)"
trap 'rm -rf "$TEMP_DIR"' EXIT

# ------------------------------------------------------------------------------
# CLI arguments
# ------------------------------------------------------------------------------
usage() {
    sed -n '2,35p' "$0" | sed 's/^# \{0,1\}//'
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --skip-clone)      SKIP_CLONE=1; shift ;;
        --skip-dbs)        SKIP_DBS=1; shift ;;
        --no-modify-shell) NO_MODIFY_SHELL=1; shift ;;
        --test-file-id)
            [[ $# -ge 2 ]] || die "--test-file-id requires a Google Drive file ID"
            TEST_FILE_ID="$2"
            shift 2
            ;;
        --install-prefix)
            [[ $# -ge 2 ]] || die "--install-prefix requires a directory path"
            INSTALL_PREFIX="$2"
            shift 2
            ;;
        -h|--help)
            usage
            exit 0
            ;;
        *)
            die "Unknown argument: $1 (use --help)"
            ;;
    esac
done

# ------------------------------------------------------------------------------
# Shell RC persistence helpers (idempotent)
# ------------------------------------------------------------------------------
detect_shell_rc_files() {
    local rc_files=()
    local sh_name
    sh_name="$(basename "${SHELL:-bash}")"

    case "$sh_name" in
        zsh)
            rc_files+=("${ZDOTDIR:-$HOME}/.zshrc")
            ;;
        bash)
            rc_files+=("${HOME}/.bashrc")
            ;;
        *)
            rc_files+=("${HOME}/.bashrc")
            ;;
    esac

    # If user has both .bashrc and .zshrc, update the active one above
    printf '%s\n' "${rc_files[@]}"
}

append_block_once() {
    local rc_file="$1"
    local marker="$2"
    local block="$3"

    [[ "$NO_MODIFY_SHELL" -eq 1 ]] && return 0

    mkdir -p "$(dirname "$rc_file")"
    touch "$rc_file"

    if grep -Fq "$marker" "$rc_file" 2>/dev/null; then
        info "Already configured in ${rc_file} (${marker})"
        return 0
    fi

    {
        printf '\n%s\n' "$marker"
        printf '%s\n' "$block"
    } >> "$rc_file"
    ok "Updated ${rc_file} (${marker})"
}

ensure_path_in_rc() {
    local dir="$1"
    case ":$PATH:" in
        *":${dir}:"*) ;;
        *) export PATH="${dir}:$PATH" ;;
    esac

    local rc
    while IFS= read -r rc; do
        append_block_once "$rc" "# >>> local bin path >>>" "export PATH=\"${dir}:\$PATH\""
    done < <(detect_shell_rc_files)
}

verify_sha256() {
    local file="$1"
    local expected="$2"
    local actual=""

    if [[ -z "$expected" ]]; then
        info "No checksum found; skipping SHA256 verification for $(basename "$file")"
        return 0
    fi

    if have sha256sum; then
        actual="$(sha256sum "$file" | awk '{print $1}')"
    elif have shasum; then
        actual="$(shasum -a 256 "$file" | awk '{print $1}')"
    else
        warn "Neither sha256sum nor shasum found; skipping checksum verification"
        return 0
    fi

    if [[ "$expected" != "$actual" ]]; then
        die "SHA256 mismatch for $(basename "$file"): expected ${expected}, got ${actual}"
    fi
    ok "SHA256 verified for $(basename "$file")"
}

# ------------------------------------------------------------------------------
# Step 1: Preflight checks & OS/arch detection
# ------------------------------------------------------------------------------
preflight() {
    step "Step 1/10: Preflight checks"

    local missing=()
    for cmd in curl tar unzip git; do
        if ! have "$cmd"; then
            missing+=("$cmd")
        fi
    done

    if [[ ${#missing[@]} -gt 0 ]]; then
        die "Missing required tools: ${missing[*]}. Install them first (e.g. sudo apt-get install -y ${missing[*]})."
    fi

    OS="$(uname -s | tr '[:upper:]' '[:lower:]')"
    ARCH="$(uname -m)"

    case "$OS" in
        linux)  OS_KEY="linux" ;;
        darwin) OS_KEY="darwin" ;;
        *)      die "Unsupported OS: ${OS} (this installer targets Linux/WSL and macOS bash)" ;;
    esac

    case "$ARCH" in
        x86_64|amd64)   ARCH_KEY="x86_64" ;;
        aarch64|arm64)  ARCH_KEY="aarch64" ;;
        *)              die "Unsupported architecture: ${ARCH}" ;;
    esac

    IS_MUSL=0
    if [[ "$OS_KEY" == "linux" && -f /etc/alpine-release ]]; then
        IS_MUSL=1
    fi

    if [[ -z "$INSTALL_PREFIX" ]]; then
        if [[ "$(id -u)" -eq 0 ]]; then
            INSTALL_PREFIX="/usr/local"
        else
            INSTALL_PREFIX="${HOME}/.local"
        fi
    fi
    BIN_DIR="${INSTALL_PREFIX}/bin"
    mkdir -p "$BIN_DIR"

    case ":$PATH:" in
        *":${BIN_DIR}:"*) ;;
        *) export PATH="${BIN_DIR}:$PATH" ;;
    esac

    ok "Detected ${OS_KEY}/${ARCH_KEY} (musl=${IS_MUSL}), install bin=${BIN_DIR}"
    info "GitHub proxy: ${GH_PROXY}"
}

# ------------------------------------------------------------------------------
# Step 2: Configure Git + gh-proxy.org
# ------------------------------------------------------------------------------
setup_git_proxy() {
    step "Step 2/10: Configuring Git to route github.com through ${GH_PROXY}"

    local proxy_host
    proxy_host="${GH_PROXY#https://}"
    proxy_host="${proxy_host#http://}"
    proxy_host="${proxy_host%%/*}"

    git config --global "url.${GH_PROXY}/https://github.com/.insteadOf" "https://github.com/"
    git config --global "credential.${proxy_host}.provider" "generic"

    if have git-credential-manager || git credential-manager --version >/dev/null 2>&1; then
        git config --global credential.helper manager
        ok "Configured Git Credential Manager (manager) for ${proxy_host}"
    elif git config --global --get credential.helper >/dev/null 2>&1; then
        local existing_helper
        existing_helper="$(git config --global --get credential.helper)"
        ok "Keeping existing Git credential.helper: ${existing_helper}"
    else
        git config --global credential.helper store
        warn "Git Credential Manager (GCM) not found; using 'git config --global credential.helper store'"
        info "Credentials entered during clone will be cached in ~/.git-credentials (plaintext, 0600)."
        info "To use temporary in-memory caching instead: git config --global credential.helper 'cache --timeout=3600'"
    fi

    ok "Git insteadOf rule active: https://github.com/ -> ${GH_PROXY}/https://github.com/"
}

# ------------------------------------------------------------------------------
# Step 3: Install uv (via gh-proxy.org)
# ------------------------------------------------------------------------------
install_uv() {
    step "Step 3/10: Installing uv (via ${GH_PROXY})"

    local uv_version=""
    local api_json=""
    api_json="$(curl -fsSL "${GH_API_BASE}/repos/astral-sh/uv/releases/latest" 2>/dev/null || true)"
    if [[ -n "$api_json" ]]; then
        uv_version="$(printf '%s\n' "$api_json" | grep -o '"tag_name": *"[^"]*"' | head -n1 | sed 's/.*": *"//; s/"$//')"
    fi
    if [[ -z "$uv_version" ]]; then
        uv_version="$FALLBACK_UV_VERSION"
        warn "Could not resolve latest uv release via API; falling back to ${uv_version}"
    fi

    local uv_target=""
    case "${OS_KEY}/${ARCH_KEY}" in
        linux/x86_64)
            if [[ "$IS_MUSL" -eq 1 ]]; then uv_target="x86_64-unknown-linux-musl"
            else uv_target="x86_64-unknown-linux-gnu"; fi
            ;;
        linux/aarch64)
            if [[ "$IS_MUSL" -eq 1 ]]; then uv_target="aarch64-unknown-linux-musl"
            else uv_target="aarch64-unknown-linux-gnu"; fi
            ;;
        darwin/x86_64)  uv_target="x86_64-apple-darwin" ;;
        darwin/aarch64) uv_target="aarch64-apple-darwin" ;;
    esac

    local archive="uv-${uv_target}.tar.gz"
    local url="${GH_BASE}/astral-sh/uv/releases/download/${uv_version}/${archive}"
    local sha_url="${url}.sha256"
    local work="${TEMP_DIR}/uv"
    mkdir -p "$work"

    info "Downloading ${url}"
    curl -fSL --progress-bar "$url" -o "${work}/${archive}" || die "Failed to download uv from ${url}"

    if curl -fsSL "$sha_url" -o "${work}/${archive}.sha256" 2>/dev/null; then
        local expected
        expected="$(awk '{print $1}' "${work}/${archive}.sha256" | head -n1)"
        verify_sha256 "${work}/${archive}" "$expected"
    fi

    tar -xzf "${work}/${archive}" -C "$work"
    local extract_dir="${work}/uv-${uv_target}"
    cp -f "${extract_dir}/uv" "${BIN_DIR}/uv"
    cp -f "${extract_dir}/uvx" "${BIN_DIR}/uvx"
    chmod +x "${BIN_DIR}/uv" "${BIN_DIR}/uvx"

    ensure_path_in_rc "$BIN_DIR"
    ok "Installed uv: $("${BIN_DIR}/uv" --version)"
}

# ------------------------------------------------------------------------------
# Step 4: Install bun (via gh-proxy.org)
# ------------------------------------------------------------------------------
install_bun() {
    step "Step 4/10: Installing bun (via ${GH_PROXY})"

    local target=""
    case "${OS_KEY}/${ARCH_KEY}" in
        darwin/x86_64)  target="darwin-x64" ;;
        darwin/aarch64) target="darwin-aarch64" ;;
        linux/aarch64)  target="linux-aarch64" ;;
        linux/x86_64)   target="linux-x64" ;;
    esac

    if [[ "$OS_KEY" == "linux" && "$IS_MUSL" -eq 1 ]]; then
        target="${target}-musl"
    fi

    if [[ "$target" == "darwin-x64" ]]; then
        if [[ "$(sysctl -n sysctl.proc_translated 2>/dev/null || echo 0)" == "1" ]]; then
            target="darwin-aarch64"
            info "Rosetta 2 detected; using ${target}"
        fi
    fi

    case "$target" in
        darwin-x64*)
            if [[ -z "$(sysctl -a 2>/dev/null | grep machdep.cpu | grep AVX2 || true)" ]]; then
                target="${target}-baseline"
            fi
            ;;
        linux-x64*)
            if [[ -z "$(grep -i avx2 /proc/cpuinfo 2>/dev/null || true)" ]]; then
                target="${target}-baseline"
            fi
            ;;
    esac

    local bun_install="${BUN_INSTALL:-${HOME}/.bun}"
    local bun_bin="${bun_install}/bin"
    local bun_exe="${bun_bin}/bun"
    local url="${GH_BASE}/oven-sh/bun/releases/latest/download/bun-${target}.zip"
    local work="${TEMP_DIR}/bun"
    mkdir -p "$bun_bin" "$work"

    info "Downloading ${url}"
    curl -fSL --progress-bar "$url" -o "${work}/bun.zip" || die "Failed to download bun from ${url}"

    unzip -oqd "$work" "${work}/bun.zip" || die "Failed to extract bun"
    mv -f "${work}/bun-${target}/bun" "$bun_exe" || die "Failed to move bun binary"
    chmod +x "$bun_exe"

    export BUN_INSTALL="$bun_install"
    export PATH="${bun_bin}:$PATH"

    local rc
    while IFS= read -r rc; do
        append_block_once "$rc" "# >>> bun >>>" "$(cat <<EOF
export BUN_INSTALL="${bun_install}"
export PATH="\$BUN_INSTALL/bin:\$PATH"
EOF
)"
    done < <(detect_shell_rc_files)

    IS_BUN_AUTO_UPDATE=true SHELL="$(basename "${SHELL:-bash}")" "$bun_exe" completions >/dev/null 2>&1 || true
    ok "Installed bun: $("$bun_exe" --version)"
}

# ------------------------------------------------------------------------------
# Step 5: Install fnm & Node.js (via gh-proxy.org)
# ------------------------------------------------------------------------------
install_node() {
    step "Step 5/10: Installing fnm & Node.js ${NODE_VERSION} (via ${GH_PROXY})"

    local fnm_dir=""
    if [[ -d "${HOME}/.fnm" ]]; then
        fnm_dir="${HOME}/.fnm"
    elif [[ -n "${XDG_DATA_HOME:-}" ]]; then
        fnm_dir="${XDG_DATA_HOME}/fnm"
    elif [[ "$OS_KEY" == "darwin" ]]; then
        fnm_dir="${HOME}/Library/Application Support/fnm"
    else
        fnm_dir="${HOME}/.local/share/fnm"
    fi

    local fnm_zip_name=""
    if [[ "$OS_KEY" == "darwin" ]]; then
        fnm_zip_name="fnm-macos"
    else
        case "$ARCH_KEY" in
            aarch64) fnm_zip_name="fnm-arm64" ;;
            *)       fnm_zip_name="fnm-linux" ;;
        esac
    fi

    local url="${GH_BASE}/Schniz/fnm/releases/latest/download/${fnm_zip_name}.zip"
    local work="${TEMP_DIR}/fnm"
    mkdir -p "$fnm_dir" "$work"

    info "Downloading ${url}"
    curl -fSL --progress-bar "$url" -o "${work}/${fnm_zip_name}.zip" || die "Failed to download fnm from ${url}"

    unzip -oqd "$work" "${work}/${fnm_zip_name}.zip" || die "Failed to extract fnm"
    if [[ -f "${work}/fnm" ]]; then
        mv -f "${work}/fnm" "${fnm_dir}/fnm"
    else
        mv -f "${work}/${fnm_zip_name}/fnm" "${fnm_dir}/fnm"
    fi
    chmod +x "${fnm_dir}/fnm"

    export PATH="${fnm_dir}:$PATH"
    eval "$("${fnm_dir}/fnm" env --shell bash)"

    local rc sh_name
    sh_name="$(basename "${SHELL:-bash}")"
    while IFS= read -r rc; do
        append_block_once "$rc" "# >>> fnm >>>" "$(cat <<EOF
FNM_PATH="${fnm_dir}"
if [ -d "\$FNM_PATH" ]; then
  export PATH="\$FNM_PATH:\$PATH"
  eval "\$(fnm env --shell ${sh_name})"
fi
EOF
)"
    done < <(detect_shell_rc_files)

    info "Installing Node.js ${NODE_VERSION} via fnm..."
    fnm install --use "$NODE_VERSION" || die "fnm failed to install Node.js ${NODE_VERSION}"
    fnm default "$NODE_VERSION" >/dev/null 2>&1 || true

    ok "Installed Node.js: $(node -v) (npm $(npm -v 2>/dev/null || echo 'n/a'))"
}

# ------------------------------------------------------------------------------
# Step 6: Install xibe (via gh-proxy.org) & set XIBE_INSECURE=1
# ------------------------------------------------------------------------------
build_xibe_from_source() {
    local xibe_repo="xibe-ai/xibe"
    have cmake || die "xibe source build requires cmake (3.28+)"
    if ! have g++ && ! have clang++; then
        die "xibe source build requires a C++26 compiler (g++ 14+ or clang++ 18+)"
    fi

    local src="${TEMP_DIR}/xibe-src"
    info "Cloning ${xibe_repo} (via gh-proxy) for source build..."
    git clone --recursive --depth 1 "${GH_BASE}/${xibe_repo}.git" "$src" \
        || die "Failed to clone ${xibe_repo}"

    cmake -S "$src" -B "${src}/build" -DCMAKE_BUILD_TYPE=Release -DXIBE_STANDALONE=ON \
        || die "cmake configure failed for xibe"
    cmake --build "${src}/build" -j"${XIBE_BUILD_JOBS:-2}" \
        || die "xibe build failed"

    local built="${src}/build/xibe"
    [[ -x "$built" ]] || die "xibe build produced no binary"
    mv -f "$built" "${BIN_DIR}/xibe"
    chmod +x "${BIN_DIR}/xibe"
}

install_xibe() {
    step "Step 6/10: Installing xibe (via ${GH_PROXY}) & setting XIBE_INSECURE=1"

    local xibe_repo="xibe-ai/xibe"
    local suffixes=""
    if [[ "$OS_KEY" == "darwin" ]]; then
        if [[ "$ARCH_KEY" == "aarch64" ]]; then
            suffixes="macos-arm64 darwin-arm64 macos-aarch64 darwin-aarch64"
        else
            suffixes="macos-${ARCH_KEY} darwin-${ARCH_KEY} macos-amd64 darwin-amd64"
        fi
    else
        if [[ "$ARCH_KEY" == "aarch64" ]]; then
            suffixes="linux-aarch64 linux-arm64"
        else
            suffixes="linux-${ARCH_KEY} linux-amd64"
        fi
    fi

    local api_url="${GH_API_BASE}/repos/${xibe_repo}/releases?per_page=5"
    local api_json=""
    local asset_url=""
    local sums_url=""

    info "Resolving xibe release via ${api_url}"
    api_json="$(curl -fsSL "$api_url" 2>/dev/null || true)"

    if [[ -n "$api_json" ]]; then
        local urls sfx
        urls="$(printf '%s\n' "$api_json" \
            | grep -o '"browser_download_url": *"[^"]*"' \
            | sed 's/.*": *"//; s/"$//')"
        for sfx in $suffixes; do
            asset_url="$(printf '%s\n' "$urls" | grep -E "/(xibe|agentty)(-[0-9][^/]*)?-${sfx}$" | sort -r | head -n1 || true)"
            [[ -n "$asset_url" ]] && break
        done
        if [[ -n "$asset_url" ]]; then
            local rel_dir="${asset_url%/*}"
            sums_url="$(printf '%s\n' "$urls" | grep -F "${rel_dir}/SHA256SUMS" | head -n1 || true)"
        fi
    fi

    if [[ -z "$asset_url" ]]; then
        # shellcheck disable=SC2086
        set -- $suffixes
        asset_url="https://github.com/${xibe_repo}/releases/latest/download/xibe-$1"
        sums_url="https://github.com/${xibe_repo}/releases/latest/download/SHA256SUMS"
        warn "GitHub API unavailable for xibe; falling back to ${asset_url}"
    fi

    local proxied_asset_url proxied_sums_url asset work
    proxied_asset_url="$(proxy_url "$asset_url")"
    proxied_sums_url="$(proxy_url "$sums_url")"
    asset="$(basename "$asset_url")"
    work="${TEMP_DIR}/xibe"
    mkdir -p "$work"

    info "Downloading ${proxied_asset_url}"
    curl -fSL --progress-bar "$proxied_asset_url" -o "${work}/${asset}" \
        || die "Failed to download xibe from ${proxied_asset_url}"
    [[ -s "${work}/${asset}" ]] || die "Downloaded xibe file is empty"

    if [[ -n "$proxied_sums_url" ]] && curl -fsSL "$proxied_sums_url" -o "${work}/SHA256SUMS" 2>/dev/null; then
        local expected
        expected="$(grep " ${asset}\$" "${work}/SHA256SUMS" | awk '{print $1}' | head -n1 || true)"
        verify_sha256 "${work}/${asset}" "$expected"
    else
        info "No SHA256SUMS available for xibe; skipping checksum verification"
    fi

    chmod +x "${work}/${asset}"
    mv -f "${work}/${asset}" "${BIN_DIR}/xibe"

    local new_version=""
    new_version="$("${BIN_DIR}/xibe" --version 2>/dev/null | awk '/^(xibe|agentty) / {print $2}' || true)"
    if [[ -z "$new_version" ]]; then
        warn "Prebuilt xibe binary did not run on this system; falling back to source build"
        rm -f "${BIN_DIR}/xibe"
        build_xibe_from_source
        new_version="$("${BIN_DIR}/xibe" --version 2>/dev/null | awk '/^(xibe|agentty) / {print $2}' || true)"
    fi

    ln -sf "xibe" "${BIN_DIR}/agentty" 2>/dev/null || true

    # Set XIBE_INSECURE=1 in current session and persist in shell rc
    export XIBE_INSECURE=1
    local rc
    while IFS= read -r rc; do
        append_block_once "$rc" "# >>> xibe env >>>" "$(cat <<'EOF'
# WARNING: skips TLS peer verification (requested by installer)
export XIBE_INSECURE=1
EOF
)"
    done < <(detect_shell_rc_files)

    ok "Installed xibe${new_version:+ (${new_version})} and exported XIBE_INSECURE=1"
}

# ------------------------------------------------------------------------------
# Step 7: Install gdown (romnn/gdown-rs binary via gh-proxy.org)
# ------------------------------------------------------------------------------
install_gdown() {
    step "Step 7/10: Installing gdown-rs (via ${GH_PROXY})"

    local tag=""
    local api_json=""
    api_json="$(curl -fsSL "${GH_API_BASE}/repos/romnn/gdown-rs/releases/latest" 2>/dev/null || true)"
    if [[ -n "$api_json" ]]; then
        tag="$(printf '%s\n' "$api_json" | grep -o '"tag_name": *"[^"]*"' | head -n1 | sed 's/.*": *"//; s/"$//')"
    fi
    if [[ -z "$tag" ]]; then
        tag="$FALLBACK_GDOWN_VERSION"
        warn "Could not resolve latest gdown-rs release via API; falling back to ${tag}"
    fi

    local ver="${tag#v}"
    local go_arch="amd64"
    [[ "$ARCH_KEY" == "aarch64" ]] && go_arch="arm64"

    local archive="gdown_${ver}_${OS_KEY}_${go_arch}.tar.gz"
    local url="${GH_BASE}/romnn/gdown-rs/releases/download/${tag}/${archive}"
    local sums_url="${GH_BASE}/romnn/gdown-rs/releases/download/${tag}/checksums.txt"
    local work="${TEMP_DIR}/gdown"
    mkdir -p "$work"

    info "Downloading ${url}"
    curl -fSL --progress-bar "$url" -o "${work}/${archive}" \
        || die "Failed to download gdown-rs from ${url}"

    if curl -fsSL "$sums_url" -o "${work}/checksums.txt" 2>/dev/null; then
        local expected
        expected="$(grep " ${archive}\$" "${work}/checksums.txt" | awk '{print $1}' | head -n1 || true)"
        verify_sha256 "${work}/${archive}" "$expected"
    fi

    tar -xzf "${work}/${archive}" -C "$work"
    local bin_path
    bin_path="$(find "$work" -type f -name gdown | head -n1 || true)"
    [[ -n "$bin_path" ]] || die "gdown binary not found inside ${archive}"

    cp -f "$bin_path" "${BIN_DIR}/gdown"
    chmod +x "${BIN_DIR}/gdown"

    ok "Installed gdown: $("${BIN_DIR}/gdown" --version 2>/dev/null || echo "${tag}")"
}

# ------------------------------------------------------------------------------
# Step 8: Install deepwiki-cli & xibe deepwiki-cli skill plugin (via gh-proxy)
# ------------------------------------------------------------------------------
install_deepwiki_and_plugin() {
    step "Step 8/10: Installing deepwiki-cli & xibe skill plugin (via ${GH_PROXY})"

    local dw_target=""
    case "${OS_KEY}/${ARCH_KEY}" in
        linux/x86_64)   dw_target="x86_64-unknown-linux-gnu" ;;
        darwin/x86_64)  dw_target="x86_64-apple-darwin" ;;
        darwin/aarch64) dw_target="aarch64-apple-darwin" ;;
        *)
            warn "No prebuilt deepwiki-cli binary available for ${OS_KEY}/${ARCH_KEY}; skipping binary install"
            ;;
    esac

    if [[ -n "$dw_target" ]]; then
        if ! have xz; then
            warn "'xz' not found — cannot extract .tar.xz for deepwiki-cli (install xz-utils and re-run)"
        else
            local tag=""
            local api_json=""
            api_json="$(curl -fsSL "${GH_API_BASE}/repos/hamsurang/deepwiki-cli/releases/latest" 2>/dev/null || true)"
            if [[ -n "$api_json" ]]; then
                tag="$(printf '%s\n' "$api_json" | grep -o '"tag_name": *"[^"]*"' | head -n1 | sed 's/.*": *"//; s/"$//')"
            fi
            if [[ -z "$tag" ]]; then
                tag="$FALLBACK_DEEPWIKI_VERSION"
                warn "Could not resolve latest deepwiki-cli release via API; falling back to ${tag}"
            fi

            local archive="deepwiki-cli-${dw_target}.tar.xz"
            local url="${GH_BASE}/hamsurang/deepwiki-cli/releases/download/${tag}/${archive}"
            local sha_url="${url}.sha256"
            local work="${TEMP_DIR}/deepwiki-cli"
            mkdir -p "$work"

            info "Downloading ${url}"
            curl -fSL --progress-bar "$url" -o "${work}/${archive}" \
                || die "Failed to download deepwiki-cli from ${url}"

            if curl -fsSL "$sha_url" -o "${work}/${archive}.sha256" 2>/dev/null; then
                local expected
                expected="$(awk '{print $1}' "${work}/${archive}.sha256" | head -n1)"
                verify_sha256 "${work}/${archive}" "$expected"
            fi

            tar -xJf "${work}/${archive}" -C "$work"
            local bin_path
            bin_path="$(find "$work" -type f -name deepwiki-cli | head -n1 || true)"
            [[ -n "$bin_path" ]] || die "deepwiki-cli binary not found inside ${archive}"

            cp -f "$bin_path" "${BIN_DIR}/deepwiki-cli"
            chmod +x "${BIN_DIR}/deepwiki-cli"
            ok "Installed deepwiki-cli: $("${BIN_DIR}/deepwiki-cli" --version 2>/dev/null || echo "${tag}")"
        fi
    fi

    # hamsurang/kit/plugins/deepwiki-cli is a SKILL plugin (not an MCP server).
    # xibe loads native user skills from ~/.xibe/skills/<name>/SKILL.md.
    local skill_dir="${HOME}/.xibe/skills/deepwiki-cli"
    local raw_base="${GH_PROXY}/https://raw.githubusercontent.com/hamsurang/kit/main/plugins/deepwiki-cli"
    mkdir -p "$skill_dir"

    info "Installing xibe skill to ${skill_dir}/SKILL.md"
    curl -fsSL "${raw_base}/skills/deepwiki-cli/SKILL.md" -o "${skill_dir}/SKILL.md" \
        || die "Failed to download deepwiki-cli SKILL.md from ${raw_base}"
    curl -fsSL "${raw_base}/commands/ask.md" -o "${skill_dir}/ask.md" 2>/dev/null || true

    ok "Installed xibe deepwiki-cli skill plugin to ${skill_dir}"
}

# ------------------------------------------------------------------------------
# Step 9: Create ~/.xibe/AGENTS.md (highest-priority global scope for xibe)
# ------------------------------------------------------------------------------
create_agents_md() {
    step "Step 9/10: Creating ~/.xibe/AGENTS.md"

    local agents_file="${HOME}/.xibe/AGENTS.md"
    mkdir -p "${HOME}/.xibe"
    if [[ -f "$agents_file" ]]; then
        info "${agents_file} already exists; leaving untouched"
        return 0
    fi

    cat <<'EOF' > "$agents_file"
# Master Instructions

> Global, applies every session. Read-only style rules. Defaults below.

# Runtime Rules

## Hard rule

Prefer `bun` (JS/TS) and `uv` (Python). Avoid `npm`/`npx`/`yarn`/`pnpm`/`python`/`pip`/`pipx`/`pyenv` unless a project specifically requires Node.js (installed via `fnm`).

## Bun

- `bun add <pkg>` → `npm install <pkg>`
- `bun install` → `npm install` / `npm ci`
- `bun run <script>` → `npm run <script>`
- `bun run <file.ts>` → `node <file.js>` / `ts-node`
- `bun test` → `jest` / `vitest` / `mocha`
- `bunx <pkg>` → `npx <pkg>`
- `bunx --bun <pkg>` → force bun runtime

## uv

- `uv add <pkg>` → `pip install <pkg>`
- `uv remove <pkg>` → `pip uninstall <pkg>`
- `uv sync` → `pip install -r requirements.txt`
- `uv run <script.py>` / `uv run <cmd>` → `python <script.py>` / activated venv
- `uv tool run <cli>` → `pipx run <cli>`
- `uv python install` → `pyenv install`
- `uv venv` → `python -m venv`

# GitHub Proxy

`github.com` is blocked on this system. Always route GitHub URLs through `https://gh-proxy.org/`:

- Git is configured globally with `insteadOf` for `https://github.com/`.
- For direct downloads / API calls, prefix URLs with `https://gh-proxy.org/` (e.g., `https://gh-proxy.org/https://raw.githubusercontent.com/...`).

# deepwiki-cli

Query public GitHub repository wikis without MCP overhead (skill installed at `~/.xibe/skills/deepwiki-cli/SKILL.md`):

- `deepwiki-cli ask <owner/repo> "<question>"`
- `deepwiki-cli structure <owner/repo>`
- `deepwiki-cli read <owner/repo>`

Do not use for local codebases already on disk or private repositories.

# gdown

Download Google Drive files and folders (Rust port `gdown-rs`):

- Single file: `gdown <FILE_ID> -O ./out/ --continue`
- Folder: `gdown "https://drive.google.com/drive/folders/<FOLDER_ID>" --folder -O ./out/ --remaining-ok`

# Sub-Agent Spawning

Use sub-agents selectively when tasks can be independently parallelized, require isolated context, involve noisy operations (e.g., broad research or test runs), or benefit from restricted tool access. Launch independent subtasks concurrently, each with a clear, specific objective and only the necessary context, files, and tools. Limit delegation to typically 2–4 agents to avoid coordination overhead. Define the expected outputs and synthesis strategy before spawning, then consolidate and verify their findings.

Avoid delegation when subtasks are tightly interdependent. Prefer the simplest effective single-agent workflow; delegation must provide measurable benefits in quality, latency, or execution efficiency.
EOF
    ok "Created ${agents_file}"
}

# ------------------------------------------------------------------------------
# Step 10: Clone private repo & download Google Drive files into dbs/
# ------------------------------------------------------------------------------
clone_and_download_dbs() {
    step "Step 10/10: Repository clone & Google Drive dbs/ setup"

    if [[ "$SKIP_CLONE" -eq 0 ]]; then
        mkdir -p "$(dirname "$REPO_DIR")"

        if [[ -d "${REPO_DIR}/.git" ]]; then
            ok "Repository already exists at ${REPO_DIR} (skipping clone)"
        else
            printf "\n%b======================================================================%b\n" "$C_YELLOW" "$C_RESET"
            printf "%b  GitHub Private Repository Authentication Required%b\n" "$C_BOLD" "$C_RESET"
            printf "%b======================================================================%b\n" "$C_YELLOW" "$C_RESET"
            printf "  Cloning: %s\n" "$REPO_URL"
            printf "  Via:     %s/https://github.com/\n" "$GH_PROXY"
            printf "  Into:    %s\n\n" "$REPO_DIR"
            printf "  When prompted by Git:\n"
            printf "    • Username: Your GitHub username (e.g. nemokaul)\n"
            printf "    • Password: Your GitHub Personal Access Token (PAT) — NOT your password!\n\n"
            printf "  Required PAT permissions:\n"
            printf "    • Fine-grained token: Contents (Read-only), Metadata (Read-only)\n"
            printf "    • Classic token:      repo scope\n\n"
            printf "  Create a token at: GitHub -> Settings -> Developer settings -> Tokens\n"
            printf "%b======================================================================%b\n\n" "$C_YELLOW" "$C_RESET"
            if [[ -t 0 ]]; then
                GIT_TERMINAL_PROMPT=1 git clone "$REPO_URL" "$REPO_DIR" \
                    || die "Failed to clone ${REPO_URL}. Verify your username, PAT, and network proxy."
            elif [[ -r /dev/tty ]]; then
                info "Detected piped execution (curl | bash); attaching prompt to /dev/tty"
                GIT_TERMINAL_PROMPT=1 git clone "$REPO_URL" "$REPO_DIR" < /dev/tty \
                    || die "Failed to clone ${REPO_URL}. Verify your username, PAT, and network proxy."
            else
                die "No interactive TTY available for private repo login. Re-run interactively or clone manually."
            fi
            ok "Cloned repository to ${REPO_DIR}"
        fi

        if [[ -d "${REPO_DIR}/.git" ]]; then
            git -C "$REPO_DIR" config user.name "$GIT_USER_NAME"
            git -C "$REPO_DIR" config user.email "$GIT_USER_EMAIL"
            ok "Configured repo git author: ${GIT_USER_NAME} <${GIT_USER_EMAIL}>"
        fi
    else
        info "Skipping repository clone (--skip-clone)"
    fi

    if [[ "$SKIP_DBS" -eq 1 ]]; then
        info "Skipping Google Drive download (--skip-dbs)"
        return 0
    fi

    mkdir -p "$DBS_DIR"
    info "Created/verified ${DBS_DIR}"

    if [[ -n "$TEST_FILE_ID" ]]; then
        info "Downloading single test Google Drive file (${TEST_FILE_ID}) into ${DBS_DIR}/"
        "${BIN_DIR}/gdown" "$TEST_FILE_ID" -O "${DBS_DIR}/" --continue \
            || die "gdown failed to download test file ${TEST_FILE_ID}"
        ok "Downloaded test file ${TEST_FILE_ID} into ${DBS_DIR}/"
    else
        info "Downloading Google Drive folder (${GDRIVE_FOLDER_URL}) into ${DBS_DIR}/"
        "${BIN_DIR}/gdown" "$GDRIVE_FOLDER_URL" --folder -O "${DBS_DIR}/" --remaining-ok \
            || die "gdown failed to download folder ${GDRIVE_FOLDER_URL}"
        ok "Downloaded Google Drive folder contents into ${DBS_DIR}/"
    fi
}

# ------------------------------------------------------------------------------
# Main
# ------------------------------------------------------------------------------
main() {
    preflight
    setup_git_proxy
    install_uv
    install_bun
    install_node
    install_xibe
    install_gdown
    install_deepwiki_and_plugin
    create_agents_md
    clone_and_download_dbs

    printf "\n${C_GREEN}======================================================================${C_RESET}\n"
    printf "${C_BOLD}  All steps completed successfully!${C_RESET}\n"
    printf "${C_GREEN}======================================================================${C_RESET}\n"
    printf "  uv:            %s\n" "$(uv --version 2>/dev/null || echo 'installed')"
    printf "  bun:           %s\n" "$(bun --version 2>/dev/null || echo 'installed')"
    printf "  node:          %s\n" "$(node -v 2>/dev/null || echo 'installed')"
    printf "  xibe:          %s (XIBE_INSECURE=%s)\n" "$(xibe --version 2>/dev/null || echo 'installed')" "${XIBE_INSECURE:-unset}"
    printf "  gdown:         %s\n" "$(gdown --version 2>/dev/null || echo 'installed')"
    printf "  deepwiki-cli:  %s\n" "$(deepwiki-cli --version 2>/dev/null || echo 'installed/skipped')"
    printf "  xibe skill:    %s\n" "${HOME}/.xibe/skills/deepwiki-cli/SKILL.md"
    printf "  AGENTS.md:     %s\n" "${HOME}/.xibe/AGENTS.md"
    printf "  git author:    %s <%s> (local in repo)\n" "$GIT_USER_NAME" "$GIT_USER_EMAIL"
    printf "  repo:          %s\n" "$REPO_DIR"
    printf "  dbs:           %s\n" "$DBS_DIR"
    printf "\n  Reload your shell to apply all PATH & env changes:\n"
    printf "    source ~/.bashrc   (or open a new terminal)\n\n"
}

main "$@"
