#!/usr/bin/env bash

set -euo pipefail

repo_root="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=../install.sh
source "$repo_root/install.sh"

assert_eq() {
  local expected="$1"
  local actual="$2"

  if [[ "$expected" != "$actual" ]]; then
    printf 'expected: %s\nactual:   %s\n' "$expected" "$actual" >&2
    return 1
  fi
}

assert_contains() {
  local haystack="$1"
  local needle="$2"

  if [[ "$haystack" != *"$needle"* ]]; then
    printf 'expected value to contain: %s\nactual value:\n%s\n' "$needle" "$haystack" >&2
    return 1
  fi
}

assert_eq amd64 "$(normalize_arch x86_64)"
assert_eq arm64 "$(normalize_arch aarch64)"
assert_eq arm64 "$(normalize_arch arm64)"
assert_eq logsmith-connector_0.1.1_linux_amd64.tar.gz \
  "$(archive_name v0.1.1 amd64)"

if normalize_arch riscv64 >/dev/null 2>&1; then
  printf 'expected riscv64 to be rejected\n' >&2
  exit 1
fi

assert_eq '"path\\with\"quote"' "$(systemd_quote 'path\with"quote')"

if (
  id() {
    case "$1" in
      -u) printf '0\n' ;;
      -Gn) printf 'root\n' ;;
    esac
  }
  useradd() { printf 'useradd must not be called\n' >&2; return 1; }
  ensure_service_account
) >/dev/null 2>&1; then
  printf 'expected an existing UID 0 service account to be rejected\n' >&2
  exit 1
fi

if (
  id() {
    case "$1" in
      -u) printf '123\n' ;;
      -Gn) printf 'users\n' ;;
    esac
  }
  useradd() { printf 'useradd must not be called\n' >&2; return 1; }
  ensure_service_account
) >/dev/null 2>&1; then
  printf 'expected a service account without its required group to be rejected\n' >&2
  exit 1
fi

(
  id() {
    case "$1" in
      -u) printf '123\n' ;;
      -Gn) printf 'users logsmith-connector\n' ;;
    esac
  }
  useradd() { printf 'useradd must not be called\n' >&2; return 1; }
  ensure_service_account
)

assert_eq v1.2.3 \
  "$(release_tag_from_url \
    'https://github.com/logsmith-ai/logsmith-connector/releases/tag/v1.2.3')"
for invalid_latest_url in \
  'http://github.com/logsmith-ai/logsmith-connector/releases/tag/v1.2.3' \
  'https://example.com/logsmith-ai/logsmith-connector/releases/tag/v1.2.3' \
  'https://github.com/logsmith-ai/logsmith-connector/releases/latest' \
  'https://github.com/logsmith-ai/logsmith-connector/releases/tag/v1.2.3/extra'; do
  if release_tag_from_url "$invalid_latest_url" >/dev/null 2>&1; then
    printf 'expected invalid latest-release URL to be rejected: %s\n' \
      "$invalid_latest_url" >&2
    exit 1
  fi
done

curl_args="$({
  curl() { printf '%s\n' "$@"; }
  curl_https --output /tmp/archive https://example.com/archive
})"
assert_eq $'--proto\n=https\n--proto-redir\n=https\n--output\n/tmp/archive\nhttps://example.com/archive' \
  "$curl_args"

for systemd_state in running degraded; do
  (
    systemctl() {
      printf '%s\n' "$systemd_state"
      [[ "$systemd_state" == running ]]
    }
    require_active_systemd
  )
done
if (
  systemctl() { printf 'offline\n'; return 1; }
  require_active_systemd
) >/dev/null 2>&1; then
  printf 'expected an offline systemd manager to be rejected\n' >&2
  exit 1
fi

test_temp_dir="$(mktemp -d)"
trap 'rm -rf -- "$test_temp_dir"' EXIT
systemd_order_log="$test_temp_dir/systemd-order.log"
if (
  require_command() { :; }
  is_root() { return 0; }
  uname() {
    case "${1:-}" in
      -s) printf 'Linux\n' ;;
      -m) printf 'x86_64\n' ;;
    esac
  }
  id() { return 1; }
  systemctl() {
    printf 'systemctl:%s\n' "$*" >>"$systemd_order_log"
    printf 'offline\n'
    return 1
  }
  curl_https() {
    printf 'curl:%s\n' "$*" >>"$systemd_order_log"
    return 1
  }
  main --server https://logsmith.example --token secret
) >/dev/null 2>&1; then
  printf 'expected installation to fail when systemd is offline\n' >&2
  exit 1
fi
assert_eq 'systemctl:is-system-running' "$(cat "$systemd_order_log")"

checksum_line="$(printf '%064d  %s' 0 logsmith-connector_0.1.1_linux_amd64.tar.gz)"
assert_eq "$checksum_line" "$({ printf '%s\n' "$checksum_line"; } |
  select_checksum_line /dev/stdin logsmith-connector_0.1.1_linux_amd64.tar.gz)"
if printf '%064d  %s\n' 0 other.tar.gz |
  select_checksum_line /dev/stdin \
    logsmith-connector_0.1.1_linux_amd64.tar.gz >/dev/null 2>&1; then
  printf 'expected a checksum for another archive to be rejected\n' >&2
  exit 1
fi

unit="$(systemd_unit)"
assert_contains "$unit" "User=logsmith-connector"
assert_contains "$unit" "EnvironmentFile=/etc/logsmith-connector.env"
assert_contains "$unit" "ExecStart=/usr/local/bin/logsmith-connector"
assert_contains "$unit" "Restart=on-failure"

if [[ "$unit" == *"--token"* ]]; then
  printf 'systemd unit must not contain --token\n' >&2
  exit 1
fi

printf 'installer tests passed\n'
