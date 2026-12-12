#!/bin/bash
set -euo pipefail

if [[ "${2:-false}" == true ]]; then
  /usr/sbin/mountpoint -q /data/imap_db/socket
fi

host="${PROBE_HOST:-127.0.0.1}"

check_imap() (
  exec 3<>"/dev/tcp/${host}/${PROBE_IMAP_PORT:-143}"
  read -r -t 2 greeting <&3
  [[ "$greeting" == '* OK '* ]]
  printf 'a NOOP\r\n' >&3
  while read -r -t 2 response <&3; do
    if [[ "$response" == 'a OK '* ]]; then
      printf 'b LOGOUT\r\n' >&3
      exit 0
    fi
  done
  exit 1
)

check_lmtp() (
  exec 3<>"/dev/tcp/${host}/${PROBE_LMTP_PORT:-2003}"
  read -r -t 2 greeting <&3
  [[ "$greeting" == '220 '* ]]
  printf 'LHLO localhost\r\n' >&3
  while read -r -t 2 response <&3; do
    if [[ "$response" == '250 '* ]]; then
      printf 'QUIT\r\n' >&3
      exit 0
    fi
    [[ "$response" == '250-'* ]] || exit 1
  done
  exit 1
)

check_imap
check_lmtp

if [[ "${1:-false}" == true ]]; then
  response="$(printf 'a NOOP\r\nb LOGOUT\r\n' |
    openssl s_client -4 -quiet -ignore_unexpected_eof \
      -connect "${host}:${PROBE_IMAPS_PORT:-993}" 2>/dev/null)"
  grep -q '^a OK ' <<<"$response"
  grep -q '^b OK ' <<<"$response"
fi
