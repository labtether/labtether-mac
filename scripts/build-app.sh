#!/usr/bin/env bash
set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd)"
AGENT_REPO="${LABTETHER_AGENT_REPO:-$(cd "${REPO_ROOT}/.." && pwd)/labtether-agent}"
CONFIGURATION="release"
OUTPUT_DIR="${REPO_ROOT}/build"
ADHOC_SIGN=true
ARCHS=()
EDITION="developer-id"
STORE_DIR="${REPO_ROOT}/packaging/app-store"

usage() {
  cat <<'USAGE'
Usage: scripts/build-app.sh [options]

Build a real LabTether Agent.app containing the Swift menu-bar host, its
SwiftPM resources, and the child agent from the sibling labtether-agent repo.

The Developer ID edition (default) bundles the Go agent in Contents/Resources.
The Mac App Store edition (--edition store) is compiled with LABTETHER_STORE,
bundles the Rust agent's monitoring edition in Contents/MacOS, and is signed
ad hoc with the App Sandbox entitlements in packaging/app-store/.

Options:
  --edition developer-id|store   Which edition to build (default: developer-id)
  --configuration debug|release  Swift build configuration (default: release)
  --arch arm64|x86_64            Target one architecture; may be repeated
  --universal                    Build arm64 + x86_64 universal app
  --output-dir PATH              Parent directory for LabTether Agent.app
  --no-sign                      Skip local ad-hoc signing
  -h, --help                     Show this help

Environment:
  LABTETHER_AGENT_REPO           Path to the labtether-agent checkout
  LABTETHER_AGENT_VERSION        Version embedded in the Go child
  LABTETHER_APP_VERSION          CFBundleShortVersionString override
  LABTETHER_APP_BUILD_NUMBER     CFBundleVersion override
  LABTETHER_SWIFT_SCRATCH_PATH   External SwiftPM scratch directory
  LABTETHER_APP_BUNDLE_ID        Store edition only: CFBundleIdentifier override
  LABTETHER_APP_DISPLAY_NAME     Store edition only: app name override (QA copies)
USAGE
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --configuration)
      CONFIGURATION="${2:?--configuration requires a value}"
      shift 2
      ;;
    --edition)
      EDITION="${2:?--edition requires a value}"
      shift 2
      ;;
    --arch)
      ARCHS+=("${2:?--arch requires a value}")
      shift 2
      ;;
    --universal)
      ARCHS=(arm64 x86_64)
      shift
      ;;
    --output-dir)
      OUTPUT_DIR="${2:?--output-dir requires a value}"
      shift 2
      ;;
    --no-sign)
      ADHOC_SIGN=false
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    *)
      echo "unknown option: $1" >&2
      usage >&2
      exit 2
      ;;
  esac
done

case "${CONFIGURATION}" in
  debug|release) ;;
  *)
    echo "configuration must be debug or release" >&2
    exit 2
    ;;
esac
case "${EDITION}" in
  developer-id) CHILD_TOOL=go ;;
  store) CHILD_TOOL=cargo ;;
  *)
    echo "edition must be developer-id or store" >&2
    exit 2
    ;;
esac
if [[ "${EDITION}" != store && -n "${LABTETHER_APP_BUNDLE_ID:-}${LABTETHER_APP_DISPLAY_NAME:-}" ]]; then
  echo "LABTETHER_APP_BUNDLE_ID and LABTETHER_APP_DISPLAY_NAME apply to --edition store only" >&2
  exit 2
fi

if [[ ${#ARCHS[@]} -eq 0 ]]; then
  case "$(uname -m)" in
    arm64|x86_64) ARCHS=("$(uname -m)") ;;
    *)
      echo "unsupported host architecture: $(uname -m)" >&2
      exit 1
      ;;
  esac
fi

for arch in "${ARCHS[@]}"; do
  case "${arch}" in
    arm64|x86_64) ;;
    *)
      echo "unsupported architecture: ${arch}" >&2
      exit 2
      ;;
  esac
done

for command_name in "${CHILD_TOOL}" swift plutil ditto codesign; do
  command -v "${command_name}" >/dev/null 2>&1 || {
    echo "missing required command: ${command_name}" >&2
    exit 1
  }
done
if [[ ${#ARCHS[@]} -gt 1 ]]; then
  command -v lipo >/dev/null 2>&1 || {
    echo "missing required command: lipo" >&2
    exit 1
  }
fi

if [[ ! -f "${AGENT_REPO}/go.mod" || ! -d "${AGENT_REPO}/cmd/labtether-agent" ]]; then
  echo "labtether-agent checkout not found at ${AGENT_REPO}" >&2
  exit 1
fi
if [[ "${EDITION}" == store && ! -f "${AGENT_REPO}/rust/Cargo.lock" ]]; then
  echo "Rust agent not found at ${AGENT_REPO}/rust" >&2
  exit 1
fi

mkdir -p "${OUTPUT_DIR}"
OUTPUT_DIR="$(cd "${OUTPUT_DIR}" && pwd)"
APP_PATH="${OUTPUT_DIR}/LabTether Agent.app"
TEMP_DIR="${OUTPUT_DIR}/.labtether-app-build"
rm -rf "${APP_PATH}" "${TEMP_DIR}"
mkdir -p "${TEMP_DIR}" "${APP_PATH}/Contents/MacOS" "${APP_PATH}/Contents/Resources"

CHILD_PIDS=()
cleanup() {
  local pid
  for pid in ${CHILD_PIDS[@]+"${CHILD_PIDS[@]}"}; do
    if kill -0 "${pid}" >/dev/null 2>&1; then
      kill "${pid}" >/dev/null 2>&1 || true
      wait "${pid}" >/dev/null 2>&1 || true
    fi
  done
  rm -rf "${TEMP_DIR}"
}
trap cleanup EXIT

resolve_agent_version() {
  local exact_tag
  exact_tag="$(
    git -C "${AGENT_REPO}" tag \
      --points-at HEAD \
      --list 'v[0-9]*' \
      --sort=-version:refname 2>/dev/null |
      sed -n '1p'
  )"

  if [[ -n "${exact_tag}" ]]; then
    if [[ -n "$(git -C "${AGENT_REPO}" status --porcelain --untracked-files=normal 2>/dev/null)" ]]; then
      printf '%s-dirty\n' "${exact_tag}"
    else
      printf '%s\n' "${exact_tag}"
    fi
    return
  fi

  git -C "${AGENT_REPO}" describe --tags --always --dirty 2>/dev/null || printf 'dev\n'
}

AGENT_VERSION="${LABTETHER_AGENT_VERSION:-$(resolve_agent_version)}"
APP_VERSION="${LABTETHER_APP_VERSION:-$(plutil -extract CFBundleShortVersionString raw "${REPO_ROOT}/Sources/LabTetherAgent/Resources/Info.plist")}"
APP_BUILD_NUMBER="${LABTETHER_APP_BUILD_NUMBER:-$(plutil -extract CFBundleVersion raw "${REPO_ROOT}/Sources/LabTetherAgent/Resources/Info.plist")}"

SWIFT_ARGS=(build -c "${CONFIGURATION}")
if [[ "${EDITION}" == store ]]; then
  SWIFT_ARGS+=(-Xswiftc -DLABTETHER_STORE)
fi
if [[ -n "${LABTETHER_SWIFT_SCRATCH_PATH:-}" ]]; then
  if [[ "${LABTETHER_SWIFT_SCRATCH_PATH}" != /* \
    || ! -d "${LABTETHER_SWIFT_SCRATCH_PATH}" \
    || -L "${LABTETHER_SWIFT_SCRATCH_PATH}" ]]; then
    echo "LABTETHER_SWIFT_SCRATCH_PATH must be an existing absolute, non-symlink directory" >&2
    exit 2
  fi
  SWIFT_ARGS+=(--scratch-path "${LABTETHER_SWIFT_SCRATCH_PATH}")
fi
for arch in "${ARCHS[@]}"; do
  SWIFT_ARGS+=(--arch "${arch}")
done
CHILD_BINARIES=()
if [[ "${EDITION}" == developer-id ]]; then
  # Build the Go child architectures alongside the Swift host compile; keep
  # GOMAXPROCS bounded so parallel builds do not starve Swift or spike RAM.
  go_procs=2
  if [[ ${#ARCHS[@]} -gt 1 ]]; then
    go_procs=1
  fi
  for arch in "${ARCHS[@]}"; do
    output="${TEMP_DIR}/labtether-agent-${arch}"
    go_arch="${arch}"
    if [[ "${arch}" == "x86_64" ]]; then
      go_arch="amd64"
    fi
    (
      cd "${AGENT_REPO}"
      GOMAXPROCS="${go_procs}" CGO_ENABLED=0 GOOS=darwin GOARCH="${go_arch}" \
        go build -trimpath \
        -ldflags="-s -w -X main.version=${AGENT_VERSION}" \
        -o "${output}" ./cmd/labtether-agent
    ) >"${TEMP_DIR}/child-${arch}.log" 2>&1 &
    CHILD_PIDS+=("$!")
    CHILD_BINARIES+=("${output}")
  done
elif [[ "${EDITION}" == store ]]; then
  # Build the Rust monitoring agent alongside the Swift host compile; keep
  # CARGO_BUILD_JOBS bounded so parallel builds do not starve Swift or spike RAM.
  cargo_jobs="${CARGO_BUILD_JOBS:-2}"
  (
    cd "${AGENT_REPO}/rust"
    for arch in "${ARCHS[@]}"; do
      # The Rust agent's macOS build is the monitoring edition: it starts no
      # program and offers no actions. Release profile: stripped, no debug info.
      rust_target="${arch/arm64/aarch64}-apple-darwin"
      CARGO_BUILD_JOBS="${cargo_jobs}" LABTETHER_AGENT_VERSION="${AGENT_VERSION}" \
        cargo build --locked --release -p labtether-agent-rs --target "${rust_target}"
    done
  ) >"${TEMP_DIR}/child-rust.log" 2>&1 &
  CHILD_PIDS+=("$!")
fi

(cd "${REPO_ROOT}" && swift "${SWIFT_ARGS[@]}")
SWIFT_BIN_DIR="$(cd "${REPO_ROOT}" && swift "${SWIFT_ARGS[@]}" --show-bin-path)"
SWIFT_HOST="${SWIFT_BIN_DIR}/LabTetherAgent"
RESOURCE_BUNDLE="${SWIFT_BIN_DIR}/LabTetherAgent_LabTetherAgent.bundle"

if [[ "${EDITION}" == developer-id ]]; then
  child_failed=false
  for i in "${!ARCHS[@]}"; do
    arch="${ARCHS[$i]}"
    pid="${CHILD_PIDS[$i]}"
    log="${TEMP_DIR}/child-${arch}.log"
    if ! wait "${pid}"; then
      child_failed=true
      cat "${log}" >&2 || true
    fi
  done
  CHILD_PIDS=()
  if [[ "${child_failed}" == "true" ]]; then
    echo "bundled Go agent build failed" >&2
    exit 1
  fi
elif [[ "${EDITION}" == store ]]; then
  if ! wait "${CHILD_PIDS[0]}"; then
    cat "${TEMP_DIR}/child-rust.log" >&2 || true
    CHILD_PIDS=()
    echo "bundled Rust agent build failed" >&2
    exit 1
  fi
  CHILD_PIDS=()
fi

if [[ ! -x "${SWIFT_HOST}" ]]; then
  echo "Swift host binary missing: ${SWIFT_HOST}" >&2
  exit 1
fi
if [[ ! -d "${RESOURCE_BUNDLE}" ]]; then
  echo "Swift resource bundle missing: ${RESOURCE_BUNDLE}" >&2
  exit 1
fi

if [[ "${EDITION}" == store ]]; then
  for arch in "${ARCHS[@]}"; do
    output="${TEMP_DIR}/labtether-agent-${arch}"
    rust_target="${arch/arm64/aarch64}-apple-darwin"
    cp "${CARGO_TARGET_DIR:-${AGENT_REPO}/rust/target}/${rust_target}/release/labtether-agent-rs" "${output}"
    # Checked here, unsigned: once signed with com.apple.security.inherit it
    # runs only as the sandboxed app's child.
    if [[ "$(uname -m)" == "${arch}" ]]; then
      version_line="$(env -i PATH=/usr/bin:/bin "${output}" --version)"
      [[ "${version_line}" == "labtether-agent-rs ${AGENT_VERSION}" ]] || {
        echo "Rust agent version mismatch: expected ${AGENT_VERSION}, got ${version_line}" >&2
        exit 1
      }
    fi
    CHILD_BINARIES+=("${output}")
  done
fi

# Apple wants a sandboxed app's helper executables in Contents/MacOS.
if [[ "${EDITION}" == store ]]; then
  CHILD_PATH="${APP_PATH}/Contents/MacOS/labtether-agent"
else
  CHILD_PATH="${APP_PATH}/Contents/Resources/labtether-agent"
fi
if [[ ${#CHILD_BINARIES[@]} -eq 1 ]]; then
  cp "${CHILD_BINARIES[0]}" "${CHILD_PATH}"
else
  lipo -create "${CHILD_BINARIES[@]}" -output "${CHILD_PATH}"
fi

cp "${SWIFT_HOST}" "${APP_PATH}/Contents/MacOS/LabTetherAgent"
ditto "${RESOURCE_BUNDLE}" "${APP_PATH}/Contents/Resources/LabTetherAgent_LabTetherAgent.bundle"
cp "${REPO_ROOT}/Sources/LabTetherAgent/Resources/Info.plist" "${APP_PATH}/Contents/Info.plist"
cp "${REPO_ROOT}/Sources/LabTetherAgent/Resources/AppIcon.icns" "${APP_PATH}/Contents/Resources/AppIcon.icns"
plutil -replace CFBundleShortVersionString -string "${APP_VERSION}" "${APP_PATH}/Contents/Info.plist"
plutil -replace CFBundleVersion -string "${APP_BUILD_NUMBER}" "${APP_PATH}/Contents/Info.plist"
if [[ "${EDITION}" == store ]]; then
  # The category is required for the Mac App Store; the owner may change it.
  plutil -replace LSApplicationCategoryType -string "public.app-category.utilities" "${APP_PATH}/Contents/Info.plist"
  if [[ -n "${LABTETHER_APP_BUNDLE_ID:-}" ]]; then
    plutil -replace CFBundleIdentifier -string "${LABTETHER_APP_BUNDLE_ID}" "${APP_PATH}/Contents/Info.plist"
  fi
  if [[ -n "${LABTETHER_APP_DISPLAY_NAME:-}" ]]; then
    plutil -replace CFBundleName -string "${LABTETHER_APP_DISPLAY_NAME}" "${APP_PATH}/Contents/Info.plist"
    plutil -replace CFBundleDisplayName -string "${LABTETHER_APP_DISPLAY_NAME}" "${APP_PATH}/Contents/Info.plist"
  fi
fi
printf 'APPL????' > "${APP_PATH}/Contents/PkgInfo"
chmod 0755 "${APP_PATH}/Contents/MacOS/LabTetherAgent" "${CHILD_PATH}"
xattr -cr "${APP_PATH}"

if [[ "${ADHOC_SIGN}" == "true" && "${EDITION}" == store ]]; then
  # Ad hoc only: the agent first, with the two keys a sandboxed helper may
  # have, then the app with the Store entitlements.
  BUNDLE_ID="$(plutil -extract CFBundleIdentifier raw "${APP_PATH}/Contents/Info.plist")"
  codesign --force --options runtime --sign - --identifier "${BUNDLE_ID}.agent" \
    --entitlements "${STORE_DIR}/labtether-agent.entitlements" "${CHILD_PATH}"
  codesign --force --options runtime --sign - \
    --entitlements "${STORE_DIR}/LabTetherAgent.entitlements" "${APP_PATH}"
elif [[ "${ADHOC_SIGN}" == "true" ]]; then
  codesign --force --options runtime --sign - "${CHILD_PATH}"
  codesign --force --options runtime --sign - "${APP_PATH}/Contents/MacOS/LabTetherAgent"
  codesign --force --sign - "${APP_PATH}"
fi

ARCH_LIST="$(IFS=,; printf '%s' "${ARCHS[*]}")"
VALIDATE_ARGS=(
  "${APP_PATH}"
  --edition "${EDITION}"
  --architectures "${ARCH_LIST}"
  --agent-version "${AGENT_VERSION}"
)
if [[ "${ADHOC_SIGN}" == "true" ]]; then
  VALIDATE_ARGS+=(--require-signature)
fi
"${SCRIPT_DIR}/validate-app.sh" "${VALIDATE_ARGS[@]}"
printf 'Built %s\n' "${APP_PATH}"
