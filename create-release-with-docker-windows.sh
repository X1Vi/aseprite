#!/usr/bin/env bash
#
# build-in-docker-windows.sh
# Compile Aseprite for Windows inside a Docker container.
#
# This script:
#   1. Downloads pre-compiled Skia (from aseprite/skia releases)
#   2. Compiles Aseprite with MSVC (Windows ABI-compatible with Skia)
#   3. Extracts the final binary to ./build-output/
#   4. Optionally starts an FTP server to serve the compiled binary
#
# Usage:
#   chmod +x build-in-docker-windows.sh
#   ./build-in-docker-windows.sh            # build only
#   ./build-in-docker-windows.sh --ftp      # build + start FTP server automatically
#   ./build-in-docker-windows.sh ftp        # start FTP server only (if already built)
#
# Requirements:
#   - Docker Desktop with Windows container support
#   - bash (Git Bash, MSYS2, WSL, etc.)
#   - curl, unzip
#

set -euo pipefail

# ── Parse arguments ──────────────────────────────────────────────────────────

AUTO_FTP=false
FTP_ONLY=false

for arg in "$@"; do
    case "$arg" in
        --ftp)  AUTO_FTP=true ;;
        ftp)    FTP_ONLY=true ;;
    esac
done

# ── Sanity checks ───────────────────────────────────────────────────────────

if ! command -v docker &>/dev/null; then
    echo "ERROR: Docker is not installed or not in PATH."
    echo "Install Docker: https://docs.docker.com/engine/install/"
    exit 1
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$SCRIPT_DIR"

# Verify we're at the root of an Aseprite checkout.
if [[ ! -f "EULA.txt" || ! -f "CMakeLists.txt" ]]; then
    echo "ERROR: Run this script from the root of the Aseprite source tree."
    exit 1
fi

# Ensure submodules are initialized.
if [[ ! -f "laf/CMakeLists.txt" ]]; then
    echo "Initializing git submodules..."
    git submodule update --init --recursive
fi

# ── Skia download info ──────────────────────────────────────────────────────

SKIA_TAG=$(cat laf/misc/skia-tag.txt | tr -d '[:space:]')
SKIA_ZIP="Skia-Windows-Release-x64.zip"
SKIA_URL="https://github.com/aseprite/skia/releases/download/${SKIA_TAG}/${SKIA_ZIP}"

BUILD_DIR="$SCRIPT_DIR/.docker-build"
OUTPUT_DIR="$SCRIPT_DIR/build-output"

if $FTP_ONLY; then
    echo "============================================================"
    echo " Aseprite FTP Server (pre-built binary)"
    echo "============================================================"
    echo ""
else
    echo "============================================================"
    echo " Aseprite Docker Build (Windows)"
    echo "============================================================"
    echo " Skia tag : ${SKIA_TAG}"
    echo " Skia url : ${SKIA_URL}"
    echo ""

    # Verify the Skia download URL is reachable.
    echo "Verifying Skia download URL..."
    HTTP_CODE=$(curl -sIL --ssl-revoke-best-effort \
                -o /dev/null -w "%{http_code}" "${SKIA_URL}" 2>/dev/null || echo "000")
    if [[ "$HTTP_CODE" != "200" ]]; then
        echo "ERROR: Skia download returned HTTP ${HTTP_CODE}"
        echo "URL: ${SKIA_URL}"
        echo "Check that the tag '${SKIA_TAG}' matches a valid release at:"
        echo "  https://github.com/aseprite/skia/releases"
        exit 1
    fi
    echo "  -> OK (HTTP 200)"

    # ── Fresh build/output directories ──────────────────────────────────

    rm -rf "$BUILD_DIR" "$OUTPUT_DIR"
    mkdir -p "$BUILD_DIR" "$OUTPUT_DIR"

    # ── Generate Dockerfile ─────────────────────────────────────────────

    echo "Generating Dockerfile..."

    cat > "$BUILD_DIR/Dockerfile" <<DOCKERFILE
# ═══════════════════════════════════════════════════════════════════
# Stage 1: Build Aseprite
# ═══════════════════════════════════════════════════════════════════
FROM mcr.microsoft.com/windows/servercore:ltsc2022 AS builder

SHELL ["powershell", "-Command", "\$ErrorActionPreference = 'Stop'; \$ProgressPreference = 'SilentlyContinue';"]

# Install Visual Studio 2022 Build Tools (C++ workload)
ADD https://aka.ms/vs/17/release/vs_BuildTools.exe C:\\TEMP\\vs_BuildTools.exe
RUN & 'C:\\TEMP\\vs_BuildTools.exe' '--quiet', '--wait', '--norestart', '--installPath', 'C:\\BuildTools', '--add', 'Microsoft.VisualStudio.Workload.VCTools', '--includeRecommended'; \
    Remove-Item -Force 'C:\\TEMP\\vs_BuildTools.exe'; \
    if (\\\$LASTEXITCODE -ne 0 -and \\\$LASTEXITCODE -ne 3010) { throw "VS Build Tools install failed" }

# Install CMake
RUN Invoke-WebRequest -Uri 'https://github.com/Kitware/CMake/releases/download/v3.27.8/cmake-3.27.8-windows-x86_64.zip' -OutFile 'cmake.zip'; \
    Expand-Archive -Path 'cmake.zip' -DestinationPath 'C:\\'; \
    Remove-Item -Force 'cmake.zip'

# Install Ninja
RUN Invoke-WebRequest -Uri 'https://github.com/ninja-build/ninja/releases/download/v1.11.1/ninja-win.zip' -OutFile 'ninja.zip'; \
    Expand-Archive -Path 'ninja.zip' -DestinationPath 'C:\\ninja'; \
    Remove-Item -Force 'ninja.zip'

# Add CMake and Ninja to system PATH
RUN setx /M PATH "\\\$env:PATH;C:\\Program Files\\CMake\\bin;C:\\ninja"

# ── Download pre-compiled Skia ──────────────────────────────────
ARG SKIA_URL
ARG SKIA_ZIP
WORKDIR C:\\deps
RUN Invoke-WebRequest -Uri \${SKIA_URL} -OutFile \${SKIA_ZIP}; \
    Expand-Archive -Path \${SKIA_ZIP} -DestinationPath 'C:\\deps'; \
    Remove-Item -Force \${SKIA_ZIP}; \
    if (-not (Test-Path 'C:\\deps\\out\\Release-x64\\skia.lib')) { throw 'Skia library not found at C:\\deps\\out\\Release-x64\\skia.lib' }

# ── Copy Aseprite source ────────────────────────────────────────
COPY . C:\\aseprite

# ── Configure and build with cmake + ninja ──────────────────────
# VsDevCmd.bat sets up the MSVC environment (cl.exe, linker, paths).
SHELL ["cmd", "/S", "/C"]
WORKDIR C:\\aseprite\\build
RUN call "C:\\BuildTools\\Common7\\Tools\\VsDevCmd.bat" -arch=x64 && \
    cmake \
        -DCMAKE_BUILD_TYPE=RelWithDebInfo \
        -DLAF_BACKEND=skia \
        -DSKIA_DIR=C:\\deps \
        -DSKIA_LIBRARY_DIR=C:\\deps\\out\\Release-x64 \
        -DSKIA_LIBRARY=C:\\deps\\out\\Release-x64\\skia.lib \
        -G Ninja \
        .. \
    && ninja aseprite

# ═══════════════════════════════════════════════════════════════════
# Stage 2: Minimal runtime image
# ═══════════════════════════════════════════════════════════════════
FROM mcr.microsoft.com/windows/servercore:ltsc2022 AS runtime

COPY --from=builder C:\\aseprite\\build\\bin\\aseprite.exe C:\\aseprite.exe

ENTRYPOINT ["C:\\aseprite.exe"]
DOCKERFILE

    # ── Generate FTP Dockerfile (Linux-based, separate from Windows build) ──

    cat > "$BUILD_DIR/Dockerfile.ftp" <<FTPDOCKER
FROM alpine:3.20 AS ftp

RUN apk add --no-cache vsftpd && \\
    mkdir -p /var/run/vsftpd/empty

RUN echo "anonymous_enable=YES"     > /etc/vsftpd/vsftpd.conf && \\
    echo "local_enable=NO"         >> /etc/vsftpd/vsftpd.conf && \\
    echo "write_enable=NO"         >> /etc/vsftpd/vsftpd.conf && \\
    echo "anon_upload_enable=NO"   >> /etc/vsftpd/vsftpd.conf && \\
    echo "anon_mkdir_write_enable=NO" >> /etc/vsftpd/vsftpd.conf && \\
    echo "dirmessage_enable=NO"    >> /etc/vsftpd/vsftpd.conf && \\
    echo "xferlog_enable=NO"       >> /etc/vsftpd/vsftpd.conf && \\
    echo "connect_from_port_20=YES" >> /etc/vsftpd/vsftpd.conf && \\
    echo "pasv_min_port=21000"     >> /etc/vsftpd/vsftpd.conf && \\
    echo "pasv_max_port=21010"     >> /etc/vsftpd/vsftpd.conf && \\
    echo "seccomp_sandbox=NO"      >> /etc/vsftpd/vsftpd.conf && \\
    echo "anon_root=/data"         >> /etc/vsftpd/vsftpd.conf

COPY aseprite.exe /data/aseprite

VOLUME /data
EXPOSE 21 21000-21010
CMD ["vsftpd", "/etc/vsftpd/vsftpd.conf"]
FTPDOCKER
fi

# ── Build the Docker image (skip if ftp-only mode and image already exists) ─

IMAGE_NAME="aseprite-windows"
FTP_IMAGE_NAME="aseprite-ftp"

if ! $FTP_ONLY; then
    echo ""
    echo "Building Docker image '${IMAGE_NAME}'..."
    echo "This will take several minutes (downloading Skia + compiling Aseprite)."
    echo "Note: This builds a Windows container. Requires Docker Desktop in Windows container mode."
    echo ""

    docker build \
        --build-arg SKIA_ZIP="${SKIA_ZIP}" \
        --build-arg SKIA_URL="${SKIA_URL}" \
        -t "${IMAGE_NAME}" \
        -f "$BUILD_DIR/Dockerfile" \
        "$SCRIPT_DIR"

    # ── Extract binary from the runtime stage ────────────────────────────────

    echo ""
    echo "Extracting binary from Docker image..."
    TMP_CONTAINER=$(docker create "${IMAGE_NAME}")
    docker cp "${TMP_CONTAINER}:C:/aseprite.exe" "${OUTPUT_DIR}/aseprite.exe"
    docker rm "${TMP_CONTAINER}" >/dev/null

    # ── Build FTP server image ───────────────────────────────────────────────

    echo ""
    echo "Building FTP server image '${FTP_IMAGE_NAME}'..."
    docker build \
        -t "${FTP_IMAGE_NAME}" \
        -f "$BUILD_DIR/Dockerfile.ftp" \
        "$OUTPUT_DIR"
fi

# ── Cleanup temp files ──────────────────────────────────────────────────────

rm -rf "$BUILD_DIR"

# ── Done / Print build summary ──────────────────────────────────────────────

if ! $FTP_ONLY; then
    echo ""
    echo "============================================================"
    echo " BUILD SUCCESSFUL"
    echo "============================================================"
    echo ""
    echo " Binary:   ${OUTPUT_DIR}/aseprite.exe"
    echo " Size:     $(du -h "${OUTPUT_DIR}/aseprite.exe" | cut -f1)"
    echo ""
    echo " Run directly (Windows host):"
    echo "   ${OUTPUT_DIR}/aseprite.exe"
    echo ""
    echo " Or run in Docker (no local deps needed):"
    echo "   docker run --rm -it \\"
    echo "     ${IMAGE_NAME}"
    echo ""
fi

# ── FTP Server ──────────────────────────────────────────────────────────────

FTP_CONTAINER="aseprite-ftp-server"
FTP_START=false

if $FTP_ONLY; then
    FTP_START=true
elif $AUTO_FTP; then
    FTP_START=true
else
    # Ask user if they want to start the FTP server
    echo ""
    read -p "Start FTP server to serve the binary? [Y/n] " REPLY
    REPLY=$(echo "$REPLY" | tr '[:upper:]' '[:lower:]')
    if [[ -z "$REPLY" || "$REPLY" == "y" || "$REPLY" == "yes" ]]; then
        FTP_START=true
    fi
fi

if $FTP_START; then
    # Stop any previously running FTP container
    if docker ps -a --format '{{.Names}}' | grep -qx "${FTP_CONTAINER}"; then
        echo "Stopping previous FTP server..."
        docker rm -f "${FTP_CONTAINER}" >/dev/null 2>&1
    fi

    # Check if FTP image exists
    if ! docker image inspect "${FTP_IMAGE_NAME}" >/dev/null 2>&1; then
        echo "ERROR: FTP image '${FTP_IMAGE_NAME}' not found."
        echo "Run './build-in-docker-windows.sh' first to build everything."
        exit 1
    fi

    echo ""
    echo "Starting FTP server container '${FTP_CONTAINER}'..."
    docker run -d \
        --name "${FTP_CONTAINER}" \
        --restart unless-stopped \
        -p 21:21 \
        -p 21000-21010:21000-21010 \
        "${FTP_IMAGE_NAME}"

    echo ""
    echo "============================================================"
    echo " FTP SERVER RUNNING"
    echo "============================================================"
    echo ""
    echo " Download the binary with an FTP client:"
    echo ""
    echo "   ftp $(hostname -I 2>/dev/null | awk '{print $1}' || echo 'localhost')"
    echo "   Name: anonymous"
    echo "   Password: (empty)"
    echo "   ftp> binary"
    echo "   ftp> get aseprite.exe"
    echo "   ftp> quit"
    echo ""
    echo " Or one-liner with curl:"
    echo "   curl -O ftp://localhost/aseprite.exe"
    echo ""
    echo " Stop the FTP server:"
    echo "   docker rm -f ${FTP_CONTAINER}"
    echo ""
fi
