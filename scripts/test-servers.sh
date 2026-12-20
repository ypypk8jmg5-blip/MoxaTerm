#!/bin/bash
# MoxaTerm 테스트용 SSH 서버 10개를 Docker 로 띄우고 내린다.
#
#   scripts/test-servers.sh up      # 이미지 빌드 + 컨테이너 10개 실행 (127.0.0.1:2201~2210)
#   scripts/test-servers.sh status  # 상태 보기
#   scripts/test-servers.sh down    # 컨테이너 삭제 (이미지와 계정 파일은 남김)
#   scripts/test-servers.sh trust 01 02  # test-01 사용자가 test-02 에 키로 접속하게 함 (서버끼리 직접 보내기 시험용)
#   scripts/test-servers.sh purge   # 컨테이너·이미지·계정 파일 모두 삭제
#
# 계정은 서버마다 user01~user10, 비밀번호는 무작위로 만들어
# testenv/.secrets/credentials.tsv (권한 600, git 제외) 에 적는다. 이미 있으면 그대로 쓴다.
# test-10 은 scp 를 뺀 서버다 (scp → SFTP 자동 전환 시험용).
set -euo pipefail
cd "$(dirname "$0")/.."

IMAGE=moxaterm-test-sshd
PREFIX=moxaterm-test
COUNT=10
BASE_PORT=2200
SECRETS=testenv/.secrets
CREDS=$SECRETS/credentials.tsv

make_creds() {
  [ -f "$CREDS" ] && return
  mkdir -p "$SECRETS"
  chmod 700 "$SECRETS"
  umask 077
  printf 'name\thost\tport\tuser\tpassword\n' > "$CREDS"
  for i in $(seq 1 $COUNT); do
    n=$(printf '%02d' "$i")
    pass=$(openssl rand -base64 18 | tr -d '/+=' | cut -c1-16)
    printf 'test-%s\t127.0.0.1\t%d\tuser%s\t%s\n' "$n" $((BASE_PORT + i)) "$n" "$pass" >> "$CREDS"
  done
}

up() {
  make_creds
  docker build -q -t "$IMAGE" testenv >/dev/null
  tail -n +2 "$CREDS" | while IFS=$'\t' read -r name host port user pass; do
    docker rm -f "$PREFIX-${name#test-}" >/dev/null 2>&1 || true
    # 127.0.0.1 에만 열어 이 Mac 밖에서는 접속할 수 없게 한다
    # 마지막 서버(test-10)는 scp 없이 띄워 ‘SFTP 자동 전환’을 시험한다
    noscp=0; [ "$name" = "test-$(printf '%02d' $COUNT)" ] && noscp=1
    docker run -d --name "$PREFIX-${name#test-}" --hostname "$name" \
      -p "127.0.0.1:$port:22" -e TEST_USER="$user" -e TEST_PASS="$pass" -e NO_SCP=$noscp "$IMAGE" >/dev/null
    echo "started $name  $user@$host:$port$([ $noscp = 1 ] && echo '  (scp 없음)')"
  done
}

status() {
  docker ps -a --filter "name=$PREFIX-" --format 'table {{.Names}}\t{{.Status}}\t{{.Ports}}'
}

down() {
  ids=$(docker ps -aq --filter "name=$PREFIX-")
  [ -n "$ids" ] && docker rm -f $ids >/dev/null
  echo "containers removed"
}

# 컨테이너 안에서만: A 의 사용자에게 키를 만들어 B 의 authorized_keys 에 넣고, B 의 서버 키를 A 의 known_hosts 에 적는다.
# 이 Mac 의 ~/.ssh 는 건드리지 않는다. 직접 보내기 주소를 출력한다.
trust() {
  a="$1"; b="$2"
  ua="user$a"; ub="user$b"
  ipb=$(docker inspect -f '{{range .NetworkSettings.Networks}}{{.IPAddress}}{{end}}' "$PREFIX-$b")
  pub=$(docker exec -u "$ua" "$PREFIX-$a" sh -c '
    mkdir -p ~/.ssh && chmod 700 ~/.ssh
    [ -f ~/.ssh/id_ed25519 ] || ssh-keygen -q -t ed25519 -N "" -f ~/.ssh/id_ed25519
    ssh-keyscan -t ed25519 '"$ipb"' 2>/dev/null >> ~/.ssh/known_hosts
    cat ~/.ssh/id_ed25519.pub')
  echo "$pub" | docker exec -i -u "$ub" "$PREFIX-$b" sh -c \
    'mkdir -p ~/.ssh && chmod 700 ~/.ssh && k=$(cat) && (grep -qxF "$k" ~/.ssh/authorized_keys 2>/dev/null || echo "$k" >> ~/.ssh/authorized_keys) && chmod 600 ~/.ssh/authorized_keys'
  docker exec -u "$ua" "$PREFIX-$a" ssh -o BatchMode=yes "$ub@$ipb" true
  echo "test-$a → test-$b 키 접속 준비됨. 직접 보내기 주소: $ub@$ipb"
}

case "${1:-}" in
  up) up ;;
  trust) trust "${2:?보내는 번호 (예: 01)}" "${3:?받는 번호 (예: 02)}" ;;
  status) status ;;
  down) down ;;
  purge) down; docker rmi -f "$IMAGE" >/dev/null 2>&1 || true; rm -rf "$SECRETS"; echo "purged" ;;
  *) sed -n '2,11p' "$0"; exit 1 ;;
esac
