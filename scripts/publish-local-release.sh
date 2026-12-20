#!/usr/bin/env bash
set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_ROOT="$(cd "${SCRIPT_DIR}/.." && pwd -P)"

TAG=""
AGENT_REPO_INPUT=""
RELEASE_DIR_INPUT=""
REPOSITORY="labtether/labtether-mac"
CONFIRM_DRAFT=""
CONFIRM_PUBLISH=""
DRY_RUN=false

DRAFT_MAY_EXIST=false
VERIFY_TEMP_DIR=""
VERIFIED_CHECKSUMS=""
ARCHIVE_NAME="labtether-agent-macos-universal.tar.gz"
CHECKSUM_NAME="${ARCHIVE_NAME}.sha256"
DMG_NAME="labtether-agent-macos-universal.dmg"
DMG_CHECKSUM_NAME="${DMG_NAME}.sha256"

# shellcheck source=scripts/release-readback-common.sh
source "${SCRIPT_DIR}/release-readback-common.sh"
# shellcheck source=scripts/release-signing.sh
source "${SCRIPT_DIR}/release-signing.sh"

cleanup() {
  if [[ -n "${VERIFY_TEMP_DIR}" && -d "${VERIFY_TEMP_DIR}" && ! -L "${VERIFY_TEMP_DIR}" ]]; then
    rm -rf -- "${VERIFY_TEMP_DIR}"
  fi
  if [[ "${DRAFT_MAY_EXIST}" == "true" ]]; then
    printf 'Draft creation stopped before verification; an unpublished draft may require manual inspection.\n' >&2
  fi
}
trap cleanup EXIT
trap 'exit 130' HUP INT TERM

fail() {
  printf 'local release publication failed: %s\n' "$1" >&2
  exit 1
}

usage() {
  printf '%s\n' \
    'Usage: scripts/publish-local-release.sh --tag vX.Y.Z --agent-repo PATH' \
    '       --release-dir PATH' \
    '       (--confirm-draft vX.Y.Z | --confirm-publish vX.Y.Z)' \
    '       [--verified-checksums PATH] [--repository OWNER/REPO] [--dry-run]' >&2
}

path_is_within() {
  local candidate="$1"
  local parent="$2"
  case "${candidate}/" in
    "${parent%/}/"*) return 0 ;;
    *) return 1 ;;
  esac
}

repo_is_clean() {
  local repo="$1"
  [[ -z "$(GIT_OPTIONAL_LOCKS=0 git -C "${repo}" status --porcelain=v1 --untracked-files=all)" ]]
}

repo_tagged_head() {
  local repo="$1"
  local head_commit
  local tag_commit
  head_commit="$(git -C "${repo}" rev-parse HEAD 2>/dev/null)" || return 1
  tag_commit="$(git -C "${repo}" rev-parse --verify "refs/tags/${TAG}^{commit}" 2>/dev/null)" || return 1
  [[ "${head_commit}" == "${tag_commit}" ]]
}

# shellcheck source=scripts/release-source-policy.sh
source "${SCRIPT_DIR}/release-source-policy.sh"

remote_tag_commit() {
  local repository="$1"
  local remote_output
  local direct_commit
  local peeled_commit
  remote_output="$(
    git ls-remote --tags "https://github.com/${repository}.git" \
      "refs/tags/${TAG}" "refs/tags/${TAG}^{}" 2>/dev/null
  )" || return 1
  direct_commit="$(printf '%s\n' "${remote_output}" | awk -v ref="refs/tags/${TAG}" '$2 == ref { print $1 }')"
  peeled_commit="$(printf '%s\n' "${remote_output}" | awk -v ref="refs/tags/${TAG}^{}" '$2 == ref { print $1 }')"
  if [[ "${peeled_commit}" =~ ^[0-9a-f]{40}$ ]]; then
    printf '%s\n' "${peeled_commit}"
  elif [[ "${direct_commit}" =~ ^[0-9a-f]{40}$ ]]; then
    printf '%s\n' "${direct_commit}"
  else
    return 1
  fi
}

verify_checksum_file() {
  local checksum_file="$1"
  local asset_name="$2"
  local expected_digest="$3"
  local line_count
  local recorded_digest
  line_count="$(wc -l < "${checksum_file}" | tr -d ' ')"
  [[ "${line_count}" == "1" ]] || fail "checksum file for ${asset_name} must contain one line"
  LC_ALL=C grep -Eq "^[0-9a-f]{64}  ${asset_name//./\\.}$" "${checksum_file}" \
    || fail "checksum file for ${asset_name} has an unexpected format"
  recorded_digest="$(awk 'NR == 1 { print $1 }' "${checksum_file}")"
  [[ "${recorded_digest}" == "${expected_digest}" ]] \
    || fail "checksum file digest mismatch for ${asset_name}"
}

# Cross-platform check for the CI draft job: verifies every asset matches the
# SHA-256 digests emitted by the signing job, checks archive entries, and
# confirms release-provenance.json and Info.plist match the expected release.
verify_assets_against_checksums() {
  local manifest="$1"
  local temp_base="$2"
  local manifest_lines
  local index
  local name
  local expected_digest
  local actual_digest
  local line
  local line_pattern='^([0-9a-f]{64})  (.+)$'
  local archive_digest=""
  local dmg_digest=""
  local prov_entry
  local plist_entry
  local prov_path
  local plist_path
  local app_version

  [[ -f "${manifest}" && ! -L "${manifest}" ]] \
    || fail "verified checksums manifest must be a non-symlink regular file"
  manifest_lines="$(wc -l < "${manifest}" | tr -d ' ')"
  [[ "${manifest_lines}" == "4" ]] \
    || fail "verified checksums manifest must contain exactly four lines"
  for index in "${!RELEASE_ASSET_NAMES[@]}"; do
    name="${RELEASE_ASSET_NAMES[$index]}"
    line="$(sed -n "$((index + 1))p" "${manifest}")"
    [[ "${line}" =~ ${line_pattern} ]] \
      || fail "verified checksums manifest has an invalid line"
    [[ "${BASH_REMATCH[2]}" == "${name}" ]] \
      || fail "verified checksums manifest has an unexpected asset name or order"
    expected_digest="${BASH_REMATCH[1]}"
    actual_digest="$(file_sha256_hex "${RELEASE_DIR}/${name}")" || fail "could not hash ${name}"
    [[ "${actual_digest}" == "${expected_digest}" ]] \
      || fail "downloaded ${name} does not match the signing job checksum"
    case "${name}" in
      "${ARCHIVE_NAME}") archive_digest="${actual_digest}" ;;
      "${DMG_NAME}") dmg_digest="${actual_digest}" ;;
    esac
  done

  verify_checksum_file "${CHECKSUM_PATH}" "${ARCHIVE_NAME}" "${archive_digest}"
  verify_checksum_file "${DMG_CHECKSUM_PATH}" "${DMG_NAME}" "${dmg_digest}"

  VERIFY_TEMP_DIR="$(mktemp -d "${temp_base%/}/labtether-verify-manifest.XXXXXX")"
  chmod 700 "${VERIFY_TEMP_DIR}"
  check_app_archive_entries "${ARCHIVE_PATH}" "${VERIFY_TEMP_DIR}"

  prov_entry="LabTether Agent.app/Contents/Resources/release-provenance.json"
  plist_entry="LabTether Agent.app/Contents/Info.plist"
  tar -xzf "${ARCHIVE_PATH}" -C "${VERIFY_TEMP_DIR}" "${prov_entry}" "${plist_entry}" \
    || fail "release provenance record or app Info.plist could not be extracted"
  prov_path="${VERIFY_TEMP_DIR}/${prov_entry}"
  plist_path="${VERIFY_TEMP_DIR}/${plist_entry}"
  [[ -f "${prov_path}" && ! -L "${prov_path}" && -s "${prov_path}" \
    && -f "${plist_path}" && ! -L "${plist_path}" && -s "${plist_path}" ]] \
    || fail "release provenance record or Info.plist is missing, a symlink, or empty"
  jq -e \
    --arg tag "${TAG}" \
    --arg wrapper "${WRAPPER_COMMIT}" \
    --arg agent "${AGENT_COMMIT}" \
    '.tag == $tag and .wrapper_commit == $wrapper and .agent_commit == $agent' \
    "${prov_path}" >/dev/null || fail "release provenance mismatch"
  app_version="$(python3 -c 'import plistlib, sys; print(plistlib.load(open(sys.argv[1], "rb")).get("CFBundleShortVersionString", ""))' "${plist_path}")" \
    || fail "app Info.plist could not be parsed"
  [[ "${app_version}" == "${TAG#v}" ]] || fail "app version does not match tag"
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --tag) TAG="${2:?--tag requires a value}"; shift 2 ;;
    --agent-repo) AGENT_REPO_INPUT="${2:?--agent-repo requires a value}"; shift 2 ;;
    --release-dir) RELEASE_DIR_INPUT="${2:?--release-dir requires a value}"; shift 2 ;;
    --verified-checksums) VERIFIED_CHECKSUMS="${2:?--verified-checksums requires a value}"; shift 2 ;;
    --repository) REPOSITORY="${2:?--repository requires a value}"; shift 2 ;;
    --confirm-draft) CONFIRM_DRAFT="${2:?--confirm-draft requires a value}"; shift 2 ;;
    --confirm-publish) CONFIRM_PUBLISH="${2:?--confirm-publish requires a value}"; shift 2 ;;
    --dry-run) DRY_RUN=true; shift ;;
    -h|--help) usage; exit 0 ;;
    *) usage; exit 2 ;;
  esac
done

[[ "${TAG}" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail "tag must be vX.Y.Z"
[[ "${REPOSITORY}" =~ ^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$ ]] || fail "repository must be OWNER/REPO"
[[ -n "${AGENT_REPO_INPUT}" && -d "${AGENT_REPO_INPUT}" && ! -L "${AGENT_REPO_INPUT}" ]] \
  || fail "agent repository must be a non-symlink directory"
[[ -n "${RELEASE_DIR_INPUT}" && -d "${RELEASE_DIR_INPUT}" && ! -L "${RELEASE_DIR_INPUT}" ]] \
  || fail "release directory must be a non-symlink directory"

AGENT_REPO="$(cd "${AGENT_REPO_INPUT}" && pwd -P)"
RELEASE_DIR="$(cd "${RELEASE_DIR_INPUT}" && pwd -P)"
[[ "$(git -C "${REPO_ROOT}" rev-parse --is-inside-work-tree 2>/dev/null)" == "true" ]] \
  || fail "wrapper source is not a Git worktree"
[[ "$(git -C "${AGENT_REPO}" rev-parse --is-inside-work-tree 2>/dev/null)" == "true" ]] \
  || fail "agent source is not a Git worktree"
if path_is_within "${RELEASE_DIR}" "${REPO_ROOT}" || path_is_within "${RELEASE_DIR}" "${AGENT_REPO}"; then
  fail "release directory must be outside both source repositories"
fi
[[ -r "${RELEASE_DIR}" && -x "${RELEASE_DIR}" ]] || fail "release directory must be readable"

shopt -s nullglob dotglob
release_entries=("${RELEASE_DIR}"/*)
shopt -u nullglob dotglob
[[ ${#release_entries[@]} -eq 4 ]] || fail "release directory must contain exactly four entries"

ARCHIVE_PATH="${RELEASE_DIR}/${ARCHIVE_NAME}"
CHECKSUM_PATH="${RELEASE_DIR}/${CHECKSUM_NAME}"
[[ -f "${ARCHIVE_PATH}" && ! -L "${ARCHIVE_PATH}" ]] || fail "release archive must be a non-symlink regular file"
[[ -f "${CHECKSUM_PATH}" && ! -L "${CHECKSUM_PATH}" ]] || fail "release checksum must be a non-symlink regular file"
DMG_PATH="${RELEASE_DIR}/${DMG_NAME}"
DMG_CHECKSUM_PATH="${RELEASE_DIR}/${DMG_CHECKSUM_NAME}"
[[ -f "${DMG_PATH}" && ! -L "${DMG_PATH}" ]] || fail "release disk image must be a non-symlink regular file"
[[ -f "${DMG_CHECKSUM_PATH}" && ! -L "${DMG_CHECKSUM_PATH}" ]] || fail "release disk image checksum must be a non-symlink regular file"
for release_entry in "${release_entries[@]}"; do
  case "$(basename "${release_entry}")" in
    "${ARCHIVE_NAME}"|"${CHECKSUM_NAME}"|"${DMG_NAME}"|"${DMG_CHECKSUM_NAME}") ;;
    *) fail "release directory contains an unexpected entry" ;;
  esac
done

repo_is_clean "${REPO_ROOT}" || fail "wrapper repository must be clean, including untracked files"
repo_is_clean "${AGENT_REPO}" || fail "agent repository must be clean, including untracked files"
repo_tagged_head "${REPO_ROOT}" || fail "wrapper HEAD must exactly match the requested local tag"
repo_tagged_head "${AGENT_REPO}" || fail "agent HEAD must exactly match the requested local tag"
repo_has_forbidden_release_input "${REPO_ROOT}" \
  && fail "wrapper source contains a tracked symlink or certificate/key file"
repo_has_forbidden_release_input "${AGENT_REPO}" \
  && fail "agent source contains a tracked symlink or certificate/key file"
WRAPPER_COMMIT="$(git -C "${REPO_ROOT}" rev-parse HEAD)"
AGENT_COMMIT="$(git -C "${AGENT_REPO}" rev-parse HEAD)"
[[ "${WRAPPER_COMMIT}" =~ ^[0-9a-f]{40}$ && "${AGENT_COMMIT}" =~ ^[0-9a-f]{40}$ ]] \
  || fail "source commits must be full lowercase SHAs"

if [[ "${DRY_RUN}" == "true" ]]; then
  printf 'Dry run passed local tag, source, and four-file release-directory checks for %s; no network or publication action was taken.\n' "${TAG}"
  exit 0
fi

if [[ -n "${CONFIRM_DRAFT}" && -n "${CONFIRM_PUBLISH}" ]]; then
  fail "draft creation and publication require separate invocations"
elif [[ -n "${CONFIRM_DRAFT}" ]]; then
  [[ "${CONFIRM_DRAFT}" == "${TAG}" ]] \
    || fail "--confirm-draft must exactly match the release tag"
  RELEASE_ACTION="draft"
elif [[ -n "${CONFIRM_PUBLISH}" ]]; then
  [[ "${CONFIRM_PUBLISH}" == "${TAG}" ]] \
    || fail "--confirm-publish must exactly match the release tag"
  RELEASE_ACTION="publish"
else
  fail "choose exactly one of --confirm-draft or --confirm-publish"
fi
for command_name in gh git jq; do
  command -v "${command_name}" >/dev/null 2>&1 || fail "a required local publication command is unavailable"
done
if ! command -v shasum >/dev/null 2>&1 && ! command -v sha256sum >/dev/null 2>&1; then
  fail "a SHA-256 command is unavailable"
fi
if [[ -n "${VERIFIED_CHECKSUMS}" ]]; then
  for command_name in tar python3; do
    command -v "${command_name}" >/dev/null 2>&1 || fail "a required verification command is unavailable"
  done
fi

TEMP_BASE="$(cd "${TMPDIR:-/tmp}" && pwd -P)"
if path_is_within "${TEMP_BASE}" "${REPO_ROOT}" || path_is_within "${TEMP_BASE}" "${AGENT_REPO}"; then
  fail "the temporary directory must be outside both source repositories"
fi

if [[ -n "${VERIFIED_CHECKSUMS}" ]]; then
  verify_assets_against_checksums "${VERIFIED_CHECKSUMS}" "${TEMP_BASE}"
else
  TMPDIR="${TEMP_BASE}" "${SCRIPT_DIR}/verify-release-archive.sh" \
    --archive "${ARCHIVE_PATH}" \
    --checksum "${CHECKSUM_PATH}" \
    --dmg "${DMG_PATH}" \
    --dmg-checksum "${DMG_CHECKSUM_PATH}" \
    --tag "${TAG}" \
    --wrapper-commit "${WRAPPER_COMMIT}" \
    --agent-commit "${AGENT_COMMIT}" \
    --no-run
fi

if ! gh auth status --hostname github.com >/dev/null 2>&1; then
  fail "the local GitHub CLI is not authenticated"
fi
remote_wrapper_commit="$(remote_tag_commit "${REPOSITORY}")" \
  || fail "the requested wrapper tag is not available from the publication repository"
remote_agent_commit="$(remote_tag_commit "labtether/labtether-agent")" \
  || fail "the requested agent tag is not available from the agent repository"
[[ "${remote_wrapper_commit}" == "${WRAPPER_COMMIT}" ]] \
  || fail "the remote wrapper tag does not match the verified local commit"
[[ "${remote_agent_commit}" == "${AGENT_COMMIT}" ]] \
  || fail "the remote agent tag does not match the verified local commit"

if ! gh api "repos/${REPOSITORY}" >/dev/null 2>&1; then
  fail "the publication repository could not be verified"
fi

EXPECTED_ASSETS="$(release_asset_expectations \
  "${ARCHIVE_PATH}" "${CHECKSUM_PATH}" "${DMG_PATH}" "${DMG_CHECKSUM_PATH}")" \
  || fail "the local release assets could not be measured"

if [[ "${RELEASE_ACTION}" == "draft" ]]; then
  if gh release view "${TAG}" --repo "${REPOSITORY}" >/dev/null 2>&1; then
    fail "a release already exists for the requested tag"
  fi
  DRAFT_MAY_EXIST=true
  if ! gh release create "${TAG}" \
    "${ARCHIVE_PATH}" \
    "${CHECKSUM_PATH}" \
    "${DMG_PATH}" \
    "${DMG_CHECKSUM_PATH}" \
    --repo "${REPOSITORY}" \
    --draft \
    --verify-tag \
    --title "LabTether Mac Agent ${TAG#v}" \
    --notes 'Signed and notarized universal macOS agent, as a disk image and an archive. Each has a SHA-256 file.' \
    >/dev/null 2>&1; then
    fail "creating the four-asset draft release failed"
  fi
  draft_json="$(github_release_by_tag "${REPOSITORY}" "${TAG}")" \
    || fail "the draft release could not be inspected"
  validate_github_release_asset_readback \
    "${draft_json}" true "${EXPECTED_ASSETS}" \
    || fail "the draft release does not exactly match the verified local assets"
  DRAFT_MAY_EXIST=false
  printf 'Created and verified the four-asset draft for %s. Inspect it, then use a separate --confirm-publish invocation.\n' "${TAG}"
  exit 0
fi

draft_json="$(github_release_by_tag "${REPOSITORY}" "${TAG}")" \
  || fail "an existing draft release is required before publication"
validate_github_release_asset_readback \
  "${draft_json}" true "${EXPECTED_ASSETS}" \
  || fail "fresh draft inspection does not match the verified local assets"
if ! gh release edit "${TAG}" --repo "${REPOSITORY}" --draft=false >/dev/null 2>&1; then
  fail "the verified draft could not be published"
fi
published_json="$(github_release_by_tag "${REPOSITORY}" "${TAG}")" \
  || fail "the published release could not be inspected"
validate_github_release_asset_readback \
  "${published_json}" false "${EXPECTED_ASSETS}" \
  || fail "the published release does not exactly match the verified local assets"

printf 'Published the independently re-inspected four-asset macOS release for %s.\n' "${TAG}"
