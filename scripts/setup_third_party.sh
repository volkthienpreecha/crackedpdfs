#!/usr/bin/env bash
set -euo pipefail

usage() {
  cat <<'USAGE'
Usage: scripts/setup_third_party.sh [--force]

Downloads libtorch + Pdfium into third_party/ and copies Pdfium's shared
library into the confusion-matrix binaries directory.

Environment overrides:
  LIBTORCH_URL        Custom download URL for libtorch
  LIBTORCH_SHA256     Expected SHA256 checksum for libtorch archive
  PDFIUM_URL          Custom download URL for Pdfium
  PDFIUM_SHA256       Expected SHA256 checksum for Pdfium archive

Use --force to re-download and overwrite existing artifacts.
USAGE
}

FORCE_DOWNLOAD=0
while [ "$#" -gt 0 ]; do
  case "$1" in
    -f|--force)
      FORCE_DOWNLOAD=1
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "Unknown argument: $1" >&2
      usage >&2
      exit 1
      ;;
  esac
  shift
done

ROOT="$(cd -- "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
THIRD_PARTY="$ROOT/third_party"
BIN_DIR="$ROOT/src/backend/services/processing/layers/02-watermarking/confusion-matrix-layer/binaries"
LIBTORCH_DIR="$THIRD_PARTY/libtorch"

mkdir -p "$THIRD_PARTY" "$BIN_DIR"

log() {
  printf '[setup] %s\n' "$*"
}

need_cmd() {
  if ! command -v "$1" >/dev/null 2>&1; then
    echo "Error: required command '$1' not found in PATH" >&2
    exit 1
  fi
}

need_cmd curl
need_cmd unzip
need_cmd tar

OS_NAME="$(uname -s)"
ARCH="$(uname -m)"

# These must match the crates in confusion-matrix-layer/rust/Cargo.lock: tch 0.28 builds only against
# libtorch 2.16, and pdfium-render 0.8.36 expects the functions in Pdfium 7350.
LIBTORCH_VERSION="2.16"
PDFIUM_BUILD="7350"

case "$OS_NAME" in
  Linux)
    PLATFORM_KEY="linux"
    DEFAULT_LIBTORCH_URL="https://download.pytorch.org/libtorch/cpu/libtorch-shared-with-deps-2.16.0%2Bcpu.zip"
    LIBTORCH_SENTINEL="$LIBTORCH_DIR/lib/libtorch.so"
    DEFAULT_PDFIUM_URL="https://github.com/bblanchon/pdfium-binaries/releases/download/chromium/7350/pdfium-linux-x64.tgz"
    PDFIUM_LIB_NAME="libpdfium.so"
    ;;
  Darwin)
    PLATFORM_KEY="mac"
    if [ "$ARCH" = "arm64" ]; then
      DEFAULT_LIBTORCH_URL="https://download.pytorch.org/libtorch/cpu/libtorch-macos-arm64-2.16.0.zip"
      DEFAULT_PDFIUM_URL="https://github.com/bblanchon/pdfium-binaries/releases/download/chromium/7350/pdfium-mac-arm64.tgz"
    else
      # PyTorch no longer publishes libtorch for Intel Macs, so a build of 2.16 has to be supplied.
      DEFAULT_LIBTORCH_URL=""
      DEFAULT_PDFIUM_URL="https://github.com/bblanchon/pdfium-binaries/releases/download/chromium/7350/pdfium-mac-x64.tgz"
    fi
    LIBTORCH_SENTINEL="$LIBTORCH_DIR/lib/libtorch.dylib"
    PDFIUM_LIB_NAME="libpdfium.dylib"
    ;;
  MINGW*|MSYS*|CYGWIN*)
    PLATFORM_KEY="windows"
    DEFAULT_LIBTORCH_URL="https://download.pytorch.org/libtorch/cpu/libtorch-win-shared-with-deps-2.16.0%2Bcpu.zip"
    LIBTORCH_SENTINEL="$LIBTORCH_DIR/lib/torch_cpu.dll"
    DEFAULT_PDFIUM_URL="https://github.com/bblanchon/pdfium-binaries/releases/download/chromium/7350/pdfium-win-x64.tgz"
    PDFIUM_LIB_NAME="pdfium.dll"
    ;;
  *)
    echo "Unsupported platform: $OS_NAME" >&2
    exit 1
    ;;
esac

PDFIUM_SENTINEL="$BIN_DIR/$PDFIUM_LIB_NAME"
PDFIUM_WORK_DIR="$THIRD_PARTY/pdfium-$PLATFORM_KEY"

LIBTORCH_URL="${LIBTORCH_URL:-$DEFAULT_LIBTORCH_URL}"
PDFIUM_URL="${PDFIUM_URL:-$DEFAULT_PDFIUM_URL}"

libtorch_filename=$(basename "${LIBTORCH_URL%%\?*}")
pdfium_filename=$(basename "${PDFIUM_URL%%\?*}")
LIBTORCH_ARCHIVE="$THIRD_PARTY/$libtorch_filename"
PDFIUM_ARCHIVE="$THIRD_PARTY/$pdfium_filename"

maybe_verify() {
  local expected="$1"
  local file="$2"

  if [ -z "$expected" ]; then
    return
  fi

  if command -v sha256sum >/dev/null 2>&1; then
    echo "$expected  $file" | sha256sum --check -
  elif command -v shasum >/dev/null 2>&1; then
    echo "$expected  $file" | shasum -a 256 --check -
  else
    log "Checksum tools unavailable; skipping verification for $(basename "$file")"
  fi
}

download_file() {
  local url="$1"
  local dest="$2"
  local force="$3"

  if [ "$force" -eq 0 ] && [ -f "$dest" ]; then
    log "Using cached $(basename "$dest")"
    return
  fi

  log "Downloading $(basename "$dest")"
  rm -f "$dest"
  local tmp="${dest}.part"
  curl -L --fail --progress-bar "$url" -o "$tmp"
  mv "$tmp" "$dest"
}

# Both archives record their version. Nothing is printed when the record is missing, as it can be in
# a custom build, and that copy is then kept.
installed_libtorch_version() {
  if [ -f "$LIBTORCH_DIR/build-version" ]; then
    tr -d '[:space:]' <"$LIBTORCH_DIR/build-version"
  fi
}

installed_pdfium_build() {
  if [ -f "$PDFIUM_WORK_DIR/VERSION" ]; then
    tr -d '\r' <"$PDFIUM_WORK_DIR/VERSION" | sed -n 's/^BUILD=//p'
  fi
}

install_libtorch() {
  local force="$FORCE_DOWNLOAD"
  if [ "$force" -eq 0 ] && [ -f "$LIBTORCH_SENTINEL" ]; then
    local installed
    installed="$(installed_libtorch_version)"
    case "$installed" in
      ""|"$LIBTORCH_VERSION"|"$LIBTORCH_VERSION".*)
        log "libtorch ${installed:-(unknown version)} already installed at $LIBTORCH_DIR"
        return
        ;;
    esac
    log "Replacing libtorch $installed, because the Rust layer needs $LIBTORCH_VERSION"
    force=1
  fi

  if [ -z "$LIBTORCH_URL" ]; then
    echo "Error: there is no official libtorch 2.16 for Intel Macs. Set LIBTORCH_URL to your own build." >&2
    exit 1
  fi

  download_file "$LIBTORCH_URL" "$LIBTORCH_ARCHIVE" "$force"
  maybe_verify "${LIBTORCH_SHA256:-}" "$LIBTORCH_ARCHIVE"
  log "Extracting libtorch..."
  rm -rf "$LIBTORCH_DIR"
  unzip -q "$LIBTORCH_ARCHIVE" -d "$THIRD_PARTY"
}

install_pdfium() {
  local force="$FORCE_DOWNLOAD"
  if [ "$force" -eq 0 ]; then
    local installed
    installed="$(installed_pdfium_build)"
    # A custom PDFIUM_URL may point at any build, so only the default one is checked.
    if [ -n "$installed" ] && [ "$installed" != "$PDFIUM_BUILD" ] && [ "$PDFIUM_URL" = "$DEFAULT_PDFIUM_URL" ]; then
      log "Replacing Pdfium $installed, because the Rust layer needs $PDFIUM_BUILD"
      # The archive has the same name in every release, so a cached one is out of date too.
      force=1
    elif [ -f "$PDFIUM_SENTINEL" ]; then
      log "Pdfium ${installed:-(unknown build)} already available at $PDFIUM_SENTINEL"
      return
    fi
  fi

  download_file "$PDFIUM_URL" "$PDFIUM_ARCHIVE" "$force"
  maybe_verify "${PDFIUM_SHA256:-}" "$PDFIUM_ARCHIVE"
  log "Extracting Pdfium..."
  rm -rf "$PDFIUM_WORK_DIR"
  mkdir -p "$PDFIUM_WORK_DIR"
  tar -xzf "$PDFIUM_ARCHIVE" -C "$PDFIUM_WORK_DIR"
  # The Windows archive keeps the library in bin/, the Linux and macOS ones in lib/.
  local source="$PDFIUM_WORK_DIR/lib/$PDFIUM_LIB_NAME"
  if [ "$PLATFORM_KEY" = "windows" ]; then
    source="$PDFIUM_WORK_DIR/bin/$PDFIUM_LIB_NAME"
  fi
  if [ ! -f "$source" ]; then
    echo "Pdfium archive did not contain $PDFIUM_LIB_NAME" >&2
    exit 1
  fi
  cp "$source" "$PDFIUM_SENTINEL"
  log "Pdfium library placed at $PDFIUM_SENTINEL"
}

install_libtorch
install_pdfium

cat <<EOF
[setup] Native dependencies ready.
[setup] Pdfium shared library copied to $PDFIUM_SENTINEL.
[setup] Export LIBTORCH=$LIBTORCH_DIR (or set it in your .env) so the Rust layer can locate libtorch.
EOF
