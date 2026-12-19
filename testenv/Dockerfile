# MoxaTerm 테스트용 SSH 서버 (비밀번호 로그인). 개발 PC 안에서만 쓴다.
FROM alpine:3.20
RUN apk add --no-cache openssh-server openssh-sftp-server openssh-client-default bash \
 && sed -i 's/^#\?PasswordAuthentication.*/PasswordAuthentication yes/' /etc/ssh/sshd_config \
 && sed -i 's/^#\?PermitRootLogin.*/PermitRootLogin no/' /etc/ssh/sshd_config \
 && sed -i 's/^#\?AllowTcpForwarding.*/AllowTcpForwarding yes/' /etc/ssh/sshd_config \
 && rm -f /etc/ssh/ssh_host_*
COPY entrypoint.sh /entrypoint.sh
RUN chmod +x /entrypoint.sh
EXPOSE 22
ENTRYPOINT ["/entrypoint.sh"]
