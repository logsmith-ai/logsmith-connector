#!/usr/bin/env bash
# shellcheck disable=SC2317 # Test doubles are called indirectly by main() in the sourced installer.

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

assert_rejected() {
  local description="$1"
  shift

  if "$@" >/dev/null 2>&1; then
    printf 'expected %s to be rejected\n' "$description" >&2
    return 1
  fi
}

service_account_fixture() (
  local fixture_uid="$1"
  local fixture_primary_gid="$2"
  local fixture_group_ids="$3"
  local fixture_password="$4"
  local fixture_home="$5"
  local fixture_shell="$6"
  local fixture_dedicated_gid="${7:-$fixture_primary_gid}"

  system_id_bounds() { printf '101 999 101 999\n'; }
  getent() {
    case "$1" in
      passwd)
        printf 'logsmith-connector:x:%s:%s::%s:%s\n' \
          "$fixture_uid" "$fixture_primary_gid" "$fixture_home" "$fixture_shell"
        ;;
      group)
        printf 'logsmith-connector:x:%s:\n' "$fixture_dedicated_gid"
        ;;
      shadow)
        printf 'logsmith-connector:%s:20000:0:99999:7:::\n' "$fixture_password"
        ;;
      *) return 1 ;;
    esac
  }
  id() {
    case "$1" in
      -G) printf '%s\n' "$fixture_group_ids" ;;
      *) return 1 ;;
    esac
  }

  validate_service_account
)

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

service_account_fixture 123 456 456 '!' \
  /nonexistent /usr/sbin/nologin
assert_rejected 'an existing UID 0 service account' \
  service_account_fixture 0 456 456 '!' \
  /nonexistent /usr/sbin/nologin
assert_rejected 'an existing primary GID 0 service account' \
  service_account_fixture 123 0 0 '!' \
  /nonexistent /usr/sbin/nologin
assert_rejected 'an existing service account with supplementary groups' \
  service_account_fixture 123 456 '456 999' '!' \
  /nonexistent /usr/sbin/nologin
assert_rejected 'an existing service account with an unlocked password' \
  service_account_fixture 123 456 456 "\$6\$salt\$hash" \
  /nonexistent /usr/sbin/nologin
assert_rejected 'an existing service account with a login shell' \
  service_account_fixture 123 456 456 '!' \
  /nonexistent /bin/bash
assert_rejected 'an existing service account with the wrong home' \
  service_account_fixture 123 456 456 '!' \
  /var/lib/logsmith-connector /usr/sbin/nologin
assert_rejected 'an existing nonsystem service account' \
  service_account_fixture 1000 456 456 '!' \
  /nonexistent /usr/sbin/nologin
assert_rejected 'an existing account without the dedicated primary group' \
  service_account_fixture 123 456 456 '!' \
  /nonexistent /usr/sbin/nologin 789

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
unsupported_os_log="$test_temp_dir/unsupported-os.log"
if (
  require_command() { printf 'required:%s\n' "$1" >>"$unsupported_os_log"; }
  is_root() { return 0; }
  uname() { printf 'uname:%s\n' "$1" >>"$unsupported_os_log"; printf 'Darwin\n'; }
  main --server https://logsmith.example --token secret
) >/dev/null 2>&1; then
  printf 'expected macOS to be rejected\n' >&2
  exit 1
fi
assert_eq $'required:uname\nuname:-s' "$(cat "$unsupported_os_log")"

systemd_order_log="$test_temp_dir/systemd-order.log"
if (
  required_commands=''
  require_command() {
    required_commands="${required_commands:+$required_commands }$1"
  }
  is_root() { return 0; }
  uname() {
    if [[ " $required_commands " != *' uname '* ]]; then
      printf 'uname called before its preflight check\n' >>"$systemd_order_log"
      return 1
    fi
    printf 'uname:%s\n' "$1" >>"$systemd_order_log"
    case "${1:-}" in
      -s) printf 'Linux\n' ;;
      -m) printf 'x86_64\n' ;;
    esac
  }
  systemctl() {
    printf 'required:%s\n' "$required_commands" >>"$systemd_order_log"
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
assert_eq $'uname:-s\nrequired:uname cat curl getent id install mktemp mv rm sha256sum systemctl tar useradd\nsystemctl:is-system-running' \
  "$(cat "$systemd_order_log")"

unsafe_account_log="$test_temp_dir/unsafe-account.log"
: >"$unsafe_account_log"
set +e
(
  set -e
  require_command() { :; }
  is_root() { return 0; }
  uname() { printf 'Linux\n'; }
  require_active_systemd() { :; }
  system_id_bounds() { printf '101 999 101 999\n'; }
  id() {
    case "$1" in
      -G) printf '456 999\n' ;;
      *) return 1 ;;
    esac
  }
  getent() {
    case "$1" in
      passwd) printf 'logsmith-connector:x:123:456::/nonexistent:/usr/sbin/nologin\n' ;;
      group) printf 'logsmith-connector:x:456:\n' ;;
      shadow) printf 'logsmith-connector:!:20000:0:99999:7:::\n' ;;
      *) return 1 ;;
    esac
  }
  curl_https() { printf 'curl\n' >>"$unsafe_account_log"; return 1; }
  install() { printf 'install\n' >>"$unsafe_account_log"; return 1; }
  mv() { printf 'mv\n' >>"$unsafe_account_log"; return 1; }
  systemctl() { printf 'systemctl\n' >>"$unsafe_account_log"; return 1; }
  main --server https://logsmith.example --token secret
) >/dev/null 2>&1
unsafe_account_status=$?
set -e
if ((unsafe_account_status == 0)); then
  printf 'expected an unsuitable existing account to stop installation\n' >&2
  exit 1
fi
assert_eq '' "$(cat "$unsafe_account_log")"

checksum_line="$(printf '%064d  %s' 0 logsmith-connector_0.1.1_linux_amd64.tar.gz)"
assert_eq "$checksum_line" "$({ printf '%s\n' "$checksum_line"; } |
  select_checksum_line /dev/stdin logsmith-connector_0.1.1_linux_amd64.tar.gz)"
if printf '%064d  %s\n' 0 other.tar.gz |
  select_checksum_line /dev/stdin \
    logsmith-connector_0.1.1_linux_amd64.tar.gz >/dev/null 2>&1; then
  printf 'expected a checksum for another archive to be rejected\n' >&2
  exit 1
fi

checksum_mutation_log="$test_temp_dir/checksum-mutations.log"
checksum_verification_log="$test_temp_dir/checksum-verification.log"
checksum_temp_dir="$test_temp_dir/installer-checksum-temp"
: >"$checksum_mutation_log"
: >"$checksum_verification_log"
set +e
(
  set -e
  require_command() { :; }
  is_root() { return 0; }
  uname() {
    case "${1:-}" in
      -s) printf 'Linux\n' ;;
      -m) printf 'x86_64\n' ;;
    esac
  }
  require_active_systemd() { :; }
  getent() { return 2; }
  mktemp() {
    mkdir "$checksum_temp_dir"
    printf '%s\n' "$checksum_temp_dir"
  }
  curl_https() {
    local output=''
    local url=''

    while (($# > 0)); do
      case "$1" in
        --output)
          output="$2"
          shift 2
          ;;
        --*) shift ;;
        *)
          url="$1"
          shift
          ;;
      esac
    done

    if [[ "$url" == 'https://github.com/logsmith-ai/logsmith-connector/releases/latest' ]]; then
      printf 'https://github.com/logsmith-ai/logsmith-connector/releases/tag/v1.2.3'
    elif [[ "$url" == */checksums.txt ]]; then
      printf '%064d  logsmith-connector_1.2.3_linux_amd64.tar.gz\n' 0 >"$output"
    else
      printf 'archive bytes\n' >"$output"
    fi
  }
  sha256sum() {
    printf 'sha256sum:%s\n' "$*" >>"$checksum_verification_log"
    return 1
  }
  install() { printf 'install\n' >>"$checksum_mutation_log"; return 1; }
  mv() { printf 'mv\n' >>"$checksum_mutation_log"; return 1; }
  systemctl() { printf 'systemctl\n' >>"$checksum_mutation_log"; return 1; }
  tar() { printf 'tar\n' >>"$checksum_mutation_log"; return 1; }
  useradd() { printf 'useradd\n' >>"$checksum_mutation_log"; return 1; }

  main --server https://logsmith.example --token secret
) >/dev/null 2>&1
checksum_status=$?
set -e
if ((checksum_status == 0)); then
  printf 'expected checksum verification failure to stop installation\n' >&2
  exit 1
fi
if [[ -e "$checksum_temp_dir" ]]; then
  printf 'expected installer temporary directory to be removed on failure\n' >&2
  exit 1
fi
assert_eq 'sha256sum:--check logsmith-connector_1.2.3_linux_amd64.tar.gz.sha256' \
  "$(cat "$checksum_verification_log")"
assert_eq '' "$(cat "$checksum_mutation_log")"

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
