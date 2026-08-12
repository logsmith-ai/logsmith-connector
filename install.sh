#!/usr/bin/env bash

set -euo pipefail

installer_temp_dir=''

cleanup_installer_temp_dir() {
  if [[ -n "$installer_temp_dir" ]]; then
    rm -rf -- "$installer_temp_dir"
    installer_temp_dir=''
  fi
}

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

system_id_bounds() {
  local uid_min=1000
  local gid_min=1000
  local sys_uid_min=101
  local sys_uid_max=''
  local sys_gid_min=101
  local sys_gid_max=''
  local key
  local value

  if [[ -r /etc/login.defs ]]; then
    while read -r key value _; do
      case "$key" in
        UID_MIN | GID_MIN | SYS_UID_MIN | SYS_UID_MAX | SYS_GID_MIN | SYS_GID_MAX)
          if [[ ! "$value" =~ ^[0-9]+$ ]]; then
            die "invalid $key value in /etc/login.defs"
            return 1
          fi
          case "$key" in
            UID_MIN) uid_min="$value" ;;
            GID_MIN) gid_min="$value" ;;
            SYS_UID_MIN) sys_uid_min="$value" ;;
            SYS_UID_MAX) sys_uid_max="$value" ;;
            SYS_GID_MIN) sys_gid_min="$value" ;;
            SYS_GID_MAX) sys_gid_max="$value" ;;
          esac
          ;;
      esac
    done </etc/login.defs
  fi

  sys_uid_max="${sys_uid_max:-$((uid_min - 1))}"
  sys_gid_max="${sys_gid_max:-$((gid_min - 1))}"
  if ((sys_uid_min < 1 || sys_uid_max < sys_uid_min)); then
    die "invalid system UID range in /etc/login.defs"
    return 1
  fi
  if ((sys_gid_min < 1 || sys_gid_max < sys_gid_min)); then
    die "invalid system GID range in /etc/login.defs"
    return 1
  fi

  printf '%s %s %s %s\n' \
    "$sys_uid_min" "$sys_uid_max" "$sys_gid_min" "$sys_gid_max"
}

validate_service_account() {
  local passwd_entry
  local uid
  local primary_gid
  local home
  local shell
  local group_entry
  local dedicated_gid
  local shadow_entry
  local shadow_password
  local group_ids
  local bounds
  local sys_uid_min
  local sys_uid_max
  local sys_gid_min
  local sys_gid_max

  passwd_entry="$(getent passwd logsmith-connector)" || {
    die "could not read the existing logsmith-connector account"
    return 1
  }
  IFS=: read -r _ _ uid primary_gid _ home shell <<<"$passwd_entry"
  if [[ ! "$uid" =~ ^[0-9]+$ || "$uid" == 0 ]]; then
    die "existing logsmith-connector account must have a nonzero UID"
    return 1
  fi
  if [[ ! "$primary_gid" =~ ^[0-9]+$ || "$primary_gid" == 0 ]]; then
    die "existing logsmith-connector account must have a nonzero primary GID"
    return 1
  fi
  if [[ "$home" != /nonexistent ]]; then
    die "existing logsmith-connector account must use /nonexistent as its home"
    return 1
  fi
  if [[ "$shell" != /usr/sbin/nologin ]]; then
    die "existing logsmith-connector account must use /usr/sbin/nologin as its shell"
    return 1
  fi

  group_entry="$(getent group logsmith-connector)" || {
    die "could not read the existing logsmith-connector group"
    return 1
  }
  IFS=: read -r _ _ dedicated_gid _ <<<"$group_entry"
  if [[ ! "$dedicated_gid" =~ ^[0-9]+$ || "$dedicated_gid" == 0 || \
    "$dedicated_gid" != "$primary_gid" ]]; then
    die "existing logsmith-connector account must use its dedicated nonzero primary group"
    return 1
  fi

  group_ids="$(id -G logsmith-connector)" || {
    die "could not determine the logsmith-connector group memberships"
    return 1
  }
  if [[ "$group_ids" != "$primary_gid" ]]; then
    die "existing logsmith-connector account must not have supplementary groups"
    return 1
  fi

  shadow_entry="$(getent shadow logsmith-connector)" || {
    die "could not read the existing logsmith-connector password state"
    return 1
  }
  IFS=: read -r _ shadow_password _ <<<"$shadow_entry"
  if [[ "$shadow_password" != '!'* && "$shadow_password" != '*'* ]]; then
    die "existing logsmith-connector account must have a locked password"
    return 1
  fi

  bounds="$(system_id_bounds)" || return 1
  read -r sys_uid_min sys_uid_max sys_gid_min sys_gid_max <<<"$bounds"
  if ((uid < sys_uid_min || uid > sys_uid_max)); then
    die "existing logsmith-connector account UID is outside the system account range"
    return 1
  fi
  if ((primary_gid < sys_gid_min || primary_gid > sys_gid_max)); then
    die "existing logsmith-connector group GID is outside the system group range"
    return 1
  fi
}

validate_service_account_if_present() {
  local lookup_status

  if getent passwd logsmith-connector >/dev/null; then
    validate_service_account
    return
  else
    lookup_status=$?
  fi
  if ((lookup_status != 2)); then
    die "could not determine whether the logsmith-connector account exists"
    return 1
  fi
}

ensure_service_account() {
  local lookup_status

  if getent passwd logsmith-connector >/dev/null; then
    validate_service_account
    return
  else
    lookup_status=$?
  fi
  if ((lookup_status != 2)); then
    die "could not determine whether the logsmith-connector account exists"
    return 1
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

  require_command uname
  if [[ "$(uname -s)" != Linux ]]; then
    die "this installer only supports Linux"
    return 1
  fi

  for command in \
    cat curl getent id install mktemp mv rm sha256sum systemctl tar useradd; do
    require_command "$command"
  done

  if ! require_active_systemd; then
    return 1
  fi

  validate_service_account_if_present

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
  installer_temp_dir="$(mktemp -d)"
  temp_dir="$installer_temp_dir"
  trap cleanup_installer_temp_dir EXIT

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
