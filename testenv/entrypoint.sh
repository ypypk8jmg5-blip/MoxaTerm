#!/bin/sh
# 컨테이너마다 서로 다른 호스트 키와 계정(TEST_USER / TEST_PASS)을 만든다
set -e
: "${TEST_USER:?TEST_USER 필요}" "${TEST_PASS:?TEST_PASS 필요}"
ssh-keygen -A >/dev/null
if ! id "$TEST_USER" >/dev/null 2>&1; then
  adduser -D -s /bin/bash "$TEST_USER"
fi
echo "$TEST_USER:$TEST_PASS" | chpasswd >/dev/null 2>&1
# NO_SCP=1 이면 scp 를 지워 ‘scp 없는 서버’(SFTP 자동 전환)를 시험한다
if [ "${NO_SCP:-0}" = 1 ]; then rm -f /usr/bin/scp; fi
exec /usr/sbin/sshd -D -e
