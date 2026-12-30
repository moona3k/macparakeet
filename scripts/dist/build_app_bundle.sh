#!/usr/bin/env bash
set -euo pipefail

# Build a distributable MacParakeet.app bundle from release executables.
#
# This script:
# - builds the `MacParakeet` app and `macparakeet-cli` products in Release
# - assembles a minimal .app bundle (Info.plist + executables + bundled helper binaries)
# - bundles FFmpeg and yt-dlp into Resources and optionally bundles `node` for yt-dlp JS runtime support
#
# Outputs:
#   dist/MacParakeet.app
#
# Environment variables:
#   APP_NAME            (default: MacParakeet)
#   BUNDLE_ID           (default: com.macparakeet.MacParakeet)
#   VERSION             (default: 0.0.0; release builds must set this explicitly)
#   BUILD_NUMBER        (default: UTC timestamp, e.g. 20260213220512)
#   BUILD_GIT_COMMIT    (default: current git short SHA)
#   BUILD_DATE_UTC      (default: current UTC ISO-8601 timestamp)
#   BUILD_SOURCE        (default: dist-<build-system>-release)
#   MIN_MACOS_VERSION   (default: 14.2)
#   UNIVERSAL           (default: 0) build universal (arm64+x86_64) if 1
#   SKIP_BUILD          (default: 0) reuse existing Release binary if 1
#   BUILD_SYSTEM        (default: xcodebuild) app distribution requires xcodebuild
#   XCODE_DERIVED_DATA  (default: .build/xcode-dist) derived data path for xcodebuild
#   XCODE_BUILD_LOG     (default: /dev/null) append Xcode output and build timings here
#   FFMPEG_PATH         (default: auto-download static build) source ffmpeg binary to bundle
#   FFMPEG_VERSION      (default: release) 'release' or 'snapshot' from ffmpeg.martin-riedl.de
#   ALLOW_NON_PORTABLE_FFMPEG (default: 0) allow bundling ffmpeg with non-system dylib deps
#   BUNDLE_YTDLP       (default: 1) bundle yt-dlp helper seed
#   YTDLP_PATH         (default: auto-download latest) source yt-dlp binary to bundle
#   BUNDLE_NODE        (default: 1) bundle Node runtime for yt-dlp
#   NODE_VERSION       (default: 24.13.1) Node version used when downloading
#   BUNDLE_MEETING_ECHO_ASSETS (default: 1 when required or echo library/model paths are set, else 0)
#   REQUIRE_MEETING_ECHO_ASSETS (default: 0) fail if echo assets are not bundled
#   MACPARAKEET_MEETING_ECHO_AUTO_PREPARE (default: 1) build/download pinned default echo assets when paths are unset
#   MACPARAKEET_MEETING_ECHO_ASSETS_DIR (default: .build/meeting-echo-assets) prepared asset output/cache
#   LOCALVQE_CMAKE_BUILD_JOBS optional CMake parallelism for auto-prepared echo runtime; failed parallel builds retry once with -j1
#   MACPARAKEET_MEETING_ECHO_LIBRARY source dylib for meeting echo suppression
#   MACPARAKEET_MEETING_ECHO_DYLIB_DIR optional directory of dependent dylibs to copy into Frameworks
#   MACPARAKEET_MEETING_ECHO_MODEL source GGUF model for meeting echo suppression
#   MACPARAKEET_MEETING_ECHO_MODEL_NAME optional bundled GGUF filename (default: source basename)
#   MACPARAKEET_MEETING_ECHO_MODEL_SHA256 optional expected model SHA256
#   MIN_MACOS_VERSION is the ceiling for the auto-prepared LocalVQE runtime's
#   CMAKE_OSX_DEPLOYMENT_TARGET; bundled dylib slices with a higher minimum OS
#   version load command than MIN_MACOS_VERSION fail verification

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
DIST_DIR="$ROOT_DIR/dist"

. "$ROOT_DIR/scripts/dist/meeting_echo_asset_defaults.sh"

APP_NAME="${APP_NAME:-MacParakeet}"
BUNDLE_ID="${BUNDLE_ID:-com.macparakeet.MacParakeet}"
VERSION="${VERSION:-0.0.0}"
BUILD_NUMBER="${BUILD_NUMBER:-$(date -u +%Y%m%d%H%M%S)}"
BUILD_GIT_COMMIT="${BUILD_GIT_COMMIT:-$(git -C "$ROOT_DIR" rev-parse --short=12 HEAD 2>/dev/null || echo unknown)}"
BUILD_DATE_UTC="${BUILD_DATE_UTC:-$(date -u +%Y-%m-%dT%H:%M:%SZ)}"
MIN_MACOS_VERSION="${MIN_MACOS_VERSION:-$DEFAULT_MEETING_ECHO_MIN_MACOS_VERSION}"
UNIVERSAL="${UNIVERSAL:-0}"
SKIP_BUILD="${SKIP_BUILD:-0}"
BUILD_SYSTEM="${BUILD_SYSTEM:-xcodebuild}"
if [[ "$BUILD_SYSTEM" != "xcodebuild" ]]; then
  echo "App distribution requires BUILD_SYSTEM=xcodebuild for compiled assets and portable resource-bundle lookup. Unset BUILD_SYSTEM or set it to xcodebuild; swift build/test and SwiftPM CLI builds remain supported." >&2
  exit 1
fi
BUILD_SOURCE="${BUILD_SOURCE:-dist-${BUILD_SYSTEM}-release}"
XCODE_DERIVED_DATA="${XCODE_DERIVED_DATA:-$ROOT_DIR/.build/xcode-dist}"
XCODE_BUILD_LOG="${XCODE_BUILD_LOG:-/dev/null}"

APP_DIR="$DIST_DIR/${APP_NAME}.app"
CONTENTS_DIR="$APP_DIR/Contents"
MACOS_DIR="$CONTENTS_DIR/MacOS"
RESOURCES_DIR="$CONTENTS_DIR/Resources"
FRAMEWORKS_DIR="$CONTENTS_DIR/Frameworks"
LEGAL_DIR="$RESOURCES_DIR/Legal"

DEFAULT_MEETING_ECHO_ASSETS_DIR="$ROOT_DIR/.build/meeting-echo-assets"

rm -rf "$APP_DIR"
mkdir -p "$MACOS_DIR" "$RESOURCES_DIR" "$FRAMEWORKS_DIR" "$LEGAL_DIR"

if [[ "$VERSION" == "0.0.0" ]]; then
  echo "Warning: VERSION not set; building a local/dev bundle with CFBundleShortVersionString=0.0.0." >&2
  echo "Set VERSION=X.Y.Z for release builds so Sparkle and release metadata are correct." >&2
fi

build_swiftpm_helper() {
  local product="$1"
  if [[ "$SKIP_BUILD" == "1" ]]; then
    return 0
  fi

  pushd "$ROOT_DIR" >/dev/null
  if [[ "$UNIVERSAL" == "1" ]]; then
    swift build -c release --arch arm64 --arch x86_64 --product "$product"
  else
    swift build -c release --product "$product"
  fi
  popd >/dev/null
}

prepare_xcode_git_submodule_support() {
  # Xcode invokes its own Apple Git while resolving package dependencies. Some
  # Xcode installations omit git-submodule even when the shell's Git has it,
  # which otherwise fails later as the opaque "Couldn't update repository
  # submodules" package-resolution error.
  if [[ -n "${GIT_EXEC_PATH:-}" && -x "$GIT_EXEC_PATH/git-submodule" ]]; then
    return 0
  fi

  local xcode_git_exec_path
  xcode_git_exec_path="$(xcrun git --exec-path 2>/dev/null || true)"
  if [[ -n "$xcode_git_exec_path" && -x "$xcode_git_exec_path/git-submodule" ]]; then
    return 0
  fi

  local shell_git_exec_path
  shell_git_exec_path="$(env -u GIT_EXEC_PATH git --exec-path 2>/dev/null || true)"
  if [[ -n "$shell_git_exec_path" && -x "$shell_git_exec_path/git-submodule" ]]; then
    export GIT_EXEC_PATH="$shell_git_exec_path"
    echo "Using Git helper commands from $GIT_EXEC_PATH for xcodebuild package resolution."
    return 0
  fi

  echo "Error: xcodebuild's Git cannot run 'git submodule', which Swift package resolution requires." >&2
  echo "Install a complete Git/Xcode Command Line Tools setup, or export GIT_EXEC_PATH to a directory containing git-submodule." >&2
  exit 1
}

run_xcodebuild() {
  # Append stdout to XCODE_BUILD_LOG (quiet on the console, matching historical
  # behavior when it defaults to /dev/null) while duplicating stderr to both
  # the log and the console, so the configured log is complete and build
  # failures stay visible in job output either way.
  xcodebuild "$@" >>"$XCODE_BUILD_LOG" 2> >(tee -a "$XCODE_BUILD_LOG" >&2)
}

# The xcodebuild product directory that owns PackageFrameworks/ and resource
# bundles. Set by build_xcodebuild so the SwiftPM framework embedding below can
# find dynamic binaryTarget artifacts (Sparkle, transcribe.cpp).
APP_PRODUCT_DIR=""
APP_PRODUCT_DIR_X86=""

build_xcodebuild() {
  # Xcode compiles assets and generates resource accessors for a relocatable app bundle.
  if [[ "$SKIP_BUILD" == "1" ]]; then
    echo "[1/4] Reusing existing Xcode Release products (SKIP_BUILD=1)…"
  else
    prepare_xcode_git_submodule_support
  fi

  if [[ "$UNIVERSAL" == "1" ]]; then
    local dd_arm="$XCODE_DERIVED_DATA-arm64"
    local dd_x86="$XCODE_DERIVED_DATA-x86_64"

    if [[ "$SKIP_BUILD" != "1" ]]; then
      echo "[1/4] Building via xcodebuild (universal Release)…"
      run_xcodebuild build -scheme MacParakeet -configuration Release -destination "platform=OS X,arch=arm64" \
        -derivedDataPath "$dd_arm" -skipMacroValidation -showBuildTimingSummary CODE_SIGNING_ALLOWED=NO
      run_xcodebuild build -scheme MacParakeet -configuration Release -destination "platform=OS X,arch=x86_64" \
        -derivedDataPath "$dd_x86" -skipMacroValidation -showBuildTimingSummary CODE_SIGNING_ALLOWED=NO
    fi

    local bin_arm="$dd_arm/Build/Products/Release/MacParakeet"
    local bin_x86="$dd_x86/Build/Products/Release/MacParakeet"
    if [[ ! -f "$bin_arm" || ! -f "$bin_x86" ]]; then
      echo "Failed to locate xcodebuild Release binaries." >&2
      exit 1
    fi

    lipo -create "$bin_arm" "$bin_x86" -output "$MACOS_DIR/$APP_NAME"
    chmod +x "$MACOS_DIR/$APP_NAME"

    # Copy resource bundles from arm build output (they are data-only).
    local product_dir="$dd_arm/Build/Products/Release"
    APP_PRODUCT_DIR="$product_dir"
    APP_PRODUCT_DIR_X86="$dd_x86/Build/Products/Release"
    copy_resource_bundles "$product_dir"
  else
    local dd="$XCODE_DERIVED_DATA"
    if [[ "$SKIP_BUILD" != "1" ]]; then
      echo "[1/4] Building via xcodebuild (Release)…"
      # Apple Silicon is the supported shipping target; lock to arm64 to avoid ambiguous destinations.
      run_xcodebuild build -scheme MacParakeet -configuration Release -destination "platform=OS X,arch=arm64" \
        -derivedDataPath "$dd" -skipMacroValidation -showBuildTimingSummary CODE_SIGNING_ALLOWED=NO
    fi

    local product_dir="$dd/Build/Products/Release"
    local bin="$product_dir/MacParakeet"
    if [[ ! -f "$bin" ]]; then
      echo "Failed to locate xcodebuild Release binary at: $bin" >&2
      exit 1
    fi

    cp "$bin" "$MACOS_DIR/$APP_NAME"
    chmod +x "$MACOS_DIR/$APP_NAME"

    APP_PRODUCT_DIR="$product_dir"
    copy_resource_bundles "$product_dir"
  fi
}

copy_resource_bundles() {
  local product_dir="$1"
  # Copy SwiftPM-generated resource bundles alongside the executable. This is required for some dependencies.
  if [[ -d "$product_dir" ]]; then
    while IFS= read -r -d '' bundle; do
      local name
      name="$(basename "$bundle")"
      rm -rf "$RESOURCES_DIR/$name"
      cp -R "$bundle" "$RESOURCES_DIR/"
    done < <(find "$product_dir" -maxdepth 1 -type d -name '*.bundle' -print0 2>/dev/null || true)
  fi
}

swiftpm_release_bin_dir() {
  pushd "$ROOT_DIR" >/dev/null
  if [[ "$UNIVERSAL" == "1" ]]; then
    swift build -c release --arch arm64 --arch x86_64 --product "$1" --show-bin-path
  else
    swift build -c release --product "$1" --show-bin-path
  fi
  popd >/dev/null
}

copy_cli_binary() {
  build_swiftpm_helper macparakeet-cli

  local cli_bin_dir
  cli_bin_dir="$(swiftpm_release_bin_dir macparakeet-cli)"
  local cli_bin_path="$cli_bin_dir/macparakeet-cli"
  if [[ ! -f "$cli_bin_path" ]]; then
    echo "Failed to locate CLI Release binary at: $cli_bin_path" >&2
    exit 1
  fi

  cp "$cli_bin_path" "$MACOS_DIR/macparakeet-cli"
  chmod +x "$MACOS_DIR/macparakeet-cli"
  if ! otool -l "$MACOS_DIR/macparakeet-cli" 2>/dev/null | grep -q '@executable_path/../Frameworks'; then
    install_name_tool -add_rpath '@executable_path/../Frameworks' "$MACOS_DIR/macparakeet-cli"
  fi
  echo "Bundled CLI: $MACOS_DIR/macparakeet-cli"
}

build_xcodebuild

# Embed SwiftPM binaryTarget frameworks (other than Sparkle, handled below) and
# point the app at Contents/Frameworks. Without this, an app linked against a
# dynamic binary artifact launches but dyld cannot find it.
embed_swiftpm_frameworks() {
  local product_dir="${APP_PRODUCT_DIR:-}"
  [[ -n "$product_dir" && -d "$product_dir/PackageFrameworks" ]] || return 0
  local fw
  for fw in "$product_dir/PackageFrameworks"/*.framework; do
    [[ -d "$fw" ]] || continue
    local name
    name="$(basename "$fw")"
    [[ "$name" == "Sparkle.framework" ]] && continue
    rm -rf "$FRAMEWORKS_DIR/$name"
    cp -RH "$fw" "$FRAMEWORKS_DIR/"
    if [[ "$UNIVERSAL" == "1" && -d "$APP_PRODUCT_DIR_X86/PackageFrameworks/$name" ]]; then
      local bin_rel="${name%.framework}"
      lipo -create \
        "$fw/Versions/Current/$bin_rel" \
        "$APP_PRODUCT_DIR_X86/PackageFrameworks/$name/Versions/Current/$bin_rel" \
        -output "$FRAMEWORKS_DIR/$name/Versions/Current/$bin_rel"
    fi
    echo "Embedded SwiftPM framework: $name"
  done
}

embed_swiftpm_frameworks

# The app binary must load embedded frameworks from Contents/Frameworks at
# runtime; xcodebuild's absolute PackageFrameworks rpath only works in place.
APP_BINARY="$MACOS_DIR/$APP_NAME"
if ! otool -l "$APP_BINARY" 2>/dev/null | grep -q '@executable_path/../Frameworks'; then
  install_name_tool -add_rpath '@executable_path/../Frameworks' "$APP_BINARY"
fi
echo "[2/4] Assembling app bundle…"

copy_cli_binary

# Bundle FFmpeg (required at runtime for media demux/conversion).
#
# By default, downloads a statically-linked build from ffmpeg.martin-riedl.de.
# Override with FFMPEG_PATH to use your own binary.
FFMPEG_VERSION="${FFMPEG_VERSION:-release}"
ALLOW_NON_PORTABLE_FFMPEG="${ALLOW_NON_PORTABLE_FFMPEG:-0}"

download_static_ffmpeg() {
  local version_type="$1"  # "release" or "snapshot"
  local out="$2"
  local base_url="https://ffmpeg.martin-riedl.de/redirect/latest/macos/arm64/${version_type}"
  local tmp_dir
  tmp_dir="$(mktemp -d)"
  local zip_path="$tmp_dir/ffmpeg.zip"

  echo "Downloading static FFmpeg (${version_type}) from ffmpeg.martin-riedl.de…"
  curl -LsSf "${base_url}/ffmpeg.zip" -o "$zip_path"

  # Verify checksum. The redirect resolves to a versioned URL; fetch the
  # .sha256 file from the same resolved location.
  local resolved_url
  resolved_url="$(curl -LsS -o /dev/null -w "%{url_effective}" "${base_url}/ffmpeg.zip")"
  local expected_sha
  expected_sha="$(curl -LsSf "${resolved_url}.sha256" | awk '{print $1}')"
  local actual_sha
  actual_sha="$(shasum -a 256 "$zip_path" | awk '{print $1}')"

  if [[ -z "$expected_sha" || "$expected_sha" != "$actual_sha" ]]; then
    echo "Error: FFmpeg SHA256 verification failed." >&2
    echo "  Expected: $expected_sha" >&2
    echo "  Actual:   $actual_sha" >&2
    rm -rf "$tmp_dir"
    exit 1
  fi
  echo "SHA256 verified: $actual_sha"

  unzip -o -q "$zip_path" -d "$tmp_dir/extract"
  local ffmpeg_bin="$tmp_dir/extract/ffmpeg"
  if [[ ! -f "$ffmpeg_bin" ]]; then
    echo "Error: ffmpeg not found inside downloaded zip." >&2
    rm -rf "$tmp_dir"
    exit 1
  fi

  install -m 0755 "$ffmpeg_bin" "$out"
  rm -rf "$tmp_dir"
}

if [[ -n "${FFMPEG_PATH:-}" ]]; then
  # User provided a custom FFmpeg binary.
  if [[ ! -x "$FFMPEG_PATH" ]]; then
    echo "Error: FFMPEG_PATH not executable: $FFMPEG_PATH" >&2
    exit 1
  fi
  cp "$FFMPEG_PATH" "$RESOURCES_DIR/ffmpeg"
  chmod +x "$RESOURCES_DIR/ffmpeg"
  echo "Bundled FFmpeg from: $FFMPEG_PATH"
else
  # Download static FFmpeg (no Homebrew dependencies).
  download_static_ffmpeg "$FFMPEG_VERSION" "$RESOURCES_DIR/ffmpeg"
  echo "Bundled static FFmpeg ($FFMPEG_VERSION)"
fi

# Guard against accidentally bundling Homebrew-linked ffmpeg, which depends on
# external Cellar dylibs and is not portable across machines.
if [[ "$ALLOW_NON_PORTABLE_FFMPEG" != "1" ]] && command -v otool >/dev/null 2>&1; then
  NON_SYSTEM_DEPS="$(otool -L "$RESOURCES_DIR/ffmpeg" | tail -n +2 | awk '{print $1}' | grep -Ev '^/System/Library/|^/usr/lib/' | grep -Ev '^\(' || true)"
  if [[ -n "$NON_SYSTEM_DEPS" ]]; then
    echo "Error: bundled ffmpeg has non-system dylib dependencies and is not portable:" >&2
    echo "$NON_SYSTEM_DEPS" >&2
    echo "Use the default auto-download (remove FFMPEG_PATH), provide a static build, or set ALLOW_NON_PORTABLE_FFMPEG=1 to override." >&2
    exit 1
  fi
fi

# Bundle yt-dlp as a helper seed. The app/CLI copies this signed bundle copy
# into Application Support before use, so future updates never mutate the
# signed app bundle.
BUNDLE_YTDLP="${BUNDLE_YTDLP:-1}"
YTDLP_ASSET="yt-dlp_macos"
YTDLP_LATEST_BASE_URL="https://github.com/yt-dlp/yt-dlp/releases/latest/download"

download_ytdlp() {
  local out="$1"
  local tmp_dir
  tmp_dir="$(mktemp -d)"
  trap 'rm -rf "$tmp_dir"' EXIT
  local binary_path="$tmp_dir/$YTDLP_ASSET"
  local checksums_path="$tmp_dir/SHA2-256SUMS"

  echo "Downloading yt-dlp helper from GitHub releases…"
  curl -LsSf "$YTDLP_LATEST_BASE_URL/$YTDLP_ASSET" -o "$binary_path"
  curl -LsSf "$YTDLP_LATEST_BASE_URL/SHA2-256SUMS" -o "$checksums_path"

  local expected_sha
  expected_sha="$(awk -v target="$YTDLP_ASSET" '$2 == target {print $1}' "$checksums_path" | head -n 1)"
  local actual_sha
  actual_sha="$(shasum -a 256 "$binary_path" | awk '{print $1}')"

  if [[ -z "$expected_sha" || "$expected_sha" != "$actual_sha" ]]; then
    echo "Error: yt-dlp SHA256 verification failed." >&2
    echo "  Expected: $expected_sha" >&2
    echo "  Actual:   $actual_sha" >&2
    exit 1
  fi
  echo "SHA256 verified: $actual_sha"

  install -m 0755 "$binary_path" "$out"
  rm -rf "$tmp_dir"
  trap - EXIT
}

if [[ "$BUNDLE_YTDLP" == "1" ]]; then
  if [[ -n "${YTDLP_PATH:-}" ]]; then
    if [[ ! -x "$YTDLP_PATH" ]]; then
      echo "Error: YTDLP_PATH not executable: $YTDLP_PATH" >&2
      exit 1
    fi
    cp "$YTDLP_PATH" "$RESOURCES_DIR/yt-dlp"
    chmod +x "$RESOURCES_DIR/yt-dlp"
    echo "Bundled yt-dlp from: $YTDLP_PATH"
  else
    download_ytdlp "$RESOURCES_DIR/yt-dlp"
    echo "Bundled yt-dlp helper seed"
  fi
else
  echo "Skipping yt-dlp bundling (BUNDLE_YTDLP=0)"
fi

# Optionally bundle `node` for yt-dlp JavaScript runtime support.
#
# We always download official Node builds here. Homebrew-installed `node`
# links to external dylibs and is not reliably portable inside app bundles.
#
# For universal builds, bundle both arch binaries as `node-arm64` and `node-x86_64`.
BUNDLE_NODE="${BUNDLE_NODE:-1}"
NODE_VERSION="${NODE_VERSION:-24.13.1}"
if [[ "$BUNDLE_NODE" == "1" ]]; then
  echo "Bundling Node.js ${NODE_VERSION}…"
  TMP_NODE="$(mktemp -d)"

  download_node() {
    local asset="$1"
    local out="$2"
    local tarball="$TMP_NODE/$asset"
    local extract_dir="$TMP_NODE/extract"
    local shasums="$TMP_NODE/SHASUMS256.txt"
    curl -LsSf "https://nodejs.org/dist/v${NODE_VERSION}/${asset}" -o "$tarball"
    if [[ ! -f "$shasums" ]]; then
      curl -LsSf "https://nodejs.org/dist/v${NODE_VERSION}/SHASUMS256.txt" -o "$shasums"
    fi
    local expected_sha
    expected_sha="$(awk -v target="$asset" '$2 == target {print $1}' "$shasums" | head -n 1)"
    local actual_sha
    actual_sha="$(shasum -a 256 "$tarball" | awk '{print $1}')"
    if [[ -z "$expected_sha" || "$expected_sha" != "$actual_sha" ]]; then
      echo "Node SHA256 verification failed for $asset" >&2
      exit 1
    fi
    rm -rf "$extract_dir"
    mkdir -p "$extract_dir"
    tar -xzf "$tarball" -C "$extract_dir"
    local node_bin
    node_bin="$(find "$extract_dir" -maxdepth 3 -type f -path '*/bin/node' | head -n 1)"
    if [[ -z "${node_bin:-}" || ! -f "$node_bin" ]]; then
      echo "Failed to locate node binary inside ${asset}" >&2
      exit 1
    fi
    install -m 0755 "$node_bin" "$out"
    mkdir -p "$RESOURCES_DIR/Legal/Node"
    tar -xOzf "$tarball" "${asset%.tar.gz}/LICENSE" > "$RESOURCES_DIR/Legal/Node/LICENSE"
  }

  if [[ "$UNIVERSAL" == "1" ]]; then
    download_node "node-v${NODE_VERSION}-darwin-arm64.tar.gz" "$RESOURCES_DIR/node-arm64"
    download_node "node-v${NODE_VERSION}-darwin-x64.tar.gz" "$RESOURCES_DIR/node-x86_64"
  else
    ARCH="$(uname -m)"
    if [[ "$ARCH" == "arm64" ]]; then
      NODE_ASSET="node-v${NODE_VERSION}-darwin-arm64.tar.gz"
    else
      NODE_ASSET="node-v${NODE_VERSION}-darwin-x64.tar.gz"
    fi
    download_node "$NODE_ASSET" "$RESOURCES_DIR/node"
  fi

  rm -rf "$TMP_NODE"
else
  echo "Skipping Node bundling (BUNDLE_NODE=0)"
fi

# The private Pi helper is bundled JavaScript; npm is needed only on the build host.
"$ROOT_DIR/scripts/build_ask_helper.sh" "$RESOURCES_DIR/AskAgentHelper"

bundle_meeting_echo_assets() {
  local should_bundle="${BUNDLE_MEETING_ECHO_ASSETS:-}"
  if [[ -z "$should_bundle" ]]; then
    if [[ "${REQUIRE_MEETING_ECHO_ASSETS:-0}" == "1" ||
          -n "${MACPARAKEET_MEETING_ECHO_LIBRARY:-}" ||
          -n "${MACPARAKEET_MEETING_ECHO_MODEL:-}" ]]; then
      should_bundle="1"
    else
      should_bundle="0"
    fi
  fi

  if [[ "$should_bundle" != "1" ]]; then
    if [[ "${REQUIRE_MEETING_ECHO_ASSETS:-0}" == "1" ]]; then
      echo "Error: REQUIRE_MEETING_ECHO_ASSETS=1 but BUNDLE_MEETING_ECHO_ASSETS=0." >&2
      exit 1
    fi
    echo "Skipping meeting echo-suppression assets (BUNDLE_MEETING_ECHO_ASSETS=0)"
    return 0
  fi

  local library_src="${MACPARAKEET_MEETING_ECHO_LIBRARY:-}"
  local model_src="${MACPARAKEET_MEETING_ECHO_MODEL:-}"
  local model_name="${MACPARAKEET_MEETING_ECHO_MODEL_NAME:-}"
  local expected_model_sha="${MACPARAKEET_MEETING_ECHO_MODEL_SHA256:-}"
  local dependent_dylib_dir="${MACPARAKEET_MEETING_ECHO_DYLIB_DIR:-}"

  if [[ -z "$library_src" && -z "$model_src" ]]; then
    if [[ "${MACPARAKEET_MEETING_ECHO_AUTO_PREPARE:-1}" != "1" ]]; then
      echo "Error: meeting echo asset paths are unset and MACPARAKEET_MEETING_ECHO_AUTO_PREPARE=0." >&2
      exit 1
    fi

    local prepared_assets_dir="${MACPARAKEET_MEETING_ECHO_ASSETS_DIR:-$DEFAULT_MEETING_ECHO_ASSETS_DIR}"
    local prepared_model_name="${model_name:-$DEFAULT_MEETING_ECHO_MODEL_NAME}"
    local prepared_model_sha="$expected_model_sha"
    if [[ "$prepared_model_name" == "$DEFAULT_MEETING_ECHO_MODEL_NAME" ]]; then
      prepared_model_sha="${prepared_model_sha:-$DEFAULT_MEETING_ECHO_MODEL_SHA256}"
    elif [[ -z "$prepared_model_sha" ]]; then
      echo "Error: custom auto-prepared meeting echo models require MACPARAKEET_MEETING_ECHO_MODEL_SHA256." >&2
      exit 1
    fi
    echo "Preparing bundled meeting echo assets in $prepared_assets_dir"
    MACPARAKEET_MEETING_ECHO_ASSETS_DIR="$prepared_assets_dir" \
      MACPARAKEET_MEETING_ECHO_MODEL_NAME="$prepared_model_name" \
      MACPARAKEET_MEETING_ECHO_MODEL_SHA256="$prepared_model_sha" \
      MACPARAKEET_MEETING_ECHO_UNIVERSAL="${MACPARAKEET_MEETING_ECHO_UNIVERSAL:-$UNIVERSAL}" \
      MACPARAKEET_MEETING_ECHO_APP_MIN_MACOS_VERSION="$MIN_MACOS_VERSION" \
      "$ROOT_DIR/scripts/dist/prepare_meeting_echo_assets.sh"

    library_src="$prepared_assets_dir/lib/liblocalvqe.dylib"
    model_src="$prepared_assets_dir/model/$prepared_model_name"
    model_name="$prepared_model_name"
    expected_model_sha="$prepared_model_sha"
    dependent_dylib_dir="${dependent_dylib_dir:-$prepared_assets_dir/lib}"
  elif [[ -z "$library_src" || -z "$model_src" ]]; then
    echo "Error: MACPARAKEET_MEETING_ECHO_LIBRARY and MACPARAKEET_MEETING_ECHO_MODEL must be set together." >&2
    exit 1
  fi

  if [[ -z "$library_src" || ! -f "$library_src" ]]; then
    echo "Error: MACPARAKEET_MEETING_ECHO_LIBRARY must point to a dylib when bundling echo assets." >&2
    exit 1
  fi
  if [[ -z "$model_src" || ! -f "$model_src" ]]; then
    echo "Error: MACPARAKEET_MEETING_ECHO_MODEL must point to a GGUF model when bundling echo assets." >&2
    exit 1
  fi

  model_name="${model_name:-$(basename "$model_src")}"
  local model_name_lc
  model_name_lc="$(printf '%s' "$model_name" | tr '[:upper:]' '[:lower:]')"
  if [[ -z "$model_name" || "$model_name" == */* || "$model_name_lc" != *.gguf ]]; then
    echo "Error: MACPARAKEET_MEETING_ECHO_MODEL_NAME must be a GGUF filename, not a path." >&2
    exit 1
  fi
  if [[ -z "$expected_model_sha" && "$model_name" == "$DEFAULT_MEETING_ECHO_MODEL_NAME" ]]; then
    expected_model_sha="$DEFAULT_MEETING_ECHO_MODEL_SHA256"
  fi
  if [[ "${REQUIRE_MEETING_ECHO_ASSETS:-0}" == "1" && -z "$expected_model_sha" ]]; then
    echo "Error: REQUIRE_MEETING_ECHO_ASSETS=1 requires MACPARAKEET_MEETING_ECHO_MODEL_SHA256." >&2
    exit 1
  fi

  if [[ -n "$expected_model_sha" ]]; then
    local actual_sha
    local expected_sha_lc
    actual_sha="$(shasum -a 256 "$model_src" | awk '{print $1}')"
    expected_sha_lc="$(printf '%s' "$expected_model_sha" | tr -d '[:space:]' | tr '[:upper:]' '[:lower:]')"
    if [[ "$actual_sha" != "$expected_sha_lc" ]]; then
      echo "Error: meeting echo model SHA256 verification failed." >&2
      echo "  Expected: $expected_model_sha" >&2
      echo "  Actual:   $actual_sha" >&2
      exit 1
    fi
    echo "Meeting echo model SHA256 verified: $actual_sha"
  fi

  if [[ -n "$dependent_dylib_dir" ]]; then
    if [[ ! -d "$dependent_dylib_dir" ]]; then
      echo "Error: MACPARAKEET_MEETING_ECHO_DYLIB_DIR is not a directory: $dependent_dylib_dir" >&2
      exit 1
    fi
    while IFS= read -r -d '' dylib; do
      install -m 0755 "$dylib" "$FRAMEWORKS_DIR/$(basename "$dylib")"
    done < <(find "$dependent_dylib_dir" -maxdepth 1 -type f -name '*.dylib' -print0)
  fi

  install -m 0755 "$library_src" "$FRAMEWORKS_DIR/liblocalvqe.dylib"
  if command -v install_name_tool >/dev/null 2>&1; then
    install_name_tool -id "@rpath/liblocalvqe.dylib" "$FRAMEWORKS_DIR/liblocalvqe.dylib"
  else
    echo "Warning: install_name_tool is not available; leaving meeting echo runtime install name unchanged." >&2
  fi
  mkdir -p "$RESOURCES_DIR/MeetingEchoSuppression"
  install -m 0644 "$model_src" "$RESOURCES_DIR/MeetingEchoSuppression/$model_name"
  echo "Bundled meeting echo runtime: $FRAMEWORKS_DIR/liblocalvqe.dylib"
  echo "Bundled meeting echo model: $RESOURCES_DIR/MeetingEchoSuppression/$model_name"

  # Info.plist (and its LSMinimumSystemVersion) is not written until later in
  # this script, so pass the app minimum explicitly rather than letting the
  # verifier fall back to reading a not-yet-existing plist.
  MACPARAKEET_MEETING_ECHO_MODEL_NAME="$model_name" \
    MACPARAKEET_MEETING_ECHO_MODEL_SHA256="$expected_model_sha" \
    MACPARAKEET_MEETING_ECHO_MIN_MACOS_VERSION="$MIN_MACOS_VERSION" \
    "$ROOT_DIR/scripts/dist/verify_meeting_echo_assets.sh" "$APP_DIR"
}

bundle_meeting_echo_assets

# Embed Sparkle.framework for auto-updates.
#
# Sparkle is linked via @rpath and must live in Contents/Frameworks/.
# Xcode produces the framework in its derived-data product directory.
echo "Embedding Sparkle.framework…"
SPARKLE_PRODUCTS="$XCODE_DERIVED_DATA"
if [[ "$UNIVERSAL" == "1" ]]; then
  SPARKLE_PRODUCTS="$XCODE_DERIVED_DATA-arm64"
fi
SPARKLE_FW="$SPARKLE_PRODUCTS/Build/Products/Release/PackageFrameworks/Sparkle.framework"
if [[ ! -d "$SPARKLE_FW" ]]; then
  SPARKLE_FW="$(find "$SPARKLE_PRODUCTS" -type d -name "Sparkle.framework" -path "*/Release/*" 2>/dev/null | head -n 1)"
fi

if [[ -z "$SPARKLE_FW" || ! -d "$SPARKLE_FW" ]]; then
  # Last resort: use the xcframework artifact directly
  SPARKLE_FW="$ROOT_DIR/.build/artifacts/sparkle/Sparkle/Sparkle.xcframework/macos-arm64_x86_64/Sparkle.framework"
fi

if [[ -d "$SPARKLE_FW" ]]; then
  rm -rf "$FRAMEWORKS_DIR/Sparkle.framework"
  # Follow Xcode's product symlink while preserving relative links inside the framework.
  cp -RH "$SPARKLE_FW" "$FRAMEWORKS_DIR/"
  echo "Embedded Sparkle.framework from: $SPARKLE_FW"

  # Ensure the binary's rpath includes Contents/Frameworks/ (standard macOS location).
  # xcodebuild may set @executable_path/../lib instead.
  BINARY="$MACOS_DIR/$APP_NAME"
  if ! otool -l "$BINARY" | grep -q '@executable_path/../Frameworks'; then
    echo "Adding @executable_path/../Frameworks to rpath…"
    install_name_tool -add_rpath @executable_path/../Frameworks "$BINARY"
  fi
else
  echo "Error: Sparkle.framework not found — app will crash at launch without it." >&2
  echo "Searched:" >&2
  echo "  $XCODE_DERIVED_DATA/Build/Products/Release/PackageFrameworks/Sparkle.framework" >&2
  echo "  $XCODE_DERIVED_DATA (find)" >&2
  echo "  $ROOT_DIR/.build (find)" >&2
  echo "  $ROOT_DIR/.build/artifacts/sparkle/Sparkle/Sparkle.xcframework/macos-arm64_x86_64/Sparkle.framework" >&2
  exit 1
fi

# Copy app icon into Resources.
ICON_SRC="$ROOT_DIR/Assets/AppIcon.icns"
if [[ -f "$ICON_SRC" ]]; then
  cp "$ICON_SRC" "$RESOURCES_DIR/AppIcon.icns"
  echo "Bundled AppIcon.icns"
else
  echo "Error: Assets/AppIcon.icns not found. Cannot build production app without icon." >&2
  exit 1
fi

# Ship license/notice material with the app bundle so downloaded artifacts carry
# the GPL and third-party notices for bundled/downloaded helper binaries.
if [[ -f "$ROOT_DIR/LICENSE" ]]; then
  cp "$ROOT_DIR/LICENSE" "$LEGAL_DIR/LICENSE"
fi
if [[ -f "$ROOT_DIR/THIRD_PARTY_LICENSES.md" ]]; then
  cp "$ROOT_DIR/THIRD_PARTY_LICENSES.md" "$LEGAL_DIR/THIRD_PARTY_LICENSES.md"
fi
cp "$ROOT_DIR/Sources/MacParakeet/Resources/Legal/MarkdownDependencies.txt" "$LEGAL_DIR/MarkdownDependencies.txt"
cp "$ROOT_DIR/Sources/MacParakeet/Resources/Legal/NemotronDiarization.txt" "$LEGAL_DIR/NemotronDiarization.txt"
cp "$ROOT_DIR/Sources/MacParakeet/Resources/Legal/TranscribeCpp.txt" "$LEGAL_DIR/TranscribeCpp.txt"
echo "Bundled legal notices: $LEGAL_DIR"

echo "[3/4] Writing Info.plist…"
INFO_PLIST="$CONTENTS_DIR/Info.plist"
# Sparkle auto-update trust anchor (issue #564, finding S-3). The public EdDSA
# key MUST ship non-empty in Info.plist or Sparkle 2.x cannot verify update
# signatures, and the feed MUST be HTTPS so the appcast itself can't be
# tampered with in transit. SU_PUBLIC_ED_KEY / SU_FEED_URL are the values
# written into the plist below; the release gate after the write reads them
# back from the artifact and refuses to ship if they drift or go missing.
SU_PUBLIC_ED_KEY="2aqRU0Agz+xxZwt0kLybmKz/SAvZUsyn+z9fU0I6ynY="
SU_FEED_URL="https://macparakeet.com/appcast.xml"
# Expected key the gate asserts the written plist actually carries. Deliberately
# a second, independent copy: verifying the artifact against the same variable
# used to write it would pass even if that variable were edited to a wrong
# value, so the trust anchor is pinned in two places. A real key rotation must
# update BOTH — the build fails until they agree, which is the intended
# confirmation step.
EXPECTED_SU_PUBLIC_ED_KEY="2aqRU0Agz+xxZwt0kLybmKz/SAvZUsyn+z9fU0I6ynY="
CHECKOUT_URL="${MACPARAKEET_CHECKOUT_URL:-}"
LS_VARIANT_ID="${MACPARAKEET_LS_VARIANT_ID:-}"
LICENSING_PLIST=""
if [[ -n "$CHECKOUT_URL" ]]; then
  LICENSING_PLIST+="  <key>MacParakeetCheckoutURL</key>\n"
  LICENSING_PLIST+="  <string>${CHECKOUT_URL}</string>\n"
fi
if [[ -n "$LS_VARIANT_ID" && "$LS_VARIANT_ID" =~ ^[0-9]+$ ]]; then
  LICENSING_PLIST+="  <key>MacParakeetLemonSqueezyVariantID</key>\n"
  LICENSING_PLIST+="  <integer>${LS_VARIANT_ID}</integer>\n"
fi
cat >"$INFO_PLIST" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleDevelopmentRegion</key>
  <string>en</string>
  <key>CFBundleDisplayName</key>
  <string>${APP_NAME}</string>
  <key>CFBundleExecutable</key>
  <string>${APP_NAME}</string>
  <key>CFBundleIconFile</key>
  <string>AppIcon</string>
  <key>CFBundleIdentifier</key>
  <string>${BUNDLE_ID}</string>
  <key>CFBundleInfoDictionaryVersion</key>
  <string>6.0</string>
  <key>CFBundleName</key>
  <string>${APP_NAME}</string>
  <key>CFBundleURLTypes</key>
  <array>
    <dict>
      <key>CFBundleURLName</key><string>com.macparakeet.meeting</string>
      <key>CFBundleTypeRole</key><string>Editor</string>
      <key>CFBundleURLSchemes</key><array><string>macparakeet</string></array>
    </dict>
  </array>
  <key>CFBundlePackageType</key>
  <string>APPL</string>
  <key>CFBundleShortVersionString</key>
  <string>${VERSION}</string>
  <key>CFBundleVersion</key>
  <string>${BUILD_NUMBER}</string>
  <key>MacParakeetBuildDateUTC</key>
  <string>${BUILD_DATE_UTC}</string>
  <key>MacParakeetBuildSource</key>
  <string>${BUILD_SOURCE}</string>
  <key>MacParakeetGitCommit</key>
  <string>${BUILD_GIT_COMMIT}</string>
  <key>LSMinimumSystemVersion</key>
  <string>${MIN_MACOS_VERSION}</string>
  <key>LSUIElement</key>
  <true/>
  <key>NSAppTransportSecurity</key>
  <dict>
    <key>NSAllowsLocalNetworking</key>
    <true/>
    <!-- Settings lets an opted-in user point an OpenAI-compatible provider at
         plain http on private IPv4/IPv6, link-local, .local, and CGNAT
         100.64.0.0/10 (Tailscale) hosts. ATS already exempts the first four
         but blocks cleartext to 100.64.0.0/10, and NSAllowsLocalNetworking
         does not lift that. This exception matches the validator's allowlist
         exactly; public hosts and addresses stay blocked. Issue #922. -->
    <key>NSExceptionDomains</key>
    <dict>
      <key>100.64.0.0/10</key>
      <dict>
        <key>NSExceptionAllowsInsecureHTTPLoads</key>
        <true/>
      </dict>
    </dict>
  </dict>
  <key>NSMicrophoneUsageDescription</key>
  <string>MacParakeet needs microphone access for dictation.</string>
  <key>NSAudioCaptureUsageDescription</key>
  <string>MacParakeet needs system audio recording access for meeting recording.</string>
  <key>NSCalendarsFullAccessUsageDescription</key>
  <string>MacParakeet reads your calendar so it can remind you before a meeting starts and (optionally) begin recording for you. Events stay on your Mac.</string>
  <key>SUFeedURL</key>
  <string>${SU_FEED_URL}</string>
  <key>SUEnableAutomaticChecks</key>
  <true/>
  <key>SUPublicEDKey</key>
  <string>${SU_PUBLIC_ED_KEY}</string>
$(printf "%b" "$LICENSING_PLIST")
</dict>
</plist>
EOF

# Release gate: prove the Sparkle auto-update trust anchor actually shipped
# (issue #564, finding S-3). A missing or empty SUPublicEDKey would let Sparkle
# accept an unsigned update, and a non-HTTPS feed would let the appcast itself
# be MITM'd — both are silent failures the user only discovers when a malicious
# update lands. Read the values back from the written plist (not the variables)
# so a malformed plist or a future heredoc refactor that drops the keys fails
# the build loudly instead of shipping a defenseless updater.
echo "Verifying Sparkle update-signature trust anchor…"
WRITTEN_ED_KEY="$(/usr/libexec/PlistBuddy -c 'Print :SUPublicEDKey' "$INFO_PLIST" 2>/dev/null || true)"
WRITTEN_FEED_URL="$(/usr/libexec/PlistBuddy -c 'Print :SUFeedURL' "$INFO_PLIST" 2>/dev/null || true)"
if [[ -z "$WRITTEN_ED_KEY" ]]; then
  echo "FATAL: SUPublicEDKey is missing or empty in $INFO_PLIST — Sparkle could not verify update signatures. Refusing to ship." >&2
  exit 1
fi
if [[ "$WRITTEN_ED_KEY" != "$EXPECTED_SU_PUBLIC_ED_KEY" ]]; then
  echo "FATAL: SUPublicEDKey in $INFO_PLIST does not match the expected release key. Refusing to ship." >&2
  exit 1
fi
if [[ -z "$WRITTEN_FEED_URL" ]]; then
  echo "FATAL: SUFeedURL is missing or empty in $INFO_PLIST — Sparkle has no appcast to check. Refusing to ship." >&2
  exit 1
fi
if [[ "$WRITTEN_FEED_URL" != https://* ]]; then
  echo "FATAL: SUFeedURL is not HTTPS ('$WRITTEN_FEED_URL') — the appcast could be MITM'd. Refusing to ship." >&2
  exit 1
fi
echo "Sparkle trust anchor OK: SUPublicEDKey present and matches, feed is HTTPS."

# Archive dSYM for crash symbolication.
#
# Every release build produces a dSYM with a unique UUID that matches the shipped
# binary. Without the matching dSYM, crash report addresses (from CrashReporter)
# cannot be mapped back to function names and line numbers. The dSYM is overwritten
# on every build, so we archive it into dist/ alongside the .app.
#
# Usage:  atos -o dist/MacParakeet.dSYM -arch arm64 -l <slide> <address>
echo "Archiving dSYM for crash symbolication…"
DSYM_ARCHIVED=0
if [[ "$UNIVERSAL" == "1" ]]; then
  DSYM_SRC="$XCODE_DERIVED_DATA-arm64/Build/Products/Release/MacParakeet.dSYM"
else
  DSYM_SRC="$XCODE_DERIVED_DATA/Build/Products/Release/MacParakeet.dSYM"
fi

if [[ -d "$DSYM_SRC" ]]; then
  rm -rf "$DIST_DIR/MacParakeet.dSYM"
  cp -R "$DSYM_SRC" "$DIST_DIR/MacParakeet.dSYM"
  DSYM_UUID="$(dwarfdump --uuid "$DIST_DIR/MacParakeet.dSYM" 2>/dev/null | awk '{print $2}' | paste -sd, -)"
  echo "Archived dSYM: $DIST_DIR/MacParakeet.dSYM (UUID: ${DSYM_UUID:-unknown})"
  DSYM_ARCHIVED=1
else
  echo "Warning: dSYM not found at $DSYM_SRC — crash reports from this build cannot be symbolicated." >&2
fi

echo "[4/4] Done: $APP_DIR"
echo "Metadata: version=$VERSION build=$BUILD_NUMBER commit=$BUILD_GIT_COMMIT built=$BUILD_DATE_UTC source=$BUILD_SOURCE"
if [[ "$DSYM_ARCHIVED" == "1" ]]; then
  echo "dSYM: $DIST_DIR/MacParakeet.dSYM (UUID: ${DSYM_UUID:-unknown})"
fi
