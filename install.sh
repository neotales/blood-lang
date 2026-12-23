#!/usr/bin/env bash
# Install blood from GitHub Releases.
#
# Linux and macOS use .tar.gz assets; Windows Git Bash / MSYS2 use the .zip
# assets. Downloads are HTTPS-only (TLS 1.2+) and every archive is verified
# against SHA256SUMS.txt before extraction. Archive entries are inspected
# before extraction and path traversal is rejected. Shell profiles are
# never modified. Bash 3.2 or newer (macOS /bin/bash): no bash 4 syntax.
#
# Blood needs std-store/sysroot.k2 beside the real blood binary, so the
# toolchain is unpacked into a versioned toolchain directory. On Windows
# the real blood.exe (and bdev.exe when present) is hard-linked (or
# copied) into the bin directory beside std-store (junction or copy), so
# native child-process spawning (CreateProcessW "blood", which cannot
# spawn a .cmd shim) works; on Unix symlinks are placed in the bin
# directory. Never installs into ~/.blood/bin.
#
#   curl -fsSL https://raw.githubusercontent.com/neotales/blood-lang/dev/install.sh | bash
#   curl -fsSL https://raw.githubusercontent.com/neotales/blood-lang/dev/install.sh | bash -s -- --version 0.0.19
#
# Windows PowerShell (5.1+, or 7+ on Linux and macOS): see install.ps1.

set -euo pipefail
set -f
export LC_ALL=C
umask 022

UPSTREAM_REPO="anomalyco/blood"
FORK_REPO="neotales/blood-lang"
DEFAULT_LATEST_URL="https://raw.githubusercontent.com/neotales/blood-lang/dev/latest.txt"
MAX_TAG_LEN=80
MAX_LATEST_BYTES=128
MAX_SUMS_BYTES=1048576
MAX_ARCHIVE_BYTES=209715200
MAX_ARCHIVE_ENTRIES=2000

VERSION_CLI=""
INSTALL_DIR_CLI=""
SHOW_HELP=0
SHOW_CHECK=0
SHOW_SELF_TEST=0

VERSION_NUM=""
VERSION_TAG=""
TARGET=""
OS_SLUG=""
ARCH_SLUG=""
ARCHIVE_EXT="tar.gz"
ARCHIVE_NAME=""
RELEASE_REPO=""
BASE_URL=""
ARCHIVE_URL=""
SUMS_URL=""
IS_WINDOWS=0
BIN_NAME="blood"
INSTALL_DIR=""
TOOLCHAIN_BASE=""
TOOLCHAIN_DIR=""
BIN_REL=""
DEV_REL=""
TMP_DIR=""
SCRIPT_DIR=""

die() {
  printf 'blood: error: %s\n' "$*" >&2
  exit 1
}

log() {
  printf 'blood: %s\n' "$*" >&2
}

usage() {
  cat <<'EOF'
Usage: install.sh [options]

Install blood from GitHub Releases into the shared user bin directory
(never ~/.blood/bin). Runs on Linux, macOS, and Windows Git Bash / MSYS2
(bash 3.2 or newer). Linux and macOS install .tar.gz archives; Windows
shells install .zip archives. Downloads use HTTPS and TLS 1.2 or newer.
Each archive is verified against SHA256SUMS.txt before it is extracted.
Shell profiles are never modified.

Blood requires std-store/sysroot.k2 beside the real blood binary, so the
archive is unpacked into a versioned toolchain directory. On Windows
blood.exe (and bdev.exe / blood-dev.exe when the dev binary is present)
is hard-linked into the bin directory (cp fallback cross-volume or
off-NTFS), and the toolchain std-store is junctioned (mklink /J) or
copied in as <bin>/std-store. A real blood.exe is required because
native child-process spawning (CreateProcessW "blood") cannot spawn a
.cmd shim. Stale .cmd shims from earlier installs are removed. On
Unix, symlinks are placed in the bin directory.

Release routing (all six shipped platforms):
  Upstream anomalyco/blood:
    linux-x86_64, linux-arm64, macos-arm64
  This fork neotales/blood-lang:
    macos-x86_64, windows-x86_64, windows-arm64
  Both repositories ship SHA256SUMS.txt beside the archives.

Binary directory precedence (first match wins):
  1. --install-dir / BLOOD_INSTALL_DIR
  2. XDG_BIN_HOME
  3. $HOME/.local/bin
Toolchain directory precedence:
  1. BLOOD_TOOLCHAIN_DIR (base directory; the version directory
     v<version> is appended)
  2. ${XDG_DATA_HOME:-$HOME/.local/share}/blood/toolchains/v<version>

Options:
  --version <ver>       Release version, with or without leading v
                        (0.0.19 or v0.0.19); beats latest.txt.
                        Default: latest.txt from BLOOD_LATEST_URL.
  --install-dir <dir>   Directory that receives blood.exe (Windows
                        hard link) or the blood symlink (Unix).
  --check               Print target, archive, URL, install dir, and
                        toolchain dir; exit 0. No download, no install.
                        An unpinned version with no sibling latest.txt
                        prints <latest>.
  --self-test           Offline checks: arch normalisation, version
                        validation, SHA-256 verify pass and tamper
                        rejection, and tar/zip traversal rejection
                        (../evil, /etc/passwd, a/../../b). No network.
  -h, --help            Show this help and exit

Environment:
  BLOOD_VERSION         Same as --version
  BLOOD_INSTALL_DIR     Same as --install-dir
  BLOOD_TOOLCHAIN_DIR   Toolchain base directory (see above)
  BLOOD_LATEST_URL      Version pointer URL (must be https://).
                        Default: https://raw.githubusercontent.com/neotales/blood-lang/dev/latest.txt
  BLOOD_RELEASE_BASE_URL
                        Release-download base override for mirrors
                        (must be https://). The download URL becomes
                        <base>/v<version>/<archive>.
  ARCH > BLOOD_ARCH     CPU override (amd64/x64/x86_64 -> x86_64,
                        aarch64/arm64 -> arm64), else host detection
  XDG_BIN_HOME          Shared user bin directory (see precedence above)
  XDG_DATA_HOME         Base for the toolchain directory

Examples:
  curl -fsSL https://raw.githubusercontent.com/neotales/blood-lang/dev/install.sh | bash
  ./install.sh --version 0.0.19
  ./install.sh --check

Windows PowerShell 5.1 or newer, and PowerShell 7+ on Linux or macOS:
  irm https://raw.githubusercontent.com/neotales/blood-lang/dev/install.ps1 | iex
EOF
}

cleanup() {
  if [[ -n "${TMP_DIR}" ]]; then
    rm -rf -- "${TMP_DIR}"
    TMP_DIR=""
  fi
}

on_signal() {
  cleanup
  exit 130
}

# Validate a version (with or without a leading v) and print it without
# the v. Accepts exactly ^[0-9]+\.[0-9]+\.[0-9]+([.-][0-9A-Za-z.-]+)?$
# after the optional v is stripped, and rejects ".." sequences.
normalize_version_num() {
  local v="$1"
  local re='^[0-9]+\.[0-9]+\.[0-9]+([.-][0-9A-Za-z.-]+)?$'
  [[ ${#v} -le ${MAX_TAG_LEN} ]] || return 1
  case "${v}" in
    *[[:cntrl:]]*) return 1 ;;
    *..*) return 1 ;;
    */*|*\\*) return 1 ;;
  esac
  v="${v#v}"
  [[ "${v}" =~ ${re} ]] || return 1
  printf '%s' "${v}"
}

assert_https_url() {
  local url="$1"
  local rest host
  case "${url}" in
    https://*) ;;
    *) return 1 ;;
  esac
  rest="${url#https://}"
  host="${rest%%/*}"
  host="${host##*@}"
  host="${host%%:*}"
  [[ -n "${host}" ]] || return 1
  case "${host}" in
    *[[:space:]]*) return 1 ;;
  esac
  return 0
}

normalize_arch_slug() {
  local raw
  raw=$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')
  case "${raw}" in
    x86_64|amd64|x64) printf '%s' 'x86_64' ;;
    aarch64|arm64) printf '%s' 'arm64' ;;
    *) return 1 ;;
  esac
}

detect_target() {
  local uname_s uname_m raw_arch arch_slug translated
  uname_s=$(uname -s)
  uname_m=$(uname -m)
  ARCHIVE_EXT="tar.gz"
  BIN_NAME="blood"
  IS_WINDOWS=0
  case "${uname_s}" in
    Linux) OS_SLUG="linux" ;;
    Darwin) OS_SLUG="macos" ;;
    MINGW*|MSYS*|CYGWIN*)
      OS_SLUG="windows"
      ARCHIVE_EXT="zip"
      BIN_NAME="blood.exe"
      IS_WINDOWS=1
      ;;
    Windows_NT)
      die "this is not a Git Bash, MSYS2, or Cygwin shell. Run install.sh from Git Bash, or use install.ps1."
      ;;
    *)
      die "unsupported operating system: ${uname_s}. Supported: Linux, macOS, and Windows Git Bash/MSYS2."
      ;;
  esac
  # CPU selection: ARCH > BLOOD_ARCH > host detection.
  raw_arch="${ARCH:-${BLOOD_ARCH:-}}"
  if [[ -n "${raw_arch}" ]]; then
    arch_slug=$(normalize_arch_slug "${raw_arch}") || die "unsupported architecture: ${raw_arch}. Supported: x86_64/amd64/x64, arm64/aarch64."
  elif [[ "${IS_WINDOWS}" -eq 1 && -n "${PROCESSOR_ARCHITEW6432:-${PROCESSOR_ARCHITECTURE:-}}" ]]; then
    arch_slug=$(normalize_arch_slug "${PROCESSOR_ARCHITEW6432:-${PROCESSOR_ARCHITECTURE}}" ) || die "unsupported Windows architecture. Supported: windows-x86_64, windows-arm64."
  else
    arch_slug=$(normalize_arch_slug "${uname_m}") || die "unsupported architecture: ${uname_m}. Supported: x86_64, arm64."
    if [[ "${OS_SLUG}" == "macos" && "${arch_slug}" == "x86_64" ]]; then
      translated="0"
      if command -v sysctl >/dev/null 2>&1; then
        translated=$(sysctl -n sysctl.proc_translated 2>/dev/null || printf '0')
      fi
      translated=${translated%$'\r'}
      if [[ "${translated}" == "1" ]]; then
        arch_slug="arm64"
      fi
    fi
  fi
  ARCH_SLUG="${arch_slug}"
  TARGET="${OS_SLUG}-${ARCH_SLUG}"
}

# Sets ARCHIVE_NAME, RELEASE_REPO, BASE_URL, ARCHIVE_URL, SUMS_URL from
# TARGET and VERSION_NUM (which may be the literal <latest> for --check).
get_release_info() {
  local num="$1"
  case "${TARGET}" in
    linux-x86_64|linux-arm64|macos-arm64)
      RELEASE_REPO="${UPSTREAM_REPO}"
      ;;
    macos-x86_64|windows-x86_64|windows-arm64)
      RELEASE_REPO="${FORK_REPO}"
      ;;
    *)
      die "unsupported target: ${TARGET}"
      ;;
  esac
  case "${ARCHIVE_EXT}" in
    tar.gz) ;;
    zip) ;;
    *) die "unsupported archive type for target ${TARGET}" ;;
  esac
  ARCHIVE_NAME="blood-${num}-${TARGET}.${ARCHIVE_EXT}"
  if [[ -n "${BLOOD_RELEASE_BASE_URL:-}" ]]; then
    assert_https_url "${BLOOD_RELEASE_BASE_URL}" || die "BLOOD_RELEASE_BASE_URL must be an https:// URL"
    BASE_URL="${BLOOD_RELEASE_BASE_URL%/}"
  else
    BASE_URL="https://github.com/${RELEASE_REPO}/releases/download"
  fi
  ARCHIVE_URL="${BASE_URL}/v${num}/${ARCHIVE_NAME}"
  SUMS_URL="${BASE_URL}/v${num}/SHA256SUMS.txt"
}

download() {
  local url="$1"
  local dest="$2"
  local size
  rm -f -- "${dest}"
  assert_https_url "${url}" || die "refusing non-HTTPS URL"
  command -v curl >/dev/null 2>&1 || die "curl is required"
  if ! curl -q --proto '=https' --tlsv1.2 --fail --location --silent --show-error --retry 3 --retry-delay 2 --proto-redir '=https' --max-time 600 --output "${dest}" "${url}"; then
    rm -f -- "${dest}"
    die "download failed: ${url}"
  fi
  [[ -f "${dest}" ]] || die "download produced no file: ${url}"
  size=$(wc -c < "${dest}" | tr -d '[:space:]')
  case "${size}" in
    ''|*[!0-9]*|0) die "download is empty: ${url}" ;;
  esac
}

hash_file() {
  local file="$1"
  local out
  if command -v sha256sum >/dev/null 2>&1; then
    out=$(sha256sum -- "${file}") || return 1
  elif command -v shasum >/dev/null 2>&1; then
    out=$(shasum -a 256 -- "${file}") || return 1
  else
    printf '%s\n' 'sha256sum or shasum is required' >&2
    return 1
  fi
  printf '%s' "${out%% *}" | tr 'A-F' 'a-f'
}

# Print the single expected digest for archive_name from a SHA256SUMS.txt
# file. Fails closed unless exactly one well-formed line matches.
lookup_hash() {
  local sums_file="$1"
  local archive_name="$2"
  local line name count=0 expected="" size
  local re='^([0-9a-fA-F]{64})[[:space:]]+([^[:space:]]+)$'
  size=$(wc -c < "${sums_file}" | tr -d '[:space:]')
  case "${size}" in
    ''|*[!0-9]*) printf '%s\n' 'SHA256SUMS.txt is an unexpected size' >&2; return 1 ;;
  esac
  if [[ "${size}" -lt 1 || "${size}" -gt ${MAX_SUMS_BYTES} ]]; then
    printf '%s\n' 'SHA256SUMS.txt is an unexpected size' >&2
    return 1
  fi
  while IFS= read -r line || [[ -n "${line}" ]]; do
    line=${line%$'\r'}
    [[ -z "${line}" ]] && continue
    if [[ "${line}" =~ ${re} ]]; then
      name="${BASH_REMATCH[2]}"
      name="${name#./}"
      if [[ "${name}" == "${archive_name}" ]]; then
        count=$((count + 1))
        expected=$(printf '%s' "${BASH_REMATCH[1]}" | tr 'A-F' 'a-f')
      fi
    else
      printf '%s\n' 'SHA256SUMS.txt contains a malformed line' >&2
      return 1
    fi
  done < "${sums_file}"
  if [[ "${count}" -ne 1 ]]; then
    printf 'expected exactly one checksum for %s, found %s\n' "${archive_name}" "${count}" >&2
    return 1
  fi
  printf '%s\n' "${expected}"
}

verify_sha256() {
  local file="$1"
  local sums_file="$2"
  local archive_name="$3"
  local expected actual
  expected=$(lookup_hash "${sums_file}" "${archive_name}") || return 1
  actual=$(hash_file "${file}") || return 1
  if [[ ! "${expected}" =~ ^[0-9a-f]{64}$ || ! "${actual}" =~ ^[0-9a-f]{64}$ ]]; then
    printf '%s\n' 'checksum is not 64 hex characters' >&2
    return 1
  fi
  if [[ "${actual}" != "${expected}" ]]; then
    printf 'SHA-256 mismatch for %s\n' "${archive_name}" >&2
    printf '  expected: %s\n' "${expected}" >&2
    printf '  actual:   %s\n' "${actual}" >&2
    return 1
  fi
  return 0
}

# Return 0 when an archive entry name must be rejected before extraction:
# empty, control characters, a leading / or \, a drive letter, or a ".."
# path component (with either / or \ as the separator).
entry_is_unsafe() {
  local name="$1"
  local normalized part rest
  [[ -n "${name}" ]] || return 0
  case "${name}" in
    *[[:cntrl:]]*) return 0 ;;
    /*|\\*) return 0 ;;
    [A-Za-z]:*) return 0 ;;
  esac
  normalized=$(printf '%s' "${name}" | tr '\\' '/')
  rest="${normalized}"
  while [[ -n "${rest}" ]]; do
    case "${rest}" in
      */*)
        part="${rest%%/*}"
        rest="${rest#*/}"
        ;;
      *)
        part="${rest}"
        rest=""
        ;;
    esac
    if [[ "${part}" == ".." ]]; then
      return 0
    fi
  done
  return 1
}

# List archive entry names into $2. Returns 1 when no lister is available.
list_archive_entries() {
  local archive="$1"
  local list_file="$2"
  local ext="$3"
  case "${ext}" in
    tar.gz)
      tar -tzf "${archive}" > "${list_file}" 2>/dev/null || return 1
      ;;
    zip)
      if command -v unzip >/dev/null 2>&1; then
        unzip -Z1 "${archive}" > "${list_file}" 2>/dev/null || return 1
      elif command -v python3 >/dev/null 2>&1; then
        python3 -c 'import zipfile,sys; print("\n".join(zipfile.ZipFile(sys.argv[1]).namelist()))' "${archive}" > "${list_file}" 2>/dev/null || return 1
      elif tar -tf "${archive}" > "${list_file}" 2>/dev/null; then
        :
      else
        return 1
      fi
      ;;
    *) return 1 ;;
  esac
  return 0
}

# Reject traversal and non-regular entries, and require the blood binary
# plus std-store/sysroot.k2. Accepts both shipped layouts: flat
# (blood[.exe] + std-store/) and nested Windows
# (bin/blood.exe + share/blood/std-store/).
assert_archive_entries() {
  local archive="$1"
  local ext="$2"
  local list_file="${TMP_DIR}/archive-list.txt"
  local verbose_file="${TMP_DIR}/archive-list.verbose"
  local entry normalized count=0
  local has_flat_bin=0 has_nested_bin=0 has_flat_store=0 has_nested_store=0
  list_archive_entries "${archive}" "${list_file}" "${ext}" || die "refusing archive: cannot list entries"
  if [[ "${ext}" == "tar.gz" ]]; then
    tar -tvzf "${archive}" > "${verbose_file}" 2>/dev/null || die "refusing archive: cannot list entry types"
    while IFS= read -r entry || [[ -n "${entry}" ]]; do
      entry=$(printf '%s' "${entry}" | sed 's/^[[:space:]]*//')
      [[ -z "${entry}" ]] && continue
      case "${entry}" in
        -*|d*) ;;
        *) die "refusing archive member that is not a regular file or directory" ;;
      esac
    done < "${verbose_file}"
  fi
  while IFS= read -r entry || [[ -n "${entry}" ]]; do
    entry=${entry%$'\r'}
    [[ -z "${entry}" ]] && continue
    count=$((count + 1))
    if [[ "${count}" -gt ${MAX_ARCHIVE_ENTRIES} ]]; then
      die "refusing archive: too many entries"
    fi
    if entry_is_unsafe "${entry}"; then
      die "refusing archive entry with unsafe path: ${entry}"
    fi
    normalized=$(printf '%s' "${entry}" | tr '\\' '/')
    normalized="${normalized#./}"
    normalized="${normalized%/}"
    case "${normalized}" in
      "${BIN_NAME}") has_flat_bin=1 ;;
      "bin/${BIN_NAME}") has_nested_bin=1 ;;
      "std-store/sysroot.k2") has_flat_store=1 ;;
      "share/blood/std-store/sysroot.k2") has_nested_store=1 ;;
    esac
  done < "${list_file}"
  if [[ "${count}" -lt 1 ]]; then
    die "refusing archive: no entries"
  fi
  if [[ "${has_flat_bin}" -eq 1 && "${has_flat_store}" -eq 1 ]]; then
    return 0
  fi
  if [[ "${has_nested_bin}" -eq 1 && "${has_nested_store}" -eq 1 ]]; then
    return 0
  fi
  die "archive is missing the blood binary beside std-store/sysroot.k2"
}

extract_archive() {
  local archive="$1"
  local ext="$2"
  local dest="$3"
  mkdir -p -- "${dest}"
  case "${ext}" in
    tar.gz)
      tar -xzf "${archive}" -C "${dest}"
      ;;
    zip)
      if command -v unzip >/dev/null 2>&1; then
        unzip -q -o -d "${dest}" "${archive}" >/dev/null
      elif command -v python3 >/dev/null 2>&1; then
        python3 -m zipfile -e "${archive}" "${dest}"
      else
        tar -xf "${archive}" -C "${dest}"
      fi
      ;;
    *) die "unsupported archive type: ${ext}" ;;
  esac
}

# If $1 is a payload root (flat or nested layout), set BIN_REL and
# DEV_REL (relative to $1, DEV_REL may stay empty) and return 0.
payload_layout() {
  local dir="$1"
  local dev_name=""
  if [[ -f "${dir}/std-store/sysroot.k2" && -f "${dir}/${BIN_NAME}" ]]; then
    BIN_REL="${BIN_NAME}"
    DEV_REL=""
    payload_dev_rel "${dir}" || true
    return 0
  fi
  if [[ -f "${dir}/share/blood/std-store/sysroot.k2" && -f "${dir}/bin/${BIN_NAME}" ]]; then
    BIN_REL="bin/${BIN_NAME}"
    DEV_REL=""
    payload_dev_rel "${dir}/bin" || true
    # DEV_REL is prefixed below via the bin/ case in payload_dev_rel;
    # recompute relative to the payload root here.
    if [[ -n "${DEV_REL}" ]]; then
      DEV_REL="bin/${DEV_REL}"
    fi
    return 0
  fi
  return 1
}

payload_dev_rel() {
  local dir="$1"
  local candidate
  for candidate in "blood-dev" "bdev"; do
    if [[ -f "${dir}/${candidate}" ]]; then
      DEV_REL="${candidate}"
      return 0
    fi
    if [[ -f "${dir}/${candidate}.exe" ]]; then
      DEV_REL="${candidate}.exe"
      return 0
    fi
  done
  DEV_REL=""
  return 0
}

# Find the payload root under an extraction directory: the directory
# itself, or its single subdirectory when the archive wraps its
# contents in one top-level folder. Sets PAYLOAD_ROOT and BIN_REL.
find_payload_root() {
  local extract_dir="$1"
  local children child count
  PAYLOAD_ROOT=""
  BIN_REL=""
  DEV_REL=""
  if payload_layout "${extract_dir}"; then
    PAYLOAD_ROOT="${extract_dir}"
    return 0
  fi
  children=$(find "${extract_dir}" -mindepth 1 -maxdepth 1 -type d -print)
  count=$(printf '%s' "${children}" | grep -c . || true)
  if [[ "${count}" -eq 1 ]]; then
    child="${children}"
    if payload_layout "${child}"; then
      PAYLOAD_ROOT="${child}"
      return 0
    fi
  fi
  die "archive did not unpack a blood binary beside std-store/sysroot.k2"
}

read_version_file() {
  local file="$1"
  local size line count=0 candidate=""
  size=$(wc -c < "${file}" | tr -d '[:space:]')
  case "${size}" in
    ''|*[!0-9]*) return 1 ;;
  esac
  if [[ "${size}" -lt 1 || "${size}" -gt ${MAX_LATEST_BYTES} ]]; then
    return 1
  fi
  while IFS= read -r line || [[ -n "${line}" ]]; do
    line=${line%$'\r'}
    [[ -z "${line}" ]] && continue
    count=$((count + 1))
    [[ "${count}" -eq 1 ]] || return 1
    candidate="${line}"
  done < "${file}"
  [[ "${count}" -eq 1 ]] || return 1
  VERSION_NUM=$(normalize_version_num "${candidate}") || return 1
  VERSION_TAG="v${VERSION_NUM}"
  return 0
}

sibling_latest_file() {
  local src_dir=""
  if [[ -n "${SCRIPT_DIR}" && -f "${SCRIPT_DIR}/latest.txt" ]]; then
    printf '%s' "${SCRIPT_DIR}/latest.txt"
    return 0
  fi
  return 1
}

# Resolve VERSION_NUM/VERSION_TAG. Pinned (flag/env) beats latest.txt.
# With $1 = "check" no network is used: a sibling latest.txt is read
# when present, otherwise VERSION_NUM stays empty (prints <latest>).
resolve_version() {
  local mode="${1:-install}"
  local latest_url dest sibling
  if [[ -n "${VERSION_CLI}" ]]; then
    VERSION_NUM=$(normalize_version_num "${VERSION_CLI}") || die "invalid version: ${VERSION_CLI}"
    VERSION_TAG="v${VERSION_NUM}"
    return 0
  fi
  if [[ "${mode}" == "check" ]]; then
    if sibling=$(sibling_latest_file); then
      read_version_file "${sibling}" || die "sibling latest.txt is not a valid release tag"
    fi
    return 0
  fi
  latest_url="${BLOOD_LATEST_URL:-${DEFAULT_LATEST_URL}}"
  assert_https_url "${latest_url}" || die "BLOOD_LATEST_URL must be an https:// URL"
  dest="${TMP_DIR}/latest.txt"
  if download "${latest_url}" "${dest}" && read_version_file "${dest}"; then
    return 0
  fi
  log "version pointer unavailable: ${latest_url}"
  if sibling=$(sibling_latest_file); then
    log "using sibling latest.txt: ${sibling}"
    read_version_file "${sibling}" || die "sibling latest.txt is not a valid release tag"
    return 0
  fi
  die "could not resolve a release version; pass --version"
}

resolve_install_dirs() {
  local ver_segment="${VERSION_TAG:-${1:-}}"
  if [[ -z "${ver_segment}" ]]; then
    ver_segment="<latest>"
  fi
  if [[ -n "${INSTALL_DIR_CLI}" ]]; then
    INSTALL_DIR="${INSTALL_DIR_CLI}"
  elif [[ -n "${BLOOD_INSTALL_DIR:-}" ]]; then
    INSTALL_DIR="${BLOOD_INSTALL_DIR}"
  elif [[ -n "${XDG_BIN_HOME:-}" ]]; then
    INSTALL_DIR="${XDG_BIN_HOME}"
  else
    [[ -n "${HOME:-}" ]] || die "HOME is unset; pass --install-dir or set XDG_BIN_HOME"
    INSTALL_DIR="${HOME}/.local/bin"
  fi
  case "${INSTALL_DIR}" in
    *[[:cntrl:]]*) die "install dir contains control characters" ;;
    ""|"/") die "refusing to install into '${INSTALL_DIR}'" ;;
  esac
  if [[ -n "${HOME:-}" && "${INSTALL_DIR}" == "${HOME}/.blood/bin" ]]; then
    die "refusing to install into ~/.blood/bin; pass --install-dir, BLOOD_INSTALL_DIR, or XDG_BIN_HOME"
  fi
  if [[ -n "${BLOOD_TOOLCHAIN_DIR:-}" ]]; then
    TOOLCHAIN_BASE="${BLOOD_TOOLCHAIN_DIR}"
  else
    [[ -n "${HOME:-}" ]] || die "HOME is unset; pass --install-dir or set XDG_DATA_HOME/BLOOD_TOOLCHAIN_DIR"
    TOOLCHAIN_BASE="${XDG_DATA_HOME:-${HOME}/.local/share}/blood/toolchains"
  fi
  TOOLCHAIN_DIR="${TOOLCHAIN_BASE}/${ver_segment}"
}

# Remove one install-dir entry. A symlink is unlinked itself, never
# followed into its target; a plain directory (an earlier copy) is
# removed recursively.
remove_install_path() {
  local p="$1"
  if [[ -L "${p}" ]]; then
    rm -f -- "${p}"
  elif [[ -d "${p}" ]]; then
    rm -rf -- "${p}"
  elif [[ -e "${p}" ]]; then
    rm -f -- "${p}"
  fi
}

# Earlier installs placed .cmd shims in the install dir. A stale
# blood.cmd must not shadow the real blood.exe, and native spawning
# cannot run it anyway, so delete the shims we used to write.
remove_stale_cmd_shims() {
  local dir="$1" shim
  for shim in blood.cmd bdev.cmd blood-dev.cmd; do
    if [[ -L "${dir}/${shim}" || -f "${dir}/${shim}" ]]; then
      rm -f -- "${dir}/${shim}"
    fi
  done
}

# Place the real executable $1 as <install_dir>/$2 on Windows. A hard
# link shares the toolchain binary's storage (no Admin / Developer
# Mode on the same NTFS volume); cp is the cross-volume / non-NTFS
# fallback. Staged via a temp name in the install dir, then renamed,
# so re-running replaces the previous link/copy idempotently.
install_windows_binary() {
  local src="$1" name="$2" dest tmp_dest
  dest="${INSTALL_DIR}/${name}"
  [[ -f "${src}" ]] || die "toolchain binary is missing: ${src}"
  [[ "${dest}" != "${src}" ]] || return 0
  # Already the toolchain file (a hard link from a previous run): a
  # second run is a no-op, and mv would refuse the same-inode rename.
  if [[ -e "${dest}" && "${src}" -ef "${dest}" ]]; then
    return 0
  fi
  tmp_dest="${INSTALL_DIR}/.${name}.new.$$"
  rm -f -- "${tmp_dest}"
  if ! ln -f -- "${src}" "${tmp_dest}" 2>/dev/null; then
    cp -f -- "${src}" "${tmp_dest}" || die "failed to place executable: ${dest}"
  fi
  chmod 0755 "${tmp_dest}" 2>/dev/null || true
  mv -f -- "${tmp_dest}" "${dest}" || die "failed to place executable: ${dest}"
}

# Junction $2 (the toolchain std-store) at $1 via cmd mklink /J, which
# needs no Admin / Developer Mode on NTFS. Returns 1 when cmd.exe is
# unavailable or the junction cannot be created (caller copies).
windows_junction() {
  local dest="$1" src="$2" cmd_bin="" win_dest="" win_src=""
  cmd_bin=$(command -v cmd.exe 2>/dev/null || command -v cmd 2>/dev/null || true)
  [[ -n "${cmd_bin}" ]] || return 1
  if command -v cygpath >/dev/null 2>&1; then
    win_dest=$(cygpath -w -- "${dest}" 2>/dev/null) || return 1
    win_src=$(cygpath -w -- "${src}" 2>/dev/null) || return 1
  else
    win_dest="${dest}"
    win_src="${src}"
  fi
  MSYS_NO_PATHCONV=1 "${cmd_bin}" /c mklink /J "${win_dest}" "${win_src}" >/dev/null 2>&1
}

# Expose the toolchain std-store as <install_dir>/std-store on Windows
# (junction, cp -a fallback), replacing any existing link/copy first.
install_windows_std_store() {
  local src="" dest="${INSTALL_DIR}/std-store"
  if [[ -f "${TOOLCHAIN_DIR}/share/blood/std-store/sysroot.k2" ]]; then
    src="${TOOLCHAIN_DIR}/share/blood/std-store"
  elif [[ -f "${TOOLCHAIN_DIR}/std-store/sysroot.k2" ]]; then
    src="${TOOLCHAIN_DIR}/std-store"
  else
    die "installed toolchain is missing std-store/sysroot.k2: ${TOOLCHAIN_DIR}"
  fi
  [[ "${dest}" != "${src}" ]] || return 0
  remove_install_path "${dest}"
  if windows_junction "${dest}" "${src}" && [[ -f "${dest}/sysroot.k2" ]]; then
    return 0
  fi
  remove_install_path "${dest}"
  mkdir -p -- "${dest}"
  cp -a "${src}/." "${dest}/" || die "failed to place std-store: ${dest}"
  [[ -f "${dest}/sysroot.k2" ]] || die "failed to place std-store: ${dest}"
}

# Place <name> in the install dir as a symlink to the toolchain binary
# $2. Unix only: Windows uses install_windows_binary (a real .exe,
# because native spawning cannot run a .cmd shim).
install_link() {
  local name="$1"
  local toolchain_bin="$2"
  local dest="${INSTALL_DIR}/${name}"
  local tmp_link=""
  if [[ -e "${dest}" && ! -L "${dest}" ]]; then
    die "refusing to overwrite existing non-symlink file: ${dest}"
  fi
  tmp_link="${INSTALL_DIR}/.${name}.new.$$"
  rm -f -- "${tmp_link}"
  if ln -s -- "${toolchain_bin}" "${tmp_link}" 2>/dev/null; then
    mv -f -- "${tmp_link}" "${dest}"
    if [[ -x "${dest}" || -e "${dest}" ]]; then
      return 0
    fi
    rm -f -- "${dest}"
  fi
  rm -f -- "${tmp_link}"
  die "failed to create symlink ${dest} -> ${toolchain_bin}"
}

run_self_test() {
  local tmp
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/blood-selftest.XXXXXX") || die "self-test: mktemp failed"
  TMP_DIR="${tmp}"
  trap cleanup EXIT
  trap on_signal INT TERM

  [[ "$(normalize_arch_slug x64)" == "x86_64" ]] || die "self-test: x64 normalisation failed"
  [[ "$(normalize_arch_slug amd64)" == "x86_64" ]] || die "self-test: amd64 normalisation failed"
  [[ "$(normalize_arch_slug aarch64)" == "arm64" ]] || die "self-test: aarch64 normalisation failed"
  if normalize_arch_slug bogus >/dev/null 2>&1; then
    die "self-test: accepted bogus arch"
  fi
  printf '%s\n' 'self-test: arch normalisation ok'

  [[ "$(normalize_version_num 0.0.19)" == "0.0.19" ]] || die "self-test: version normalisation failed"
  [[ "$(normalize_version_num v0.0.19)" == "0.0.19" ]] || die "self-test: v-prefixed version normalisation failed"
  if normalize_version_num 0.0 >/dev/null 2>&1; then
    die "self-test: accepted malformed version"
  fi
  if normalize_version_num '../evil' >/dev/null 2>&1; then
    die "self-test: accepted traversal version"
  fi
  printf '%s\n' 'self-test: version validation ok'

  printf 'blood-self-test\n' > "${tmp}/payload.bin"
  printf '%s  %s\n' "$(hash_file "${tmp}/payload.bin")" "payload.bin" > "${tmp}/SHA256SUMS.txt"
  verify_sha256 "${tmp}/payload.bin" "${tmp}/SHA256SUMS.txt" "payload.bin" || die "self-test: sha256 verify failed"
  printf '%s\n' 'self-test: sha256 verify ok'
  printf '%s  %s\n' "0000000000000000000000000000000000000000000000000000000000000000" "payload.bin" > "${tmp}/SHA256SUMS.txt"
  if verify_sha256 "${tmp}/payload.bin" "${tmp}/SHA256SUMS.txt" "payload.bin" 2>/dev/null; then
    die "self-test: sha256 accepted a tampered checksum"
  fi
  printf '%s\n' 'self-test: sha256 mismatch rejected ok'

  local entry
  for entry in '../evil' '/etc/passwd' 'a/../../b' '\evil' 'C:\evil' 'C:/evil' 'a\..\..\b'; do
    if ! entry_is_unsafe "${entry}"; then
      die "self-test: accepted unsafe entry: ${entry}"
    fi
  done
  for entry in 'blood' 'blood.exe' 'bin/blood.exe' 'std-store/sysroot.k2' 'share/blood/std-store/sysroot.k2' './blood'; do
    if entry_is_unsafe "${entry}"; then
      die "self-test: rejected safe entry: ${entry}"
    fi
  done
  printf '%s\n' 'self-test: archive traversal rejection ok'

  if command -v python3 >/dev/null 2>&1; then
    python3 -c 'import io,sys,tarfile; t=tarfile.open(sys.argv[1],"w:gz"); i=tarfile.TarInfo("../evil"); b=b"bad"; i.size=len(b); t.addfile(i,io.BytesIO(b)); t.close()' "${tmp}/evil.tar.gz" || die "self-test: cannot build tar fixture"
    if (assert_archive_entries "${tmp}/evil.tar.gz" "tar.gz") 2>/dev/null; then
      die "self-test: accepted tar with ../evil entry"
    fi
    printf '%s\n' 'self-test: tar traversal rejection ok'
    python3 -c 'import sys,zipfile; z=zipfile.ZipFile(sys.argv[1],"w"); z.writestr("../evil","bad"); z.close()' "${tmp}/evil.zip" || die "self-test: cannot build zip fixture"
    if (assert_archive_entries "${tmp}/evil.zip" "zip") 2>/dev/null; then
      die "self-test: accepted zip with ../evil entry"
    fi
    printf '%s\n' 'self-test: zip traversal rejection ok'
  fi

  # Windows layout helpers, exercised on every platform (hard-link/cp
  # fallback here, junction/cp fallback for std-store): stale .cmd
  # shims are removed, a real blood.exe is placed idempotently, and
  # std-store lands beside it without deleting the toolchain store.
  local win_bin="${tmp}/win-bin" win_toolchain="${tmp}/win-toolchain"
  local saved_install_dir="${INSTALL_DIR}" saved_toolchain_dir="${TOOLCHAIN_DIR}" stale_name
  mkdir -p -- "${win_bin}" "${win_toolchain}/bin" "${win_toolchain}/share/blood/std-store"
  printf 'fake-blood\n' > "${win_toolchain}/bin/blood.exe"
  printf 'sysroot\n' > "${win_toolchain}/share/blood/std-store/sysroot.k2"
  for stale_name in blood.cmd bdev.cmd blood-dev.cmd keep.txt; do
    printf 'stale\n' > "${win_bin}/${stale_name}"
  done
  remove_stale_cmd_shims "${win_bin}"
  for stale_name in blood.cmd bdev.cmd blood-dev.cmd; do
    [[ ! -e "${win_bin}/${stale_name}" ]] || die "self-test: stale .cmd shim survived: ${stale_name}"
  done
  [[ -f "${win_bin}/keep.txt" ]] || die "self-test: stale-shim removal deleted keep.txt"
  INSTALL_DIR="${win_bin}"
  TOOLCHAIN_DIR="${win_toolchain}"
  printf 'stale\n' > "${win_bin}/blood.exe"
  install_windows_binary "${win_toolchain}/bin/blood.exe" "blood.exe"
  [[ "$(cat "${win_bin}/blood.exe")" == "fake-blood" ]] || die "self-test: windows binary placement wrong"
  install_windows_binary "${win_toolchain}/bin/blood.exe" "blood.exe"
  [[ "$(cat "${win_bin}/blood.exe")" == "fake-blood" ]] || die "self-test: windows binary placement not idempotent"
  install_windows_std_store
  [[ -f "${win_bin}/std-store/sysroot.k2" ]] || die "self-test: windows std-store placement lost sysroot.k2"
  install_windows_std_store
  [[ -f "${win_bin}/std-store/sysroot.k2" ]] || die "self-test: windows std-store placement not idempotent"
  remove_install_path "${win_bin}/std-store"
  [[ -f "${win_toolchain}/share/blood/std-store/sysroot.k2" ]] || die "self-test: removing placed std-store deleted the toolchain store"
  INSTALL_DIR="${saved_install_dir}"
  TOOLCHAIN_DIR="${saved_toolchain_dir}"
  printf '%s\n' 'self-test: windows exe hard-link and std-store placement ok'

  printf '%s\n' 'self-test: ok (no network)'
}

print_check() {
  local num="${VERSION_NUM:-<latest>}"
  get_release_info "${num}"
  printf 'target: %s\n' "${TARGET}"
  printf 'version: %s\n' "${VERSION_TAG:-<latest>}"
  printf 'archive: %s\n' "${ARCHIVE_NAME}"
  printf 'url: %s\n' "${ARCHIVE_URL}"
  printf 'install_dir: %s\n' "${INSTALL_DIR}"
  printf 'toolchain_dir: %s\n' "${TOOLCHAIN_DIR}"
}

main() {
  local arg
  while [[ $# -gt 0 ]]; do
    arg="$1"
    case "${arg}" in
      --version)
        [[ $# -ge 2 ]] || die "--version requires a value"
        VERSION_CLI="$2"
        shift 2
        ;;
      --version=*)
        VERSION_CLI="${arg#--version=}"
        [[ -n "${VERSION_CLI}" ]] || die "--version requires a value"
        shift
        ;;
      --install-dir)
        [[ $# -ge 2 ]] || die "--install-dir requires a value"
        INSTALL_DIR_CLI="$2"
        shift 2
        ;;
      --install-dir=*)
        INSTALL_DIR_CLI="${arg#--install-dir=}"
        [[ -n "${INSTALL_DIR_CLI}" ]] || die "--install-dir requires a value"
        shift
        ;;
      --check)
        SHOW_CHECK=1
        shift
        ;;
      --self-test)
        SHOW_SELF_TEST=1
        shift
        ;;
      -h|--help)
        SHOW_HELP=1
        shift
        ;;
      *)
        die "unknown option: ${arg} (run with --help)"
        ;;
    esac
  done

  if [[ "${SHOW_HELP}" -eq 1 ]]; then
    usage
    return 0
  fi

  SCRIPT_DIR=""
  if [[ -n "${BASH_SOURCE:-}" && "${BASH_SOURCE}" != "bash" && "${BASH_SOURCE}" != "-" ]]; then
    local src_dir
    src_dir=$(cd -- "$(dirname -- "${BASH_SOURCE}")" 2>/dev/null && pwd) || src_dir=""
    SCRIPT_DIR="${src_dir}"
  fi

  if [[ -z "${VERSION_CLI}" && -n "${BLOOD_VERSION:-}" ]]; then
    VERSION_CLI="${BLOOD_VERSION}"
  fi

  if [[ "${SHOW_SELF_TEST}" -eq 1 ]]; then
    run_self_test
    return 0
  fi

  detect_target

  if [[ "${SHOW_CHECK}" -eq 1 ]]; then
    resolve_version "check"
    resolve_install_dirs
    print_check
    return 0
  fi

  TMP_DIR=$(mktemp -d "${TMPDIR:-/tmp}/blood-install.XXXXXX") || die "mktemp failed"
  trap cleanup EXIT
  trap on_signal INT TERM

  resolve_version "install"
  resolve_install_dirs
  get_release_info "${VERSION_NUM}"

  local toolchain_bin dev_toolchain_bin=""
  if payload_layout "${TOOLCHAIN_DIR}" && [[ -x "${TOOLCHAIN_DIR}/${BIN_REL}" ]]; then
    log "blood ${VERSION_NUM} is already installed at ${TOOLCHAIN_DIR}"
  else
    local archive_path sums_path extract_dir stage_dir payload_bin staged_ver
    archive_path="${TMP_DIR}/${ARCHIVE_NAME}"
    sums_path="${TMP_DIR}/SHA256SUMS.txt"
    extract_dir="${TMP_DIR}/extract"
    log "downloading blood ${VERSION_NUM} (${TARGET}) from ${RELEASE_REPO}"
    download "${SUMS_URL}" "${sums_path}"
    download "${ARCHIVE_URL}" "${archive_path}"
    verify_sha256 "${archive_path}" "${sums_path}" "${ARCHIVE_NAME}" || die "SHA-256 verification failed for ${ARCHIVE_NAME}; refusing to extract"
    assert_archive_entries "${archive_path}" "${ARCHIVE_EXT}"
    extract_archive "${archive_path}" "${ARCHIVE_EXT}" "${extract_dir}"
    find_payload_root "${extract_dir}"
    [[ -f "${PAYLOAD_ROOT}/${BIN_REL}" ]] || die "archive is missing the blood binary"
    [[ -f "${PAYLOAD_ROOT}/std-store/sysroot.k2" || -f "${PAYLOAD_ROOT}/share/blood/std-store/sysroot.k2" ]] || die "archive is missing std-store/sysroot.k2 beside the blood binary"
    payload_bin="${PAYLOAD_ROOT}/${BIN_REL}"
    chmod 0755 "${payload_bin}" 2>/dev/null || true
    if [[ -n "${DEV_REL}" ]]; then
      chmod 0755 "${PAYLOAD_ROOT}/${DEV_REL}" 2>/dev/null || true
    fi
    staged_ver=$("${payload_bin}" --version 2>&1 | head -n 1) || die "staged blood --version failed; refusing to install"
    log "staged blood --version: ${staged_ver}"

    mkdir -p -- "${TOOLCHAIN_BASE}"
    stage_dir=$(mktemp -d "${TOOLCHAIN_BASE}/.stage-${VERSION_TAG}.XXXXXX") || die "cannot create staging dir in ${TOOLCHAIN_BASE}"
    cp -a "${PAYLOAD_ROOT}/." "${stage_dir}/"
    find "${stage_dir}" -type d -exec chmod u+w {} + 2>/dev/null || true
    chmod 0755 "${stage_dir}/${BIN_REL}" 2>/dev/null || true
    if [[ -n "${DEV_REL}" ]]; then
      chmod 0755 "${stage_dir}/${DEV_REL}" 2>/dev/null || true
    fi

    if [[ -e "${TOOLCHAIN_DIR}" || -L "${TOOLCHAIN_DIR}" ]]; then
      local old_dir
      old_dir="${TOOLCHAIN_BASE}/.old-${VERSION_TAG}.$$"
      rm -rf -- "${old_dir}"
      mv -- "${TOOLCHAIN_DIR}" "${old_dir}" || die "cannot move aside existing toolchain ${TOOLCHAIN_DIR}"
      if ! mv -- "${stage_dir}" "${TOOLCHAIN_DIR}"; then
        mv -- "${old_dir}" "${TOOLCHAIN_DIR}" 2>/dev/null || true
        die "cannot install toolchain into ${TOOLCHAIN_DIR}"
      fi
      find "${old_dir}" -type d -exec chmod u+w {} + 2>/dev/null || true
      rm -rf -- "${old_dir}"
    else
      mv -- "${stage_dir}" "${TOOLCHAIN_DIR}" || die "cannot install toolchain into ${TOOLCHAIN_DIR}"
    fi
    log "installed blood ${VERSION_NUM} toolchain at ${TOOLCHAIN_DIR}"
  fi

  toolchain_bin="${TOOLCHAIN_DIR}/${BIN_REL}"
  [[ -x "${toolchain_bin}" || -e "${toolchain_bin}" ]] || die "installed blood binary is missing: ${toolchain_bin}"
  if [[ -n "${DEV_REL}" ]]; then
    dev_toolchain_bin="${TOOLCHAIN_DIR}/${DEV_REL}"
  fi

  mkdir -p -- "${INSTALL_DIR}"
  local verify_output=""
  if [[ "${IS_WINDOWS}" -eq 1 ]]; then
    # Native spawning (CreateProcessW "blood") cannot run a .cmd shim,
    # so the install dir gets the real blood.exe: hard-linked (cp
    # fallback cross-volume / off-NTFS) beside std-store (junction or
    # copy). Stale shims and extensionless entries from earlier
    # installs are removed first.
    remove_stale_cmd_shims "${INSTALL_DIR}"
    local stale_name
    for stale_name in blood bdev blood-dev; do
      if [[ -L "${INSTALL_DIR}/${stale_name}" || -f "${INSTALL_DIR}/${stale_name}" ]]; then
        rm -f -- "${INSTALL_DIR}/${stale_name}"
      fi
    done
    install_windows_binary "${toolchain_bin}" "blood.exe"
    if [[ -n "${dev_toolchain_bin}" && -f "${dev_toolchain_bin}" ]]; then
      install_windows_binary "${dev_toolchain_bin}" "bdev.exe"
      install_windows_binary "${dev_toolchain_bin}" "blood-dev.exe"
    else
      for stale_name in bdev.exe blood-dev.exe; do
        if [[ -L "${INSTALL_DIR}/${stale_name}" || -f "${INSTALL_DIR}/${stale_name}" ]]; then
          rm -f -- "${INSTALL_DIR}/${stale_name}"
        fi
      done
    fi
    install_windows_std_store
    [[ -f "${INSTALL_DIR}/blood.exe" ]] || die "installed blood.exe is missing in ${INSTALL_DIR}"
    [[ -f "${INSTALL_DIR}/std-store/sysroot.k2" ]] || die "installed std-store/sysroot.k2 is missing in ${INSTALL_DIR}"
    verify_output=$("${INSTALL_DIR}/blood.exe" --version 2>&1 | head -n 1) || die "installed blood.exe --version failed"
  else
    install_link "blood" "${toolchain_bin}"
    if [[ -n "${dev_toolchain_bin}" && -f "${dev_toolchain_bin}" ]]; then
      install_link "blood-dev" "${dev_toolchain_bin}"
      install_link "bdev" "${dev_toolchain_bin}"
    fi
    if [[ -x "${INSTALL_DIR}/blood" || -L "${INSTALL_DIR}/blood" ]]; then
      verify_output=$("${INSTALL_DIR}/blood" --version 2>&1 | head -n 1) || die "installed blood --version failed"
    else
      die "installed blood entry point is missing in ${INSTALL_DIR}"
    fi
  fi
  log "blood --version: ${verify_output}"
  printf 'blood %s installed to %s (toolchain: %s)\n' "${VERSION_NUM}" "${INSTALL_DIR}" "${TOOLCHAIN_DIR}"

  case ":${PATH:-}:" in
    *":${INSTALL_DIR}:"*) ;;
    *)
      printf '\nAdd blood to your PATH:\n  export PATH="%s:$PATH"\n' "${INSTALL_DIR}"
      ;;
  esac
}

main "$@"
