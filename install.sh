#!/usr/bin/env bash

set -euo pipefail

normalize_arch() {
  case "$1" in
    x86_64)
      printf 'amd64\n'
      ;;
    aarch64 | arm64)
      printf 'arm64\n'
      ;;
    *)
      printf 'unsupported architecture: %s\n' "$1" >&2
      return 1
      ;;
  esac
}

archive_name() {
  local version="${1#v}"
  local arch="$2"

  printf 'logsmith-connector_%s_linux_%s.tar.gz\n' "$version" "$arch"
}

systemd_quote() {
  local value="$1"

  value="${value//\\/\\\\}"
  value="${value//\"/\\\"}"
  printf '"%s"\n' "$value"
}

systemd_unit() {
  cat <<'EOF'
[Unit]
Description=Logsmith Connector
Wants=network-online.target
After=network-online.target

[Service]
Type=simple
User=logsmith-connector
Group=logsmith-connector
EnvironmentFile=/etc/logsmith-connector.env
ExecStart=/usr/local/bin/logsmith-connector
Restart=on-failure
RestartSec=5s
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=strict
ProtectHome=true
ProtectKernelTunables=true
ProtectKernelModules=true
ProtectControlGroups=true
RestrictSUIDSGID=true
LockPersonality=true

[Install]
WantedBy=multi-user.target
EOF
}

die() {
  printf 'error: %s\n' "$*" >&2
  return 1
}

require_command() {
  if ! command -v "$1" >/dev/null 2>&1; then
    die "required command not found: $1"
  fi
}

is_root() {
  ((EUID == 0))
}

require_active_systemd() {
  local state

  state="$(systemctl is-system-running 2>/dev/null)" || true
  case "$state" in
    running | degraded)
      ;;
    *)
      die "systemd is not running (state: ${state:-unknown})"
      return 1
      ;;
  esac
}

curl_https() {
  curl --proto '=https' --proto-redir '=https' "$@"
}

release_tag_from_url() {
  local url="${1%/}"
  local prefix='https://github.com/logsmith-ai/logsmith-connector/releases/tag/'
  local tag

  if [[ "$url" != "$prefix"* ]]; then
    die "latest release redirected to an unexpected URL: $1"
    return 1
  fi

  tag="${url#"$prefix"}"
  if [[ ! "$tag" =~ ^v?[0-9][0-9A-Za-z._+-]*$ ]]; then
    die "latest release URL does not contain a valid stable tag: $1"
    return 1
  fi

  printf '%s\n' "$tag"
}

validate_service_account() {
  local uid
  local groups

  uid="$(id -u logsmith-connector)" || {
    die "could not determine the logsmith-connector UID"
    return 1
  }
  if [[ ! "$uid" =~ ^[0-9]+$ || "$uid" == 0 ]]; then
    die "existing logsmith-connector account must have a nonzero UID"
    return 1
  fi

  groups="$(id -Gn logsmith-connector)" || {
    die "could not determine the logsmith-connector groups"
    return 1
  }
  if [[ " $groups " != *" logsmith-connector "* ]]; then
    die "existing logsmith-connector account must belong to the logsmith-connector group"
    return 1
  fi
}

ensure_service_account() {
  if id -u logsmith-connector >/dev/null 2>&1; then
    validate_service_account
    return
  fi

  useradd --system --user-group --no-create-home \
    --home-dir /nonexistent --shell /usr/sbin/nologin logsmith-connector
}

select_checksum_line() {
  local checksums_file="$1"
  local expected_archive="$2"
  local line checksum remainder
  local selected=''
  local match_count=0

  while IFS= read -r line; do
    checksum="${line%% *}"
    remainder="${line#"$checksum"}"
    if [[ "$checksum" =~ ^[0-9a-fA-F]{64}$ ]] &&
      { [[ "$remainder" == "  $expected_archive" ]] ||
        [[ "$remainder" == " *$expected_archive" ]]; }; then
      selected="$line"
      ((match_count += 1))
    fi
  done <"$checksums_file"

  if ((match_count != 1)); then
    die "expected exactly one checksum for $expected_archive, found $match_count"
    return 1
  fi

  printf '%s\n' "$selected"
}

main() {
  local server=''
  local token=''
  local server_seen=false
  local token_seen=false
  local command
  local latest_url
  local tag
  local arch
  local archive
  local release_url
  local temp_dir
  local cleanup_command
  local archive_path
  local checksums_path
  local checksum_path
  local env_path
  local unit_path

  while (($# > 0)); do
    case "$1" in
      --server)
        if [[ "$server_seen" == true ]]; then
          die "--server may only be specified once"
          return 1
        fi
        if (($# < 2)); then
          die "--server requires a value"
          return 1
        fi
        server="$2"
        server_seen=true
        shift 2
        ;;
      --token)
        if [[ "$token_seen" == true ]]; then
          die "--token may only be specified once"
          return 1
        fi
        if (($# < 2)); then
          die "--token requires a value"
          return 1
        fi
        token="$2"
        token_seen=true
        shift 2
        ;;
      *)
        die "unknown argument: $1"
        return 1
        ;;
    esac
  done

  if [[ -z "$server" ]]; then
    die "--server is required"
    return 1
  fi
  if [[ -z "$token" ]]; then
    die "--token is required"
    return 1
  fi
  if [[ "$(uname -s)" != Linux ]]; then
    die "this installer only supports Linux"
    return 1
  fi
  if [[ "$server" == *$'\r'* || "$server" == *$'\n'* ]]; then
    die "--server must not contain CR or LF characters"
    return 1
  fi
  if [[ "$token" == *$'\r'* || "$token" == *$'\n'* ]]; then
    die "--token must not contain CR or LF characters"
    return 1
  fi
  if ! is_root; then
    die "this installer must run as root"
    return 1
  fi

  for command in curl tar sha256sum install useradd systemctl id; do
    require_command "$command"
  done

  if ! require_active_systemd; then
    return 1
  fi

  if id -u logsmith-connector >/dev/null 2>&1; then
    validate_service_account
  fi

  latest_url="$(
    curl_https --fail --silent --show-error --location \
      --output /dev/null \
      --write-out '%{url_effective}' \
      https://github.com/logsmith-ai/logsmith-connector/releases/latest
  )"
  tag="$(release_tag_from_url "$latest_url")"

  arch="$(normalize_arch "$(uname -m)")"
  archive="$(archive_name "$tag" "$arch")"
  release_url="https://github.com/logsmith-ai/logsmith-connector/releases/download/$tag"
  temp_dir="$(mktemp -d)"
  printf -v cleanup_command 'rm -rf -- %q' "$temp_dir"
  trap "$cleanup_command" EXIT

  archive_path="$temp_dir/$archive"
  checksums_path="$temp_dir/checksums.txt"
  checksum_path="$temp_dir/$archive.sha256"

  curl_https --fail --silent --show-error --location \
    --output "$archive_path" "$release_url/$archive"
  curl_https --fail --silent --show-error --location \
    --output "$checksums_path" "$release_url/checksums.txt"

  select_checksum_line "$checksums_path" "$archive" >"$checksum_path"
  (
    cd "$temp_dir" || exit 1
    sha256sum --check "${checksum_path##*/}"
  )

  tar -xzf "$archive_path" -C "$temp_dir"
  if [[ ! -f "$temp_dir/logsmith-connector" ]]; then
    die "verified archive does not contain logsmith-connector"
    return 1
  fi
  install -o root -g root -m 0755 \
    "$temp_dir/logsmith-connector" /usr/local/bin/logsmith-connector.new
  mv -f /usr/local/bin/logsmith-connector.new /usr/local/bin/logsmith-connector

  ensure_service_account

  env_path="$temp_dir/logsmith-connector.env"
  unit_path="$temp_dir/logsmith-connector.service"
  {
    printf 'LOGSMITH_SERVER=%s\n' "$(systemd_quote "$server")"
    printf 'LOGSMITH_TOKEN=%s\n' "$(systemd_quote "$token")"
  } >"$env_path"
  systemd_unit >"$unit_path"
  install -o root -g root -m 0600 "$env_path" /etc/logsmith-connector.env
  install -o root -g root -m 0644 \
    "$unit_path" /etc/systemd/system/logsmith-connector.service

  systemctl daemon-reload
  systemctl enable logsmith-connector.service
  systemctl restart logsmith-connector.service

  printf 'Logsmith Connector installed and started.\n'
  printf 'Check status: systemctl status logsmith-connector.service\n'
  printf 'View logs: journalctl -u logsmith-connector.service\n'
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
  main "$@"
fi
