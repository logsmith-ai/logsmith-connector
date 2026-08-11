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
