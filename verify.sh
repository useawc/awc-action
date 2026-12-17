#!/usr/bin/env bash
set -euo pipefail

# Default public Option 2 release download base URL (HTTPS only).
DEFAULT_RELEASE_BASE_URL='https://github.com/useawc/awc/releases/download'
MAX_SUMMARY_BYTES=65536
MAX_MANIFEST_BYTES=1048576
MAX_ARCHIVE_BYTES=268435456
DL_DIR=''

cleanup() {
  if [[ -n "$DL_DIR" && -d "$DL_DIR" ]]; then
    rm -rf "$DL_DIR"
  fi
}
trap cleanup EXIT

has_control_chars() {
  local val="$1"
  if [[ "$val" == *$'\n'* || "$val" == *$'\r'* ]]; then
    return 0
  fi
  local bad_count
  bad_count="$(printf '%s' "$val" | LC_ALL=C tr -cd '\001-\037\177' | wc -c | tr -d '[:space:]')"
  [[ "$bad_count" -gt 0 ]]
}

trim_ascii_spaces() {
  local s="$1"
  s="${s#"${s%%[! ]*}"}"
  s="${s%"${s##*[! ]}"}"
  printf '%s' "$s"
}

# Match Go's isValidHTTPBearerToken: printable non-space 7-bit ASCII (0x21..0x7e).
is_valid_bearer_token() {
  local tok="$1"
  if [[ -z "$tok" ]] || has_control_chars "$tok"; then
    return 1
  fi
  local bad_count
  bad_count="$(printf '%s' "$tok" | LC_ALL=C tr -d '!-~' | wc -c | tr -d '[:space:]')"
  [[ "$bad_count" -eq 0 ]]
}

require_bool() {
  local name="$1"
  local val="$2"
  case "$val" in
    true|false) ;;
    *)
      echo "Invalid boolean value for ${name}: expected true or false." >&2
      exit 2
      ;;
  esac
}

require_hash_tool() {
  if command -v sha256sum >/dev/null 2>&1 || command -v shasum >/dev/null 2>&1; then
    return 0
  fi
  echo 'AWC requires sha256sum or shasum to verify binary integrity.' >&2
  exit 2
}

sha256_file() {
  local target="$1"
  if [[ ! -f "$target" || -L "$target" ]]; then
    echo 'Refusing to hash missing or symlinked file.' >&2
    return 2
  fi
  local out=''
  if command -v sha256sum >/dev/null 2>&1; then
    if ! out="$(sha256sum < "$target")"; then
      echo 'sha256sum failed while verifying integrity.' >&2
      return 2
    fi
  elif command -v shasum >/dev/null 2>&1; then
    if ! out="$(shasum -a 256 < "$target")"; then
      echo 'shasum failed while verifying integrity.' >&2
      return 2
    fi
  else
    echo 'AWC requires sha256sum or shasum to verify binary integrity.' >&2
    return 2
  fi
  local digest="${out%%[[:space:]]*}"
  local hex64_re='^[a-f0-9]{64}$'
  if [[ ! "$digest" =~ $hex64_re ]]; then
    echo 'Failed to compute a valid 64-hex SHA-256 digest.' >&2
    return 2
  fi
  printf '%s\n' "$digest"
}

validate_https_base_url() {
  local raw="$1"
  if [[ -z "$raw" ]] || has_control_chars "$raw"; then
    echo 'AWC release-base-url must be a non-empty HTTPS URL without control characters.' >&2
    exit 2
  fi
  while [[ "$raw" == */ ]]; do
    raw="${raw%/}"
  done
  local https_re='^https://[A-Za-z0-9.-]+(:[0-9]{1,5})?(/[A-Za-z0-9._-]+)*$'
  if [[ ! "$raw" =~ $https_re ]]; then
    echo 'AWC release-base-url must be a clean https:// URL without credentials, query, or fragment.' >&2
    exit 2
  fi
  if [[ "/${raw}/" == *"/../"* || "/${raw}/" == *"/./"* ]]; then
    echo 'AWC release-base-url must not contain path traversal segments.' >&2
    exit 2
  fi
  local without_scheme="${raw#https://}"
  local host_port="${without_scheme%%/*}"
  local host="${host_port%%:*}"
  local host_re='^[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)*$'
  if [[ ! "$host" =~ $host_re ]]; then
    echo 'AWC release-base-url has an invalid hostname.' >&2
    exit 2
  fi
  printf '%s\n' "$raw"
}

download_https() {
  local url="$1"
  local dest="$2"
  local max_bytes="$3"
  local url_re='^https://[A-Za-z0-9.-]+(:[0-9]{1,5})?(/[A-Za-z0-9._-]+)+$'
  if has_control_chars "$url" || [[ ! "$url" =~ $url_re ]] || [[ "/${url}/" == *"/../"* || "/${url}/" == *"/./"* ]]; then
    echo 'Refusing non-HTTPS or malformed download URL.' >&2
    exit 2
  fi
  # Pass -q first so curl ignores ambient ~/.curlrc or $CURL_HOME/.curlrc.
  if ! env -u AWC_GITHUB_TOKEN -u GITHUB_TOKEN curl -q \
    --proto '=https' \
    --proto-redir '=https' \
    --tlsv1.2 \
    --max-filesize "$max_bytes" \
    --fail \
    --silent \
    --show-error \
    --location \
    --max-redirs 5 \
    --connect-timeout 15 \
    --max-time 60 \
    --output "$dest" \
    "$url"; then
    rm -f "$dest"
    echo 'Failed to download pinned AWC release artifact over HTTPS.' >&2
    exit 2
  fi
  local actual_size
  actual_size="$(wc -c < "$dest" | tr -d '[:space:]')"
  if [[ "$actual_size" -gt "$max_bytes" ]]; then
    rm -f "$dest"
    echo "Downloaded AWC release artifact exceeds maximum size limit (${max_bytes} bytes)." >&2
    exit 2
  fi
}

detect_target_platform() {
  local raw_os raw_arch os_name arch_name platform
  raw_os="$(uname -s)"
  raw_arch="$(uname -m)"
  case "$raw_os" in
    Linux) os_name='linux' ;;
    Darwin) os_name='darwin' ;;
    *)
      echo "Unsupported operating system for AWC release download: ${raw_os}" >&2
      exit 2
      ;;
  esac
  case "$raw_arch" in
    x86_64|amd64) arch_name='amd64' ;;
    arm64|aarch64) arch_name='arm64' ;;
    *)
      echo "Unsupported CPU architecture for AWC release download: ${raw_arch}" >&2
      exit 2
      ;;
  esac
  platform="${os_name}_${arch_name}"
  case "$platform" in
    linux_amd64|linux_arm64|darwin_arm64|darwin_amd64) ;;
    *)
      echo "Unsupported platform for AWC release download: ${platform}" >&2
      exit 2
      ;;
  esac
  printf '%s %s\n' "$os_name" "$arch_name"
}

validate_tar_single_regular_binary() {
  local archive_path="$1"
  local binary_name="$2"
  local entry_count listing_count tar_entries tar_listing
  # Count lines directly without command-substitution newline stripping.
  if ! entry_count="$(tar -tzf "$archive_path" | wc -l | tr -d '[:space:]')"; then
    echo 'Failed to inspect AWC release archive.' >&2
    exit 2
  fi
  if [[ "$entry_count" -ne 1 ]]; then
    echo 'AWC release archive must contain exactly one binary entry.' >&2
    exit 2
  fi
  if ! listing_count="$(tar -tvzf "$archive_path" | wc -l | tr -d '[:space:]')"; then
    echo 'Failed to inspect AWC release archive listing.' >&2
    exit 2
  fi
  if [[ "$listing_count" -ne 1 ]]; then
    echo 'AWC release archive listing must contain exactly one entry.' >&2
    exit 2
  fi
  if ! tar_entries="$(tar -tzf "$archive_path")"; then
    echo 'Failed to read AWC release archive entry name.' >&2
    exit 2
  fi
  case "$tar_entries" in
    "$binary_name"|"./$binary_name") ;;
    *)
      echo 'AWC release archive contains an unexpected or unsafe entry path.' >&2
      exit 2
      ;;
  esac
  if ! tar_listing="$(tar -tvzf "$archive_path")"; then
    echo 'Failed to inspect AWC release archive permissions.' >&2
    exit 2
  fi
  if [[ "$tar_listing" != -* ]]; then
    echo 'AWC release archive entry must be a regular file.' >&2
    exit 2
  fi
  case "$tar_listing" in
    *" -> "*|*" link to "*)
      echo 'AWC release archive entry must not be a symlink or hardlink.' >&2
      exit 2
      ;;
  esac
}

extract_tar_binary() {
  local archive_path="$1"
  local extract_dir="$2"
  local tar_ver
  tar_ver="$(tar --version 2>/dev/null || true)"
  case "$tar_ver" in
    *"GNU tar"*|*"gnu tar"*)
      (umask 0177 && tar --no-same-owner --no-same-permissions -xzf "$archive_path" -C "$extract_dir")
      ;;
    *)
      (umask 0177 && tar -o -xzf "$archive_path" -C "$extract_dir")
      ;;
  esac
}

write_github_output() {
  local key="$1"
  local val="$2"
  if [[ -z "${GITHUB_OUTPUT:-}" ]]; then
    return 0
  fi
  local key_re='^[a-z][a-z0-9_]*$'
  if [[ ! "$key" =~ $key_re ]]; then
    echo "Invalid GITHUB_OUTPUT key: ${key}" >&2
    exit 2
  fi
  if has_control_chars "$val"; then
    echo "Refusing unsafe control characters or newlines in GITHUB_OUTPUT field ${key}." >&2
    exit 2
  fi
  if [[ -L "$GITHUB_OUTPUT" ]]; then
    echo 'Refusing symlink GITHUB_OUTPUT target.' >&2
    exit 2
  fi
  printf '%s=%s\n' "$key" "$val" >> "$GITHUB_OUTPUT"
}

# Return the largest byte offset <= $limit that does not split a multi-byte UTF-8 sequence.
utf8_safe_prefix_bytes() {
  local file="$1"
  local limit="$2"
  if [[ "$limit" -le 0 ]]; then
    printf '0\n'
    return 0
  fi
  local tail_bytes=()
  local byte_val
  for byte_val in $(head -c "$limit" "$file" | tail -c 4 | od -An -tu1); do
    tail_bytes+=("$byte_val")
  done
  local count="${#tail_bytes[@]}"
  if [[ "$count" -eq 0 ]]; then
    printf '0\n'
    return 0
  fi
  local last_idx=$((count - 1))
  local last_byte="${tail_bytes[$last_idx]}"
  if [[ "$last_byte" -lt 128 ]]; then
    printf '%s\n' "$limit"
    return 0
  fi
  local idx="$last_idx"
  while [[ "$idx" -gt 0 && "${tail_bytes[$idx]}" -ge 128 && "${tail_bytes[$idx]}" -le 191 ]]; do
    idx=$((idx - 1))
  done
  local lead="${tail_bytes[$idx]}"
  local seen=$((count - idx))
  local needed=0
  if [[ "$lead" -ge 192 && "$lead" -le 223 ]]; then
    needed=2
  elif [[ "$lead" -ge 224 && "$lead" -le 239 ]]; then
    needed=3
  elif [[ "$lead" -ge 240 && "$lead" -le 247 ]]; then
    needed=4
  else
    printf '%s\n' "$((limit - seen))"
    return 0
  fi
  if [[ "$seen" -ge "$needed" ]]; then
    printf '%s\n' "$limit"
  else
    printf '%s\n' "$((limit - seen))"
  fi
}

write_bounded_summary() {
  local markdown_file="$1"
  local status="$2"
  local strict_ready="$3"
  local summary_target="${GITHUB_STEP_SUMMARY:-}"
  if [[ "$write_summary" != true || -z "$summary_target" ]]; then
    return 0
  fi
  if has_control_chars "$summary_target" || [[ -L "$summary_target" ]]; then
    echo 'Refusing unsafe or symlinked GITHUB_STEP_SUMMARY path.' >&2
    exit 2
  fi
  local summary_size
  summary_size="$(wc -c < "$markdown_file" | tr -d '[:space:]')"
  if [[ "$summary_size" -eq 0 ]]; then
    printf 'AWC PR Acceptance Report status: `%s` (strict_ready=%s)\n' "$status" "$strict_ready" >> "$summary_target"
    return 0
  fi
  if [[ "$summary_size" -le "$MAX_SUMMARY_BYTES" ]]; then
    cat "$markdown_file" >> "$summary_target"
    if [[ "$summary_size" -lt "$MAX_SUMMARY_BYTES" ]]; then
      if [[ "$(tail -c 1 "$markdown_file" | wc -l | tr -d '[:space:]')" -eq 0 ]]; then
        printf '\n' >> "$summary_target"
      fi
    fi
  else
    local trunc_notice notice_len keep_bytes safe_keep_bytes
    trunc_notice=$'\n\n_[AWC PR Acceptance Report truncated to 64 KiB for GITHUB_STEP_SUMMARY.]_\n'
    notice_len="$(LC_ALL=C printf '%s' "$trunc_notice" | wc -c | tr -d '[:space:]')"
    keep_bytes=$((MAX_SUMMARY_BYTES - notice_len))
    safe_keep_bytes="$(utf8_safe_prefix_bytes "$markdown_file" "$keep_bytes")"
    if [[ "$safe_keep_bytes" -gt 0 ]]; then
      head -c "$safe_keep_bytes" "$markdown_file" >> "$summary_target"
    fi
    printf '%s' "$trunc_notice" >> "$summary_target"
  fi
}

# Validate required tooling and core control inputs first (fail closed).
if ! command -v jq >/dev/null 2>&1; then
  echo 'AWC requires jq to parse verification reports.' >&2
  exit 2
fi
require_hash_tool

live_read="${AWC_PR_LIVE_READ:-true}"
require_strict="${AWC_REQUIRE_STRICT:-false}"
write_summary="${AWC_WRITE_SUMMARY:-true}"
allow_unsigned_dry_run="${AWC_ALLOW_UNSIGNED_DRY_RUN:-false}"
require_bool 'live-read' "$live_read"
require_bool 'require-strict' "$require_strict"
require_bool 'write-summary' "$write_summary"
require_bool 'allow-unsigned-dry-run' "$allow_unsigned_dry_run"

raw_awc_token=''
if [[ -n "${AWC_GITHUB_TOKEN:-}" ]]; then
  if has_control_chars "$AWC_GITHUB_TOKEN"; then
    echo 'Invalid control characters in github-token.' >&2
    exit 2
  fi
  raw_awc_token="$AWC_GITHUB_TOKEN"
  trimmed_awc_token="$(trim_ascii_spaces "$AWC_GITHUB_TOKEN")"
  if ! is_valid_bearer_token "$trimmed_awc_token"; then
    echo 'Invalid github-token: must contain only printable non-whitespace ASCII characters.' >&2
    exit 2
  fi
  AWC_GITHUB_TOKEN="$trimmed_awc_token"
  export AWC_GITHUB_TOKEN
else
  unset AWC_GITHUB_TOKEN
fi

temp_base="${RUNNER_TEMP:-/tmp}"
if [[ -z "$temp_base" ]] || has_control_chars "$temp_base" || [[ ! -d "$temp_base" ]]; then
  echo 'Invalid RUNNER_TEMP directory.' >&2
  exit 2
fi
if ! temp_base="$(cd "$temp_base" 2>/dev/null && pwd -P)"; then
  echo 'Unable to resolve RUNNER_TEMP directory.' >&2
  exit 2
fi
if [[ -z "$temp_base" ]] || has_control_chars "$temp_base"; then
  echo 'Resolved RUNNER_TEMP directory contains unsafe characters.' >&2
  exit 2
fi

if [[ -n "${GITHUB_OUTPUT:-}" ]]; then
  if has_control_chars "$GITHUB_OUTPUT" || [[ -L "$GITHUB_OUTPUT" ]]; then
    echo 'Invalid or symlinked GITHUB_OUTPUT path.' >&2
    exit 2
  fi
  if [[ "$GITHUB_OUTPUT" != /* ]]; then
    GITHUB_OUTPUT="$(pwd -P)/${GITHUB_OUTPUT}"
  fi
fi

if [[ -n "${GITHUB_STEP_SUMMARY:-}" && "$write_summary" == true ]]; then
  if has_control_chars "$GITHUB_STEP_SUMMARY" || [[ -L "$GITHUB_STEP_SUMMARY" ]]; then
    echo 'Invalid or symlinked GITHUB_STEP_SUMMARY path.' >&2
    exit 2
  fi
  if [[ "$GITHUB_STEP_SUMMARY" != /* ]]; then
    GITHUB_STEP_SUMMARY="$(pwd -P)/${GITHUB_STEP_SUMMARY}"
  fi
fi

if [[ -z "${AWC_CHECKOUT:-}" ]] || has_control_chars "$AWC_CHECKOUT" || [[ ! -d "$AWC_CHECKOUT" ]]; then
  echo 'AWC requires a valid checkout directory.' >&2
  exit 2
fi

if [[ -z "${AWC_EVENT_FILE:-}" ]] || has_control_chars "$AWC_EVENT_FILE"; then
  echo 'AWC requires a valid pull_request event file path.' >&2
  exit 2
fi
if [[ "$AWC_EVENT_FILE" != /* && -f "$AWC_EVENT_FILE" ]]; then
  AWC_EVENT_FILE="$(pwd -P)/${AWC_EVENT_FILE}"
fi

hex64_re='^[a-f0-9]{64}$'
awc_bin=''

if [[ -n "${AWC_BIN:-}" ]]; then
  # Mode 1: Pinned local pre-installed binary override.
  if has_control_chars "$AWC_BIN" || [[ "$AWC_BIN" != /* || ! -f "$AWC_BIN" || -L "$AWC_BIN" || ! -x "$AWC_BIN" || ! "${AWC_BINARY_SHA256:-}" =~ $hex64_re ]]; then
    echo 'AWC requires a pinned installed binary.' >&2
    exit 2
  fi
  observed="$(sha256_file "$AWC_BIN")"
  if [[ "$observed" != "$AWC_BINARY_SHA256" ]]; then
    echo 'The installed AWC binary hash differs from the selected build.' >&2
    exit 2
  fi
  awc_bin="$AWC_BIN"
else
  # Mode 2: HTTPS-only pinned binary auto-download.
  if ! command -v curl >/dev/null 2>&1 || ! command -v tar >/dev/null 2>&1; then
    echo 'AWC auto-download requires curl and tar.' >&2
    exit 2
  fi
  raw_version="${AWC_VERSION:-}"
  version_re='^v?[0-9]+\.[0-9]+\.[0-9]+(-[0-9A-Za-z-]+(\.[0-9A-Za-z-]+)*)?$'
  if [[ -z "$raw_version" ]] || has_control_chars "$raw_version" || [[ ! "$raw_version" =~ $version_re ]] || [[ "$raw_version" == *'..'* ]]; then
    echo 'AWC requires a pinned semver awc-version (or awc-path + awc-sha256).' >&2
    exit 2
  fi
  release_tag="v${raw_version#v}"
  release_version="${release_tag#v}"

  release_base_url="$(validate_https_base_url "${AWC_RELEASE_BASE_URL:-$DEFAULT_RELEASE_BASE_URL}")"

  manifest_pin="${AWC_MANIFEST_SHA256:-}"
  binary_pin="${AWC_BINARY_SHA256:-}"
  if [[ -n "$manifest_pin" && ! "$manifest_pin" =~ $hex64_re ]]; then
    echo 'AWC manifest-sha256 must be 64 lowercase hex characters.' >&2
    exit 2
  fi
  if [[ -n "$binary_pin" && ! "$binary_pin" =~ $hex64_re ]]; then
    echo 'AWC awc-sha256 must be 64 lowercase hex characters.' >&2
    exit 2
  fi
  if [[ -z "$manifest_pin" && -z "$binary_pin" ]]; then
    echo 'Refusing unpinned AWC download: provide manifest-sha256 or awc-sha256.' >&2
    exit 2
  fi

  platform_pair="$(detect_target_platform)"
  read -r target_os target_arch <<< "$platform_pair"

  DL_DIR="$(mktemp -d "${temp_base%/}/awc-release-dl.XXXXXX")"
  extract_dir="$DL_DIR/extract"
  mkdir -p "$extract_dir"

  archive_name="awc_${release_version}_${target_os}_${target_arch}.tar.gz"
  binary_name='awc'
  expected_archive_sha=''
  expected_binary_sha="$binary_pin"

  if [[ -n "$manifest_pin" ]]; then
    manifest_path="$DL_DIR/release-manifest.json"
    download_https "${release_base_url}/${release_tag}/release-manifest.json" "$manifest_path" "$MAX_MANIFEST_BYTES"
    observed_manifest="$(sha256_file "$manifest_path")"
    if [[ "$observed_manifest" != "$manifest_pin" ]]; then
      echo 'The downloaded release-manifest.json SHA-256 differs from manifest-sha256.' >&2
      exit 2
    fi
    if ! jq -e \
      --arg tag "$release_tag" \
      --arg ver "$release_version" \
      --arg os "$target_os" \
      --arg arch "$target_arch" \
      --arg allow_unsigned "$allow_unsigned_dry_run" '
      type == "object" and
      .schema_version == "1" and
      .tag == $tag and
      .version == $ver and
      .license_boundary == "option_2_free_signed_binary_apache2_wrapper" and
      ([.assets[]? | select(.os == $os and .arch == $arch)] | length) == 1 and
      (
        def valid_bundle:
          (type == "string") and
          (contains("..") | not) and
          test("^[A-Za-z0-9][A-Za-z0-9._-]{0,160}\\.sigstore\\.json$");
        def valid_oidc:
          (.certificate_oidc_issuer == "https://token.actions.githubusercontent.com") and
          ((.certificate_identity | type) == "string") and
          ((.certificate_identity | length) <= 256) and
          (.certificate_identity | contains("..") | not) and
          (.certificate_identity | test("^https://github\\.com/useawc/[A-Za-z0-9._-]+/\\.github/workflows/release-cli\\.yml@refs/tags/[A-Za-z0-9][A-Za-z0-9._-]*$")) and
          (.certificate_identity | endswith("@refs/tags/" + $tag));
        (.assets[] | select(.os == $os and .arch == $arch)) as $a |
        if .signing_state == "signed_release" then
          ($a.signing | type) == "object" and
          $a.signing.status == "signed" and
          (.manifest_signing | type) == "object" and
          (.manifest_signing.bundle | valid_bundle) and
          (.manifest_signing | valid_oidc) and
          (if $os == "darwin" then
             ($a.signing.apple_notarization | type) == "object" and
             $a.signing.apple_notarization.developer_id_signed == true and
             $a.signing.apple_notarization.notarized == true
           else
             ($a.signing.cosign | type) == "object" and
             ($a.signing.cosign.bundle | valid_bundle) and
             ($a.signing.cosign.bundle_sha256 | type) == "string" and
             ($a.signing.cosign.bundle_sha256 | test("^[a-f0-9]{64}$")) and
             ($a.signing.cosign | valid_oidc)
           end)
        elif .signing_state == "cosign_signed_release" then
          ($a.signing | type) == "object" and
          $a.signing.status == "signed" and
          (.manifest_signing | type) == "object" and
          (.manifest_signing.bundle | valid_bundle) and
          (.manifest_signing | valid_oidc) and
          ($a.signing.cosign | type) == "object" and
          ($a.signing.cosign.bundle | valid_bundle) and
          ($a.signing.cosign.bundle_sha256 | type) == "string" and
          ($a.signing.cosign.bundle_sha256 | test("^[a-f0-9]{64}$")) and
          ($a.signing.cosign | valid_oidc) and
          (if $os == "darwin" then
             ($a.signing.apple_notarization | type) == "object" and
             $a.signing.apple_notarization.developer_id_signed == false and
             $a.signing.apple_notarization.notarized == false
           else
             ($a.signing | has("apple_notarization") | not)
           end)
        elif $allow_unsigned == "true" and .signing_state == "unsigned_dry_run" then
          ($a.signing | type) == "object" and
          $a.signing.status == "unsigned_dry_run"
        else
          false
        end
      )
    ' "$manifest_path" >/dev/null 2>&1; then
      echo 'The verified release-manifest.json is invalid, unsigned without explicit opt-in, or missing the current platform asset.' >&2
      exit 2
    fi
    archive_name="$(jq -r --arg os "$target_os" --arg arch "$target_arch" '.assets[] | select(.os == $os and .arch == $arch) | .archive' "$manifest_path")"
    binary_name="$(jq -r --arg os "$target_os" --arg arch "$target_arch" '.assets[] | select(.os == $os and .arch == $arch) | .binary' "$manifest_path")"
    expected_archive_sha="$(jq -r --arg os "$target_os" --arg arch "$target_arch" '.assets[] | select(.os == $os and .arch == $arch) | .sha256' "$manifest_path")"
    expected_binary_sha="$(jq -r --arg os "$target_os" --arg arch "$target_arch" '.assets[] | select(.os == $os and .arch == $arch) | .binary_sha256' "$manifest_path")"

    archive_re='^[A-Za-z0-9][A-Za-z0-9._-]{0,127}\.tar\.gz$'
    if [[ ! "$archive_name" =~ $archive_re || "$archive_name" == *'..'* ]]; then
      echo 'Invalid archive filename in release-manifest.json.' >&2
      exit 2
    fi
    if [[ "$binary_name" != 'awc' ]]; then
      echo 'Unexpected binary name in release-manifest.json.' >&2
      exit 2
    fi
    if [[ ! "$expected_archive_sha" =~ $hex64_re || ! "$expected_binary_sha" =~ $hex64_re ]]; then
      echo 'Invalid asset SHA-256 metadata in release-manifest.json.' >&2
      exit 2
    fi
    if [[ -n "$binary_pin" && "$binary_pin" != "$expected_binary_sha" ]]; then
      echo 'The provided awc-sha256 conflicts with release-manifest.json binary_sha256.' >&2
      exit 2
    fi
  fi

  archive_path="$DL_DIR/$archive_name"
  download_https "${release_base_url}/${release_tag}/${archive_name}" "$archive_path" "$MAX_ARCHIVE_BYTES"

  if [[ -n "$expected_archive_sha" ]]; then
    observed_archive="$(sha256_file "$archive_path")"
    if [[ "$observed_archive" != "$expected_archive_sha" ]]; then
      echo 'The downloaded AWC archive hash differs from release-manifest.json.' >&2
      exit 2
    fi
  fi

  validate_tar_single_regular_binary "$archive_path" "$binary_name"
  extract_tar_binary "$archive_path" "$extract_dir"
  extracted_bin="$extract_dir/$binary_name"
  if [[ ! -f "$extracted_bin" || -L "$extracted_bin" ]]; then
    echo 'Extracted AWC binary is missing or not a regular file.' >&2
    exit 2
  fi
  chmod 0600 "$extracted_bin"

  observed_bin="$(sha256_file "$extracted_bin")"
  if [[ "$observed_bin" != "$expected_binary_sha" ]]; then
    echo 'The extracted AWC binary hash differs from the pinned SHA-256.' >&2
    exit 2
  fi
  chmod 0755 "$extracted_bin"
  awc_bin="$extracted_bin"
fi

cd "$AWC_CHECKOUT"
if [[ ! -f "$AWC_EVENT_FILE" ]]; then
  echo 'AWC pull_request event file does not exist.' >&2
  exit 2
fi

args=(verify --pr "$AWC_EVENT_FILE" --json)
if [[ "$live_read" == true ]]; then
  args+=(--pr-live-read)
fi
if [[ "$require_strict" == true ]]; then
  args+=(--require-strict)
fi
if [[ -z "${AWC_TRUSTED_HEAD:-}" ]]; then
  args+=(--dry-run)
else
  head_re='^[a-f0-9]{40}$'
  if ! head="$(git -c core.fsmonitor=false rev-parse --verify HEAD 2>/dev/null)"; then
    echo 'Unable to resolve checkout git HEAD for trusted-head verification.' >&2
    exit 3
  fi
  if [[ ! "$AWC_TRUSTED_HEAD" =~ $head_re || "$head" != "$AWC_TRUSTED_HEAD" ]]; then
    echo 'The checkout differs from the separately authorized head.' >&2
    exit 3
  fi
fi

report_dir="$(mktemp -d "${temp_base%/}/awc-pr-acceptance.XXXXXX")"
if has_control_chars "$report_dir"; then
  echo 'Refusing unsafe characters in report directory path.' >&2
  exit 2
fi

exit_code=0
"$awc_bin" "${args[@]}" > "$report_dir/report.json" || exit_code=$?

if [[ ! -s "$report_dir/report.json" ]] || ! jq -e 'type == "object"' "$report_dir/report.json" >/dev/null 2>&1; then
  rm -f "$report_dir/report.json"
  echo "AWC failed to produce a valid JSON report (CLI exit ${exit_code})." >&2
  exit 2
fi

# Atomically scrub all string values inside report.json BEFORE exposing outputs.json or report.md.
scrubbed_json="$report_dir/report.json.scrub.tmp"
if ! env AWC_REDACT_RAW_TOKEN="$raw_awc_token" jq '
  def trim_ws: gsub("^\\s+|\\s+$"; "");
  def redact_lit($v):
    if ($v | length) > 0 then split($v) | join("[REDACTED]") else . end;
  def scrub_str:
    redact_lit($ENV.AWC_GITHUB_TOKEN // "")
    | redact_lit($ENV.AWC_REDACT_RAW_TOKEN // "")
    | redact_lit(($ENV.AWC_REDACT_RAW_TOKEN // "") | trim_ws)
    | redact_lit($ENV.GITHUB_TOKEN // "")
    | redact_lit(($ENV.GITHUB_TOKEN // "") | trim_ws)
    | gsub("gh[pousr]_[A-Za-z0-9_]{12,}|github_pat_[A-Za-z0-9_]{16,}"; "[REDACTED]")
    | gsub("(?i)(?<p>\\bBearer\\s+)[A-Za-z0-9._~+/=-]+"; "\(.p)[REDACTED]");
  walk(if type == "string" then scrub_str else . end)
' "$report_dir/report.json" > "$scrubbed_json"; then
  rm -f "$scrubbed_json" "$report_dir/report.json"
  echo 'Failed to scrub AWC JSON report.' >&2
  exit 2
fi
mv "$scrubbed_json" "$report_dir/report.json"

has_pr_report="$(jq -r 'if (.pr_acceptance_report | type) == "object" then "true" else "false" end' "$report_dir/report.json")"

raw_status="$(jq -r '
  if (.pr_acceptance_report | type) == "object" and (.pr_acceptance_report.status | type) == "string" then
    .pr_acceptance_report.status
  elif (.status | type) == "string" then
    .status
  else
    ""
  end
' "$report_dir/report.json")"

if [[ -z "$raw_status" ]]; then
  echo "AWC JSON report is missing a valid status field (CLI exit ${exit_code})." >&2
  exit 2
fi
if has_control_chars "$raw_status"; then
  echo 'Refusing unsafe control characters or newlines in AWC report status.' >&2
  exit 2
fi

case "$raw_status" in
  preview|running|gated|blocked|failed|stale|complete|invalid|invalid_config|cancelled|advisory_would_block)
    status="$raw_status"
    ;;
  *)
    status='failed'
    ;;
esac

strict_ready_type="$(jq -r '
  if (.pr_acceptance_report | type) == "object" and (.pr_acceptance_report | has("strict_ready")) then
    (.pr_acceptance_report.strict_ready | type)
  else
    "null"
  end
' "$report_dir/report.json")"

case "$strict_ready_type" in
  boolean)
    strict_ready="$(jq -r '.pr_acceptance_report.strict_ready | tostring' "$report_dir/report.json")"
    ;;
  null)
    strict_ready='false'
    ;;
  *)
    echo 'Refusing non-boolean strict_ready value in AWC report.' >&2
    exit 2
    ;;
esac

if [[ "$status" != complete ]]; then
  strict_ready='false'
fi

jq -r '
  if (.pr_acceptance_report | type) == "object" and (.pr_acceptance_report.markdown | type) == "string" then
    .pr_acceptance_report.markdown
  elif (.summary | type) == "string" then
    .summary
  else
    ""
  end
' "$report_dir/report.json" > "$report_dir/report.md"

json_out="$report_dir/report.json"
md_out="$report_dir/report.md"

if has_control_chars "$json_out" || has_control_chars "$md_out" || has_control_chars "$status" || has_control_chars "$strict_ready"; then
  echo 'Refusing unsafe characters in Action outputs.' >&2
  exit 2
fi

write_github_output 'json' "$json_out"
write_github_output 'markdown' "$md_out"
write_github_output 'status' "$status"
write_github_output 'strict_ready' "$strict_ready"

write_bounded_summary "$md_out" "$status" "$strict_ready"

echo "AWC shadow verification status ${status} (CLI exit ${exit_code}, strict_ready=${strict_ready})."

# Never mask CLI configuration, operational, or cancellation failures as exit 0.
case "$status" in
  invalid|invalid_config|failed|cancelled)
    if [[ "$exit_code" -ne 0 ]]; then
      echo "AWC verification failed with status ${status} (CLI exit ${exit_code})." >&2
      exit "$exit_code"
    fi
    if [[ "$status" == invalid || "$status" == invalid_config ]]; then
      echo "AWC verification reported ${status}." >&2
      exit 2
    elif [[ "$status" == cancelled ]]; then
      echo 'AWC verification was cancelled.' >&2
      exit 4
    else
      echo 'AWC verification failed.' >&2
      exit 1
    fi
    ;;
esac
if [[ "$has_pr_report" != true && "$exit_code" -ne 0 ]]; then
  echo "AWC exited ${exit_code} without producing a PR acceptance report." >&2
  exit "$exit_code"
fi

if [[ "$require_strict" == true && "$strict_ready" != true ]]; then
  echo 'AWC strict verification requested but the report is not strict_ready.' >&2
  exit 3
fi
