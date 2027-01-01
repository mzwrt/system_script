#!/usr/bin/env bash
# Interactive installer for a dedicated DNS host. Requires root and systemd.
set -Eeuo pipefail
umask 077
export LC_ALL=C
PATH=/usr/sbin:/usr/bin:/sbin:/bin
export PATH

ACME_COMMIT=676d76696b616c0e013ad8a9be1aedd01e4e0204
ACME_SHA256=2d5d635c4bd0e90b73999fa42ba33fcb4b61fb29df3a2daa10e7533e0ccf9510
STATE=/var/lib/dns-install
DNSCONF=/etc/dnsdist/dns-install.conf
UNBOUNDCONF=/etc/unbound/unbound.conf.d/dns-install.conf
TLS_DIR=/etc/dnsdist/dns-install-tls
TEMP_DIR=
MASKED=0
PACKAGES_STARTED=0
RESUME=0
HARDENING_PENDING=0

fail() { printf '错误: %s\n' "$*" >&2; exit 1; }
note() { printf '%s\n' "$*"; }

cleanup() {
    local result=$?
    trap - EXIT
    unset Ali_Key Ali_Secret CF_Token CF_Account_ID CF_Zone_ID
    if [[ $result != 0 && $HARDENING_PENDING == 1 ]]; then
        rm -f -- /etc/ssh/sshd_config.d/00-dns-install.conf
        systemctl reload ssh.service >&2 || true
        ufw --force disable >&2 || true
        systemctl stop dns-install-safety-rollback.timer >&2 || true
        note 'SSH 和 UFW 加固未确认，已尝试回滚。请立即核实登录与防火墙状态。' >&2
    fi
    if [[ $MASKED == 1 ]]; then
        systemctl unmask --runtime dnsdist.service unbound.service >&2 || true
    fi
    if [[ $result != 0 && $PACKAGES_STARTED == 1 ]]; then
        for unit in dns-install-renew.timer dnsdist.service unbound.service; do
            if systemctl cat "$unit" >/dev/null 2>&1; then
                systemctl disable --now "$unit" >&2 || true
            fi
        done
        note '安装未完成：已尝试停用 DNS 服务和续期定时器。请检查状态与日志；安装文件未自动删除。' >&2
    fi
    if [[ -n $TEMP_DIR && -d $TEMP_DIR ]]; then
        rm -rf -- "$TEMP_DIR"
    fi
    exit "$result"
}
trap cleanup EXIT

valid_domain() {
    python3 - "$1" <<'PY'
import re, sys
s = sys.argv[1]
labels = s.split(".")
ok = (len(s) <= 253 and len(labels) >= 2 and
      all(re.fullmatch(r"[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?", x)
          for x in labels) and
      not labels[-1].isdigit())
sys.exit(0 if ok else 1)
PY
}

valid_networks() {
    python3 - "$1" <<'PY'
import ipaddress, sys
try:
    items = sys.argv[1].split(",")
    if not items or any(not x.strip() for x in items):
        raise ValueError()
    nets = [ipaddress.ip_network(x.strip(), strict=False) for x in items]
    if any(n.prefixlen == 0 for n in nets):
        raise ValueError()
    print(",".join(str(n) for n in nets))
except ValueError:
    print("请提供逗号分隔的有效 IP 或 CIDR；不接受 /0。", file=sys.stderr)
    sys.exit(1)
PY
}

validate_ssh_settings() {
    local settings=$1 setting key actual
    for setting in 'permitrootlogin no' 'pubkeyauthentication yes' \
                   'passwordauthentication no' 'kbdinteractiveauthentication no' \
                   'allowtcpforwarding no'; do
        if ! grep -Fxq -- "$setting" <<< "$settings"; then
            key=${setting%% *}
            actual=$(grep -E "^${key} " <<< "$settings" || true)
            printf 'SSH 加固未生效: 预期 %s；实际 %s\n' \
                "$setting" "${actual:-未找到}" >&2
            return 1
        fi
    done
}

if [[ ${1:-} == --self-test ]]; then
    valid_domain dns.example.com
    if valid_domain 'bad";example.com'; then fail '无效域名校验失败。'; fi
    if valid_domain '-bad.example.com'; then fail '域名前缀校验失败。'; fi
    [[ $(valid_networks '192.0.2.1,2001:db8::/48') == '192.0.2.1/32,2001:db8::/48' ]]
    if valid_networks '0.0.0.0/0' 2>/dev/null; then fail '全网 CIDR 校验失败。'; fi
    if valid_networks '192.0.2.1,broken' 2>/dev/null; then fail '无效 CIDR 校验失败。'; fi
    ssh_test_settings=$(printf '%s\n' 'permitrootlogin no' 'pubkeyauthentication yes' \
        'passwordauthentication no' 'kbdinteractiveauthentication no' 'allowtcpforwarding no')
    validate_ssh_settings "$ssh_test_settings" || fail 'SSH 校验自测失败。'
    if validate_ssh_settings "${ssh_test_settings/permitrootlogin no/permitrootlogin yes}" 2>/dev/null; then
        fail 'SSH 错误配置校验自测失败。'
    fi
    note '输入校验自测通过。'
    exit 0
fi
if [[ ${1:-} == --resume && $# == 1 ]]; then
    RESUME=1
elif [[ $# != 0 ]]; then
    fail '用法：bash install-dns.sh [--self-test|--resume]'
fi
[[ $EUID == 0 ]] || fail '请用 sudo 以 root 执行。'
[[ -t 0 ]] || fail '需要交互式终端；不要通过 curl | bash 运行。'
[[ -r /etc/os-release ]] || fail '无法检测操作系统。'
# shellcheck disable=SC1091
. /etc/os-release
case "$ID:$VERSION_ID" in
    ubuntu:24.04|debian:13) ;;
    *) fail "目前仅允许 Ubuntu 24.04 或 Debian 13；当前为 ${ID:-unknown} ${VERSION_ID:-unknown}，更高版本须先测试。" ;;
esac
case $(uname -m) in
    x86_64|aarch64) ;;
    *) fail '目前只支持 amd64 和 arm64。' ;;
esac
for c in systemctl systemd-run ip ss python3 awk getent openssl apt-get sshd; do
    command -v "$c" >/dev/null || fail "缺少必要程序: $c"
done
systemctl is-system-running >/dev/null 2>&1 || systemctl show-environment >/dev/null 2>&1 ||
    fail 'systemd 不可用。'
if [[ $RESUME == 1 ]]; then
    [[ -d $STATE && -x $STATE/acme/acme.sh && -x $STATE/reload-cert &&
       -s $TLS_DIR/fullchain.pem && -s $TLS_DIR/privkey.pem &&
       -f $UNBOUNDCONF && -f $DNSCONF ]] ||
        fail '当前状态不支持自动续装；未修改文件，请人工检查。'
    if systemctl is-active --quiet dnsdist.service || systemctl is-active --quiet unbound.service; then
        fail 'DNS 服务正在运行，拒绝继续恢复。'
    fi
else
    [[ ! -e $STATE && ! -e $DNSCONF && ! -e $UNBOUNDCONF && ! -e $TLS_DIR ]] ||
        fail '发现本安装器的已有文件；为防覆盖，停止。请先备份并人工处理。'
fi
for target in /etc/systemd/system/dns-install-renew.service \
              /etc/systemd/system/dns-install-renew.timer \
              /etc/systemd/system/unbound.service.d/dns-install.conf \
              /etc/systemd/system/dnsdist.service.d/dns-install.conf \
              /etc/ssh/sshd_config.d/00-dns-install.conf; do
    [[ ! -e $target ]] || fail "发现已有配置 $target，拒绝覆盖。"
done
if [[ $RESUME == 0 ]]; then
    if dpkg-query -W -f='${db:Status-Status}' dnsdist 2>/dev/null | grep -qx installed ||
       dpkg-query -W -f='${db:Status-Status}' unbound 2>/dev/null | grep -qx installed; then
        fail '已安装 dnsdist 或 unbound；本安装器不会覆盖现有服务。'
    fi
fi
[[ $(awk '/MemTotal/ {print $2}' /proc/meminfo) -ge 524288 ]] ||
    fail '可用内存小于 512 MiB，无法安全安装。'
systemctl is-active --quiet ssh.service || fail 'SSH 服务未运行，无法安全设置防火墙。'
sshd -t || fail '现有 SSH 配置无效。'
if command -v ufw >/dev/null; then
    ufw status | grep -q '^Status: inactive' || fail 'UFW 已启用；请人工评估既有规则后再安装。'
    if ufw show added | grep -q '^ufw '; then
        fail 'UFW 已有自定义规则；为防覆盖请人工处理。'
    fi
fi
for save in iptables-save ip6tables-save; do
    if command -v "$save" >/dev/null && "$save" -t filter | grep -q '^-A '; then
        fail "检测到现有 $save 过滤规则；请人工评估，安装器不会覆盖。"
    fi
done
mapfile -t SSH_PORTS < <(sshd -T | awk '$1 == "port" {print $2}')
[[ ${#SSH_PORTS[@]} -gt 0 ]] || fail '无法确定 SSH 端口。'
for port in "${SSH_PORTS[@]}"; do
    if ! [[ $port =~ ^[0-9]+$ ]] || (( port < 1 || port > 65535 )); then
        fail 'SSH 端口无效。'
    fi
done

read -r -p 'DNS 服务域名（例如 dns.example.com）: ' DOMAIN
valid_domain "$DOMAIN" || fail '域名无效；仅接受小写 ASCII/Punycode 域名。'
if [[ $RESUME == 1 ]]; then
    openssl x509 -in "$TLS_DIR/fullchain.pem" -noout -checkhost "$DOMAIN" | grep -q 'does match' ||
        fail '现有证书与域名不匹配。'
    "$STATE/acme/acme.sh" --info --home "$STATE/acme" -d "$DOMAIN" --ecc >/dev/null ||
        fail '未找到现有域名的 ACME 续期配置。'
fi
read -r -p 'DNS-01 服务商 [1=阿里云 DNS，2=Cloudflare DNS]: ' PROVIDER
case "$PROVIDER" in 1|2) ;; *) fail '无效的 DNS 服务商。' ;; esac

read -r -p '访问控制 [1=指定允许的公网 IP/CIDR，2=由外部防火墙控制]: ' ACL_MODE
case "$ACL_MODE" in
    1)
        read -r -p '允许的来源 IP/CIDR（逗号分隔，支持 IPv4/IPv6）: ' ACL_INPUT
        ACL_NETWORKS=$(valid_networks "$ACL_INPUT") || exit 1
        ;;
    2)
        note '警告：服务自身将允许所有来源，必须由外部防火墙限制 TCP 53/443/853。'
        read -r -p '输入 EXTERNAL-FIREWALL 确认承担此风险: ' CONFIRM
        [[ $CONFIRM == EXTERNAL-FIREWALL ]] || fail '未确认外部防火墙。'
        ACL_NETWORKS='0.0.0.0/0,::/0'
        ;;
    *) fail '无效的访问控制模式。' ;;
esac

V4=$(ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src"){print $(i+1);exit}}' || true)
[[ -n $V4 ]] || fail '无法检测 IPv4 出站地址。'
V6=$(ip -6 route get 2606:4700:4700::1111 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src"){print $(i+1);exit}}' || true)
[[ $V6 != fe80:* ]] || V6=
note "检测到监听地址：IPv4 $V4；IPv6 ${V6:-未检测到}。"
note '安装将使用 TCP 53/853/443，入站 UDP 53 不提供服务。'
note '将启用 UFW 默认拒绝入站并加固 SSH，禁止 root/密码登录和 SSH 转发。'
note '请确认已有非 root 密钥登录和 sudo 权限，并准备第二个终端验证新连接。'
read -r -p '输入 SSH-READY 确认具备上述登录方式: ' CONFIRM
[[ $CONFIRM == SSH-READY ]] || fail '未确认安全的 SSH 登录方式。'
note '请确认外部防火墙允许授权来源访问这些端口，并允许出站 UDP/TCP 53 及 TCP 443。'
read -r -p '确认这是专用 DNS 服务器并继续？输入 INSTALL: ' CONFIRM
[[ $CONFIRM == INSTALL ]] || fail '未确认安装。'

python3 - "$V4" "$V6" <<'PY'
import socket, sys
addresses = [(socket.AF_INET, sys.argv[1])]
if sys.argv[2]:
    addresses.append((socket.AF_INET6, sys.argv[2]))
for family, address in addresses:
    for typ, ports in ((socket.SOCK_STREAM, (53, 443, 853)),
                       (socket.SOCK_DGRAM, (53,))):
        for port in ports:
            s = socket.socket(family, typ)
            try:
                if family == socket.AF_INET6:
                    s.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_V6ONLY, 1)
                s.bind((address, port))
            except OSError as e:
                sys.exit(f"监听地址 {address}:{port} 不可用: {e}")
            finally:
                s.close()
PY

install -d -m 0700 "$STATE"
TEMP_DIR=$(mktemp -d)
note '安装系统软件包；可能需要几分钟。'
PACKAGES_STARTED=1
systemctl mask --runtime dnsdist.service unbound.service >/dev/null
MASKED=1
apt-get update
DEBIAN_FRONTEND=noninteractive apt-get install -y --no-install-recommends \
    dnsdist unbound unbound-anchor dns-root-data dnsutils curl ca-certificates openssl \
    cron unattended-upgrades ufw
if ! command -v dnsdist >/dev/null || ! command -v unbound-checkconf >/dev/null; then
    fail 'DNS 软件包安装失败。'
fi
dnsdist --version | grep -qi 'dns-over-https' ||
    fail '系统 dnsdist 未编译 DoH 支持。'

if getent group _dnsdist >/dev/null; then DNSGROUP=_dnsdist
elif getent group dnsdist >/dev/null; then DNSGROUP=dnsdist
else fail '未找到 dnsdist 服务组。'; fi
ACME="$STATE/acme/acme.sh"
if [[ $RESUME == 0 ]]; then
install -d -o root -g "$DNSGROUP" -m 0750 "$TLS_DIR"
install -d -m 0700 "$STATE/acme"

note '下载固定版本的 acme.sh 并校验 SHA-256。'
curl --fail --silent --show-error --location --proto '=https' --tlsv1.2 \
    --max-time 120 "https://codeload.github.com/acmesh-official/acme.sh/tar.gz/$ACME_COMMIT" \
    -o "$TEMP_DIR/acme.tar.gz"
printf '%s  %s\n' "$ACME_SHA256" "$TEMP_DIR/acme.tar.gz" | sha256sum -c -
tar -xzf "$TEMP_DIR/acme.tar.gz" -C "$TEMP_DIR"
ACME_SOURCE="$TEMP_DIR/acme.sh-$ACME_COMMIT"
[[ -f $ACME_SOURCE/acme.sh ]] || fail 'acme.sh 压缩包结构异常。'
(cd "$ACME_SOURCE" && ./acme.sh --install --home "$STATE/acme" --nocron --no-profile)

note '凭据由你在本机终端输入，不显示到屏幕；为自动续期会保存在仅 root 可读的目录。'
if [[ $PROVIDER == 1 ]]; then
    read -r -s -p '阿里云 AccessKey ID: ' Ali_Key; printf '\n'
    read -r -s -p '阿里云 AccessKey Secret: ' Ali_Secret; printf '\n'
    [[ -n $Ali_Key && -n $Ali_Secret ]] || fail '阿里云凭据不能为空。'
    export Ali_Key Ali_Secret
    DNS_API=dns_ali
else
    read -r -s -p 'Cloudflare API Token: ' CF_Token; printf '\n'
    read -r -p 'Cloudflare Account ID: ' CF_Account_ID
    read -r -p 'Cloudflare Zone ID: ' CF_Zone_ID
    [[ -n $CF_Token && -n $CF_Account_ID && -n $CF_Zone_ID ]] ||
        fail 'Cloudflare Token、Account ID 和 Zone ID 不能为空。'
    export CF_Token CF_Account_ID CF_Zone_ID
    DNS_API=dns_cf
fi
"$ACME" --issue --home "$STATE/acme" --server letsencrypt --dns "$DNS_API" \
    -d "$DOMAIN" --keylength ec-256
unset Ali_Key Ali_Secret CF_Token CF_Account_ID CF_Zone_ID

cat > "$STATE/reload-cert" <<EOF
#!/bin/sh
set -eu
chown root:$DNSGROUP '$TLS_DIR/privkey.pem' '$TLS_DIR/fullchain.pem'
chmod 0640 '$TLS_DIR/privkey.pem'
chmod 0644 '$TLS_DIR/fullchain.pem'
if systemctl is-active --quiet dnsdist.service; then
    systemctl restart dnsdist.service
fi
EOF
chmod 0700 "$STATE/reload-cert"
"$ACME" --install-cert --home "$STATE/acme" -d "$DOMAIN" --ecc \
    --key-file "$TLS_DIR/privkey.pem" --fullchain-file "$TLS_DIR/fullchain.pem" \
    --reloadcmd "$STATE/reload-cert"
fi
openssl x509 -in "$TLS_DIR/fullchain.pem" -noout -checkhost "$DOMAIN" | grep -q 'does match' ||
    fail '证书域名不匹配。'
openssl x509 -in "$TLS_DIR/fullchain.pem" -noout -checkend 604800 >/dev/null ||
    fail '证书将在 7 天内到期。'

CPU=$(nproc)
if (( CPU > 2 )); then THREADS=2; else THREADS=$CPU; fi
cat > "$UNBOUNDCONF" <<EOF
server:
    interface: 127.0.0.1
    port: 5335
    access-control: 127.0.0.0/8 allow
    hide-identity: yes
    hide-version: yes
    qname-minimisation: yes
    harden-glue: yes
    harden-dnssec-stripped: yes
    harden-below-nxdomain: yes
    edns-buffer-size: 1232
    prefetch-key: yes
    msg-cache-size: 32m
    rrset-cache-size: 64m
    key-cache-size: 16m
    num-threads: $THREADS
    so-reuseport: yes
    module-config: "subnetcache validator iterator"
    max-client-subnet-ipv4: 24
    max-client-subnet-ipv6: 56
    client-subnet-zone: akamai.net
    client-subnet-zone: akamaized.net
    client-subnet-zone: akamaiedge.net
    client-subnet-zone: edgesuite.net
    client-subnet-zone: edgekey.net
    client-subnet-zone: cloudfront.net
    client-subnet-zone: fastly.net
    client-subnet-zone: azurefd.net
    client-subnet-zone: alicdn.com
    client-subnet-zone: alikunlun.com
    client-subnet-zone: qcloudcdn.com
    client-subnet-zone: tcdn.qq.com
EOF
chmod 0644 "$UNBOUNDCONF"
if [[ ! -e /var/lib/unbound/root.key ]]; then
    [[ -s /usr/share/dns/root.key ]] || fail '系统缺少 DNSSEC 根信任锚。'
    install -o unbound -g unbound -m 0644 /usr/share/dns/root.key /var/lib/unbound/root.key
fi
ACL_LUA=$(python3 - "$ACL_NETWORKS" <<'PY'
import sys
print(", ".join('"' + x + '"' for x in sys.argv[1].split(",")))
PY
)
cat > "$DNSCONF" <<EOF
setSecurityPollSuffix("")
setACL({$ACL_LUA})
setECSSourcePrefixV4(24)
setECSSourcePrefixV6(56)
addLocal("$V4:53")
addTLSLocal("$V4:853", {"$TLS_DIR/fullchain.pem"}, {"$TLS_DIR/privkey.pem"}, {minTLSVersion="tls1.2"})
addDOHLocal("$V4:443", {"$TLS_DIR/fullchain.pem"}, {"$TLS_DIR/privkey.pem"}, "/dns-query", {minTLSVersion="tls1.2"})
EOF
if [[ -n $V6 ]]; then
    cat >> "$DNSCONF" <<EOF
addLocal("[$V6]:53")
addTLSLocal("[$V6]:853", {"$TLS_DIR/fullchain.pem"}, {"$TLS_DIR/privkey.pem"}, {minTLSVersion="tls1.2"})
addDOHLocal("[$V6]:443", {"$TLS_DIR/fullchain.pem"}, {"$TLS_DIR/privkey.pem"}, "/dns-query", {minTLSVersion="tls1.2"})
EOF
fi
cat >> "$DNSCONF" <<'EOF'
addAction(TCPRule(false), DropAction())
newServer({address="127.0.0.1:5335", useClientSubnet=true})
EOF
chown root:"$DNSGROUP" "$DNSCONF"
chmod 0640 "$DNSCONF"
unbound-checkconf /etc/unbound/unbound.conf
dnsdist --check-config -C "$DNSCONF"

install -d -m 0755 /etc/systemd/system/unbound.service.d /etc/systemd/system/dnsdist.service.d
cat > /etc/systemd/system/unbound.service.d/dns-install.conf <<'EOF'
[Service]
NoNewPrivileges=yes
ProtectSystem=full
ProtectHome=yes
PrivateTmp=yes
ProtectKernelTunables=yes
ProtectKernelModules=yes
ProtectControlGroups=yes
ProtectClock=yes
ProtectHostname=yes
RestrictSUIDSGID=yes
LockPersonality=yes
RestrictRealtime=yes
RestrictAddressFamilies=AF_UNIX AF_INET AF_INET6 AF_NETLINK
SystemCallArchitectures=native
EOF
cat > /etc/systemd/system/dnsdist.service.d/dns-install.conf <<EOF
[Unit]
After=unbound.service network-online.target
Wants=network-online.target
[Service]
ExecStartPre=
ExecStartPre=/usr/bin/dnsdist --check-config -C $DNSCONF
ExecStart=
ExecStart=/usr/bin/dnsdist --supervised --disable-syslog -C $DNSCONF
EOF
cat > /etc/systemd/system/dns-install-renew.service <<EOF
[Unit]
Description=Renew DNS service certificate
After=network-online.target
Wants=network-online.target
[Service]
Type=oneshot
ExecStart=$ACME --cron --home $STATE/acme
EOF
cat > /etc/systemd/system/dns-install-renew.timer <<'EOF'
[Unit]
Description=Check DNS service certificate renewal daily
[Timer]
OnCalendar=daily
RandomizedDelaySec=1h
Persistent=true
[Install]
WantedBy=timers.target
EOF
systemctl unmask --runtime dnsdist.service unbound.service >/dev/null
MASKED=0
systemctl daemon-reload
systemctl enable --now unbound.service
systemctl enable --now dnsdist.service
systemctl enable --now dns-install-renew.timer
systemctl enable --now unattended-upgrades.service
systemctl is-active --quiet unbound.service
systemctl is-active --quiet dnsdist.service
systemctl is-active --quiet dns-install-renew.timer

dig @127.0.0.1 -p 5335 cloudflare.com +time=5 +tries=1 +dnssec > "$TEMP_DIR/valid"
if ! grep -q 'status: NOERROR' "$TEMP_DIR/valid" || ! grep -q ' flags:.* ad[ ;]' "$TEMP_DIR/valid"; then
    fail 'DNSSEC 有效域名验证失败，请检查出站 DNS。'
fi
dig @127.0.0.1 -p 5335 dnssec-failed.org +time=10 +tries=1 > "$TEMP_DIR/bogus"
grep -q 'status: SERVFAIL' "$TEMP_DIR/bogus" ||
    fail 'DNSSEC 错误签名测试未返回 SERVFAIL。'
systemctl is-active --quiet dnsdist.service || fail 'dnsdist 未运行。'
if python3 - "$V4" "$ACL_NETWORKS" <<'PY'
import ipaddress, sys
address = ipaddress.ip_address(sys.argv[1])
sys.exit(0 if any(address in ipaddress.ip_network(n) for n in sys.argv[2].split(",")) else 1)
PY
then
    python3 - "$V4" "$DOMAIN" <<'PY'
import http.client, socket, ssl, struct, sys
ip, domain = sys.argv[1:]
q = struct.pack("!HHHHHH", 0x4912, 0x0100, 1, 0, 0, 0)
q += b"\x07example\x03com\x00" + struct.pack("!HH", 1, 1)
def exact(s, n):
    data = b""
    while len(data) < n:
        part = s.recv(n - len(data))
        if not part:
            raise RuntimeError("DNS connection closed")
        data += part
    return data
def check(data):
    if len(data) < 12 or data[:2] != q[:2] or data[3] & 15:
        raise RuntimeError("invalid DNS response")
with socket.create_connection((ip, 53), timeout=5) as s:
    s.sendall(struct.pack("!H", len(q)) + q)
    check(exact(s, struct.unpack("!H", exact(s, 2))[0]))
context = ssl.create_default_context()
with socket.create_connection((ip, 853), timeout=5) as raw:
    with context.wrap_socket(raw, server_hostname=domain) as s:
        s.sendall(struct.pack("!H", len(q)) + q)
        check(exact(s, struct.unpack("!H", exact(s, 2))[0]))
class Connection(http.client.HTTPSConnection):
    def connect(self):
        raw = socket.create_connection((ip, 443), timeout=5)
        self.sock = self._context.wrap_socket(raw, server_hostname=domain)
c = Connection(domain, context=context, timeout=5)
try:
    c.request("POST", "/dns-query", body=q,
              headers={"Content-Type": "application/dns-message",
                       "Accept": "application/dns-message"})
    r = c.getresponse()
    if r.status != 200:
        raise RuntimeError(f"DoH HTTP status {r.status}")
    check(r.read())
finally:
    c.close()
print("本机 TCP DNS、DoT 和 DoH 验证通过。")
PY
else
    note '本机源地址不在 ACL 中，跳过本机前端测试；请从获准网络测试。'
fi
if systemctl cat dns-install-safety-rollback.timer >/dev/null 2>&1; then
    fail '防锁定回滚定时器已存在，拒绝覆盖。'
fi
grep -q '^IPV6=yes' /etc/default/ufw || fail 'UFW IPv6 未启用；请先人工处理。'
systemd-run --quiet --unit=dns-install-safety-rollback --on-active=300 \
    /bin/sh -c 'rm -f -- /etc/ssh/sshd_config.d/00-dns-install.conf; /usr/bin/systemctl reload ssh.service; /usr/sbin/ufw --force disable'
HARDENING_PENDING=1
ufw default deny incoming
ufw default allow outgoing
for port in "${SSH_PORTS[@]}"; do
    ufw allow "$port/tcp" comment 'DNS host SSH'
done
for port in 53 853 443; do
    if [[ $ACL_MODE == 1 ]]; then
        IFS=, read -r -a ACL_ARRAY <<< "$ACL_NETWORKS"
        for network in "${ACL_ARRAY[@]}"; do
            ufw allow from "$network" to any port "$port" proto tcp comment 'DNS service'
        done
    else
        ufw allow "$port/tcp" comment 'DNS service'
    fi
done
ufw --force enable
cat > /etc/ssh/sshd_config.d/00-dns-install.conf <<'EOF'
PermitRootLogin no
PubkeyAuthentication yes
PasswordAuthentication no
KbdInteractiveAuthentication no
PermitEmptyPasswords no
X11Forwarding no
AllowAgentForwarding no
AllowTcpForwarding no
AllowStreamLocalForwarding no
PermitTunnel no
PermitUserRC no
MaxAuthTries 3
LoginGraceTime 30
ClientAliveInterval 300
ClientAliveCountMax 2
EOF
chmod 0644 /etc/ssh/sshd_config.d/00-dns-install.conf
sshd -t
if ! ssh_effective_settings=$(sshd -T); then
    fail '无法读取 SSH 生效配置。'
fi
validate_ssh_settings "$ssh_effective_settings" || fail 'SSH 加固验证失败。'
systemctl reload ssh.service
note '请在第二个终端用非 root 密钥登录并确认 sudo 可用。'
note '5 分钟内未确认会自动回滚 SSH 加固并关闭 UFW；请保持当前会话。'
if ! read -r -t 240 -p '验证成功后输入 VERIFIED: ' CONFIRM || [[ $CONFIRM != VERIFIED ]]; then
    fail 'SSH 新连接未验证。'
fi
systemctl is-active --quiet dns-install-safety-rollback.timer ||
    fail '自动回滚已触发；请检查 SSH 和 UFW 状态。'
systemctl stop dns-install-safety-rollback.timer
[[ -f /etc/ssh/sshd_config.d/00-dns-install.conf ]] ||
    fail 'SSH 加固文件已回滚。'
ufw status | grep -q '^Status: active' || fail 'UFW 未启用。'
HARDENING_PENDING=0
note "安装完成。DoT: tls://$DOMAIN；DoH: https://$DOMAIN/dns-query"
note '续期状态：systemctl status dns-install-renew.timer；日志：journalctl -u dns-install-renew.service'
note '请从获准网络及非获准网络分别测试 IPv4/IPv6 TCP 53、853、443；检查 UDP 53 入站关闭。'
note 'ECS 使用请求来源 /24 或 /56、仅限配置的权威区域；经 NAT 时不是内网客户端地址。'
