#!/usr/bin/env bash
# Android 原生 IKEv2/IPsec VPN 一键安装脚本（IPv4/IPv6 双栈全流量）
# 原生客户端继续使用 PSK；另生成 strongSwan Android 客户端使用的 EAP/UDP 封装配置
#
# 支持系统：
#   Debian / Ubuntu / Linux Mint / Raspberry Pi OS / Kali / Pop!_OS   (apt)
#   RHEL / CentOS Stream / Rocky / AlmaLinux / Fedora / Oracle Linux  (dnf/yum)
#   Arch / Manjaro / EndeavourOS                                      (pacman)
#   openSUSE Leap / Tumbleweed / SLES                                 (zypper)
#   Alpine Linux                                                      (apk, OpenRC)
#
# 支持防火墙：nftables（默认）、firewalld、ufw、iptables
#   自动探测在用的前端，并写入对应放行规则；系统级 nftables 规则为默认拒绝入站，
#   只放行 lo / 已建立连接 / SSH 22 / UDP 500 / UDP 4500 / ESP(协议50) / ICMP。
#
# 用法：
#   bash ikev2-install.sh
#   SERVER_ID=us.huxiao.ccwu.cc PSK=xxxx bash ikev2-install.sh
#   SERVER_ID=us.huxiao.ccwu.cc bash ikev2-install.sh  # 同时生成移动网络 UDP 封装配置
#   NO_IPV6=1 bash ikev2-install.sh
#   POOL4=10.49.0.0/24 POOL6=fd00:dead:beef:4900::/64 DNS4=1.1.1.1,8.8.8.8 bash ikev2-install.sh
#
# 安装后仍需人工完成（脚本无法代做）：
#   云端安全组/防火墙放行 UDP 500、UDP 4500、ESP（IP 协议号 50）
#   Lightsail 的 IPv4 与 IPv6 防火墙是两套，都要放行“所有协议/全部”
#   移动网络兼容连接：strongSwan Android 客户端 + IKEv2/EAP（强制 UDP 封装）

set -euo pipefail

# ==================== 可配置项 ====================
POOL4="${POOL4:-10.49.0.0/24}"
POOL6="${POOL6:-fd00:dead:beef:4900::/64}"
DNS4="${DNS4:-1.1.1.1,8.8.8.8}"
DNS6="${DNS6:-2606:4700:4700::1111,2001:4860:4860::8888}"
IDENTIFIER="${IDENTIFIER:-android}"
MSS="${MSS:-1360}"
NO_IPV6="${NO_IPV6:-0}"
EAP_ID="${EAP_ID:-mobile-android}"
EAP_PASSWORD="${EAP_PASSWORD:-}"

log()  { printf '\033[1;32m[*]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[!]\033[0m %s\n' "$*"; }
die()  { printf '\033[1;31m[x]\033[0m %s\n' "$*" >&2; exit 1; }

[ "$(id -u)" -eq 0 ] || die "请用 root 运行（sudo -i 后执行）"
command -v ip >/dev/null 2>&1 || die "缺少 ip 命令（iproute2）"

# ==================== 1. 发行版识别 ====================
DISTRO="unknown"
PKG="unknown"
if [ -f /etc/os-release ]; then
  . /etc/os-release
  DISTRO="${ID:-unknown}"
  ID_LIKE_LOWER="$(printf '%s' "${ID_LIKE:-}" | tr 'A-Z' 'a-z')"
  DISTRO_LOWER="$(printf '%s' "$DISTRO" | tr 'A-Z' 'a-z')"
else
  die "找不到 /etc/os-release，无法识别系统"
fi

case "$DISTRO_LOWER" in
  debian|ubuntu|linuxmint|raspbian|kali|pop|elementary|zorin|neon)
    PKG=apt ;;
  rhel|centos|rocky|almalinux|fedora|ol|oracle|scientific|cloudlinux)
    PKG=dnf ;;
  arch|manjaro|endeavouros|artix)
    PKG=pacman ;;
  opensuse|sles|suse|tumbleweed)
    PKG=zypper ;;
  alpine)
    PKG=apk ;;
  *)
    case "$ID_LIKE_LOWER" in
      *debian*|*ubuntu*) PKG=apt ;;
      *rhel*|*fedora*|*centos*) PKG=dnf ;;
      *arch*) PKG=pacman ;;
      *suse*) PKG=zypper ;;
    esac ;;
esac

command -v apt-get    >/dev/null 2>&1 && [ "$PKG" = unknown ] && PKG=apt
command -v dnf        >/dev/null 2>&1 && [ "$PKG" = unknown ] && PKG=dnf
command -v yum        >/dev/null 2>&1 && [ "$PKG" = unknown ] && PKG=yum
command -v pacman     >/dev/null 2>&1 && [ "$PKG" = unknown ] && PKG=pacman
command -v zypper     >/dev/null 2>&1 && [ "$PKG" = unknown ] && PKG=zypper
command -v apk        >/dev/null 2>&1 && [ "$PKG" = unknown ] && PKG=apk
[ "$PKG" != unknown ] || die "无法识别包管理器，请手动安装 strongswan 与 nftables 后重跑"

log "系统        : $DISTRO ($PKG)"
log "包管理器    : $PKG"

# ==================== 2. 环境探测 ====================
IFACE=$(ip -4 route show default 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="dev"){print $(i+1);exit}}')
[ -n "${IFACE:-}" ] || die "无法探测默认路由网卡"
LOCAL4=$(ip -4 addr show dev "$IFACE" | awk '/inet /{split($2,a,"/");print a[1];exit}')
LOCAL6=$(ip -6 addr show dev "$IFACE" | awk '/inet6 / && $2 !~ /^fe80/ {split($2,a,"/");print a[1];exit}')

PUBLIC4="${PUBLIC4:-}"
[ -n "$PUBLIC4" ] || PUBLIC4=$(curl -4 -s -m 5 https://api.ipify.org 2>/dev/null || true)
[ -n "$PUBLIC4" ] || PUBLIC4="$LOCAL4"

if [ -z "${SERVER_ID:-}" ] && [ -t 0 ]; then
  printf '请输入手机使用的服务器域名（例如 us.huxiao.ccwu.cc；直接回车使用公网 IPv4 %s）：' "$PUBLIC4"
  IFS= read -r SERVER_ID || SERVER_ID=""
fi
SERVER_ID="${SERVER_ID:-$PUBLIC4}"

# 重跑安装时默认沿用已有 PSK，避免手机上已配置的密钥失效。
# 想强制换密钥时显式传 PSK=xxx 即可。
PSK="${PSK:-}"
if [ -z "$PSK" ]; then
  for f in /etc/swanctl/swanctl.conf /etc/strongswan/swanctl/swanctl.conf; do
    [ -f "$f" ] || continue
    PSK=$(sed -n 's/^[[:space:]]*secret[[:space:]]*=[[:space:]]*//p' "$f" | head -1)
    [ -n "$PSK" ] && break
  done
fi
[ -n "$PSK" ] || PSK=$(openssl rand -hex 32)

case "$EAP_ID" in
  *[!A-Za-z0-9._@+-]*) die "EAP_ID 仅支持字母、数字及 . _ @ + -" ;;
esac

if [ "$NO_IPV6" = "1" ] || [ -z "${LOCAL6:-}" ]; then
  IPV6=0
  log "IPv6        : 未启用"
else
  IPV6=1
  log "IPv6        : $LOCAL6"
fi
log "网卡        : $IFACE"
log "本地/公网IPv4: $LOCAL4 / $PUBLIC4"
log "服务器标识  : $SERVER_ID"
log "PSK         : $PSK"

# systemd 还是 OpenRC
INIT=systemd
command -v systemctl >/dev/null 2>&1 || INIT=openrc

# ==================== 3. 安装软件包 ====================
if command -v swanctl >/dev/null 2>&1 && command -v nft >/dev/null 2>&1; then
  log "strongSwan 与 nftables 已安装，跳过安装"
else
  log "安装 strongSwan 与 nftables（$PKG）..."
  export DEBIAN_FRONTEND=noninteractive
  case "$PKG" in
    apt)
      apt-get update -qq
      # charon-systemd 提供 strongswan.service（swanctl 后端）；
      # 必须同时装，且用 --force-confold 避免 swanctl.conf 交互提示卡住安装。
      apt-get install -y -qq \
        -o Dpkg::Options::="--force-confold" \
        strongswan strongswan-swanctl charon-systemd \
        libcharon-extra-plugins libstrongswan-extra-plugins \
        nftables openssl curl >/dev/null
      dpkg --configure -a --force-confold >/dev/null 2>&1 || true
      # 禁用旧的 starter 服务，避免占用 500/4500 且不加载 swanctl.conf
      systemctl disable --now strongswan-starter.service >/dev/null 2>&1 || true ;;
    dnf|yum)
      command -v dnf >/dev/null 2>&1 && dnf install -y epel-release >/dev/null 2>&1 \
        || yum install -y epel-release >/dev/null 2>&1 || true
      if command -v dnf >/dev/null 2>&1; then
        dnf install -y strongswan strongswan-swanctl nftables openssl curl >/dev/null
      else
        yum install -y strongswan strongswan-swanctl nftables openssl curl >/dev/null
      fi ;;
    pacman)
      pacman -Sy --noconfirm strongswan nftables openssl curl >/dev/null ;;
    zypper)
      zypper --non-interactive install strongswan nftables openssl curl >/dev/null ;;
    apk)
      apk add --no-cache strongswan strongswan-swanctl nftables openssl curl >/dev/null ;;
  esac
fi

# ==================== 4. 路径与服务探测 ====================
if [ -d /etc/strongswan/swanctl ]; then
  CONF_DIR=/etc/strongswan/swanctl
else
  CONF_DIR=/etc/swanctl
  mkdir -p "$CONF_DIR"
fi
STRONGSWAN_SVC=strongswan
if [ "$INIT" = systemd ] && systemctl list-unit-files 2>/dev/null | grep -q '^strongswan-swanctl.service'; then
  STRONGSWAN_SVC=strongswan-swanctl
fi
log "配置目录    : $CONF_DIR"
log "服务名      : $STRONGSWAN_SVC ($INIT)"

# ==================== 5. sysctl ====================
mkdir -p /etc/sysctl.d
cat > /etc/sysctl.d/99-ikev2-vpn.conf <<EOF
net.ipv4.ip_forward = 1
net.ipv6.conf.all.forwarding = 1
net.ipv6.conf.default.forwarding = 1
# 开启转发后内核会自动把 accept_ra 置 0，导致实例拿不到 SLAAC 全局 IPv6 地址。
# 设为 2 表示转发开启时仍接受路由通告，避免重装后 IPv6 消失。
net.ipv6.conf.all.accept_ra = 2
net.ipv6.conf.default.accept_ra = 2
net.ipv4.conf.all.send_redirects = 0
net.ipv4.conf.all.accept_redirects = 0
EOF
sysctl -p /etc/sysctl.d/99-ikev2-vpn.conf >/dev/null 2>&1 || true
log "sysctl 已写入"

# ==================== 6. 禁用无用插件（消除日志噪音） ====================
if [ -d /etc/strongswan.d/charon ]; then
  # 注意：charon/*.conf 被 include 在 charon { plugins { ... } } 内，
  # 因此文件顶层直接写插件名，不能再套一层 charon。
  cat > /etc/strongswan.d/charon/zz-disable-unused.conf <<'EOF'
agent {
    load = no
}
tpm {
    load = no
}
EOF
fi

# ==================== 7. swanctl.conf ====================
mkdir -p "$CONF_DIR/private" "$CONF_DIR/x509"
chmod 700 "$CONF_DIR/private"
EAP_KEY="$CONF_DIR/private/mobile-vpn-server-key.pem"
EAP_CERT="$CONF_DIR/x509/mobile-vpn-server.pem"
EAP_SECRET_FILE="$CONF_DIR/private/mobile-vpn-eap-password"
if [ ! -s "$EAP_CERT" ] || [ ! -s "$EAP_KEY" ]; then
  SAN="DNS:$SERVER_ID"
  case "$SERVER_ID" in
    *:*) SAN="IP:$SERVER_ID" ;;
    ''|*[!0-9.]*) ;;
    *) SAN="IP:$SERVER_ID" ;;
  esac
  openssl req -x509 -newkey rsa:3072 -nodes -days 3650 \
    -keyout "$EAP_KEY" -out "$EAP_CERT" \
    -subj "/CN=$SERVER_ID" -addext "subjectAltName=$SAN" >/dev/null 2>&1
  chmod 600 "$EAP_KEY"
  chmod 644 "$EAP_CERT"
fi
if [ -z "$EAP_PASSWORD" ]; then
  if [ -s "$EAP_SECRET_FILE" ]; then
    EAP_PASSWORD=$(cat "$EAP_SECRET_FILE")
  else
    EAP_PASSWORD=$(openssl rand -hex 24)
  fi
fi
[ -n "$EAP_PASSWORD" ] || die "EAP 密码不能为空"
printf '%s\n' "$EAP_PASSWORD" > "$EAP_SECRET_FILE"
chmod 600 "$EAP_SECRET_FILE"

V6_CONN=""
V6_POOL=""
if [ "$IPV6" = "1" ]; then
  V6_CONN=$(cat <<EOF
    ikev2-psk-v6 {
        version = 2
        local_addrs = $LOCAL6
        remote_addrs = %any
        proposals = default,aes256-sha256-modp3072,aes128-sha256-modp3072,aes256-sha1-modp2048,aes128-sha1-modp2048,aes256-sha256-modp1536,aes128-sha256-modp1536
        pools = vpn_pool, vpn_pool6
        dpd_delay = 30s
        mobike = yes
        fragmentation = yes
        rekey_time = 4h
        local {
            auth = psk
            id = $SERVER_ID
        }
        remote {
            auth = psk
            id = %any
        }
        children {
            ikev2-psk-child-v6 {
                local_ts = 0.0.0.0/0,::/0
                esp_proposals = default,aes256-sha256-modp2048,aes128-sha256-modp2048,aes256-sha1-modp2048,aes128-sha1-modp2048
                rekey_time = 1h
                dpd_action = clear
            }
        }
    }
EOF
)
  V6_POOL=$(cat <<EOF
    vpn_pool6 {
        addrs = $POOL6
        dns = $DNS6
    }
EOF
)
fi

POOLS_LINE="vpn_pool"
LOCAL_TS="0.0.0.0/0"
[ "$IPV6" = "1" ] && POOLS_LINE="vpn_pool, vpn_pool6"
[ "$IPV6" = "1" ] && LOCAL_TS="0.0.0.0/0,::/0"

cat > "$CONF_DIR/swanctl.conf" <<EOF
connections {
${V6_CONN}
    ikev2-psk-v4 {
        version = 2
        local_addrs = $LOCAL4
        remote_addrs = %any
        proposals = default,aes256-sha256-modp3072,aes128-sha256-modp3072,aes256-sha1-modp2048,aes128-sha1-modp2048,aes256-sha256-modp1536,aes128-sha256-modp1536
        pools = $POOLS_LINE
        dpd_delay = 30s
        mobike = yes
        fragmentation = yes
        rekey_time = 4h
        local {
            auth = psk
            id = $SERVER_ID
        }
        remote {
            auth = psk
            id = %any
        }
        children {
            ikev2-psk-child-v4 {
                local_ts = $LOCAL_TS
                esp_proposals = default,aes256-sha256-modp2048,aes128-sha256-modp2048,aes256-sha1-modp2048,aes128-sha1-modp2048
                rekey_time = 1h
                dpd_action = clear
            }
        }
    }
    ikev2-eap-v6 {
        version = 2
        local_addrs = %any
        remote_addrs = %any
        proposals = default,aes256-sha256-modp3072,aes128-sha256-modp3072,aes256-sha1-modp2048,aes128-sha1-modp2048
        pools = $POOLS_LINE
        encap = yes
        dpd_delay = 30s
        mobike = yes
        fragmentation = yes
        rekey_time = 4h
        local {
            auth = pubkey
            certs = mobile-vpn-server.pem
            id = $SERVER_ID
        }
        remote {
            auth = eap-mschapv2
            id = $EAP_ID
            eap_id = $EAP_ID
        }
        children {
            ikev2-eap-child-v6 {
                local_ts = $LOCAL_TS
                esp_proposals = default,aes256-sha256-modp2048,aes128-sha256-modp2048,aes256-sha1-modp2048,aes128-sha1-modp2048
                rekey_time = 1h
                dpd_action = clear
            }
        }
    }
}
secrets {
    ike-psk {
        secret = $PSK
    }
    eap-mobile-android {
        id = $EAP_ID
        secret = $EAP_PASSWORD
    }
}
pools {
    vpn_pool {
        addrs = $POOL4
        dns = $DNS4
    }
${V6_POOL}
}
EOF
chmod 600 "$CONF_DIR/swanctl.conf"
log "swanctl.conf 已写入（$CONF_DIR）"

# 生成可由 strongSwan Android 客户端导入的配置文件。
CERT_B64=$(openssl base64 -A -in "$EAP_CERT")
UUID_RAW=$(openssl rand -hex 16)
PROFILE_UUID="${UUID_RAW:0:8}-${UUID_RAW:8:4}-${UUID_RAW:12:4}-${UUID_RAW:16:4}-${UUID_RAW:20:12}"
PROFILE_FILE="${PROFILE_FILE:-/root/huxiao-ikev2-udp.sswan}"
umask 077
cat > "$PROFILE_FILE" <<EOF
{
  "uuid": "$PROFILE_UUID",
  "name": "IKEv2 UDP ($SERVER_ID)",
  "type": "ikev2-eap",
  "remote": {"addr": "$SERVER_ID", "id": "$SERVER_ID", "cert": "$CERT_B64"},
  "local": {"id": "$EAP_ID", "eap_id": "$EAP_ID", "shared_secret": "$EAP_PASSWORD"},
  "ipv6-transport": true,
  "dns-servers": ["1.1.1.1", "8.8.8.8"]
}
EOF
chmod 600 "$PROFILE_FILE"
log "strongSwan Android 导入文件已生成：$PROFILE_FILE（含凭据，请妥善保管）"

# ==================== 8. 防火墙 ====================
MANGLE4="        ip saddr $POOL4 tcp flags syn tcp option maxseg size set $MSS
        ip daddr $POOL4 tcp flags syn tcp option maxseg size set $MSS"
MANGLE6=""
NAT6=""
if [ "$IPV6" = "1" ]; then
  MANGLE6="        ip6 saddr $POOL6 tcp flags syn tcp option maxseg size set $MSS
        ip6 daddr $POOL6 tcp flags syn tcp option maxseg size set $MSS"
  NAT6="
table ip6 nat {
    chain postrouting {
        type nat hook postrouting priority srcnat; policy accept;
        oifname \"$IFACE\" masquerade
    }
}"
fi

# 8a. nftables（系统级，默认拒绝入站）
if command -v nft >/dev/null 2>&1; then
  cat > /etc/nftables.conf <<EOF
#!/usr/sbin/nft -f
table inet filter {
    chain input {
        type filter hook input priority filter; policy drop;
        iif lo accept
        ct state established,related accept
        tcp dport 22 accept
        udp dport 500 accept
        udp dport 4500 accept
        ip protocol 50 accept
        ip6 nexthdr 50 accept
        ip protocol icmp accept
        ip6 nexthdr icmpv6 accept
    }
    chain forward {
        type filter hook forward priority filter; policy accept;
    }
}
table ip nat {
    chain postrouting {
        type nat hook postrouting priority srcnat; policy accept;
        oifname "$IFACE" masquerade
    }
}
${NAT6}
table inet mangle {
    chain forward {
        type filter hook forward priority mangle; policy accept;
${MANGLE4}
${MANGLE6}
    }
}
EOF
  nft -c -f /etc/nftables.conf || die "nftables 规则校验失败"
  log "nftables 规则已写入（默认拒绝入站，仅放行 VPN 端口 + SSH + ICMP）"
fi

# 8b. firewalld（若在用）
if [ "$INIT" = systemd ] && systemctl is-active --quiet firewalld 2>/dev/null && command -v firewall-cmd >/dev/null 2>&1; then
  firewall-cmd --permanent --add-service=ipsec >/dev/null 2>&1 || true
  firewall-cmd --permanent --add-port=22/tcp >/dev/null 2>&1 || true
  firewall-cmd --permanent --direct --add-rule ipv4 filter FORWARD 0 \
    -s "$POOL4" -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss "$MSS" >/dev/null 2>&1 || true
  if [ "$IPV6" = "1" ]; then
    firewall-cmd --permanent --direct --add-rule ipv6 filter FORWARD 0 \
      -s "$POOL6" -p tcp --tcp-flags SYN,RST SYN -j TCPMSS --set-mss "$MSS" >/dev/null 2>&1 || true
  fi
  firewall-cmd --reload >/dev/null 2>&1 || true
  log "firewalld 已放行 ipsec 服务（500/4500/ESP）"
fi

# 8c. ufw（若在用）
if command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -qi 'active'; then
  ufw allow 22/tcp >/dev/null 2>&1 || true
  ufw allow 500/udp >/dev/null 2>&1 || true
  ufw allow 4500/udp >/dev/null 2>&1 || true
  ufw allow proto esp >/dev/null 2>&1 || true
  log "ufw 已放行 22/tcp、500/udp、4500/udp、ESP"
fi

# 8d. iptables 兜底（无 nft 时）
if ! command -v nft >/dev/null 2>&1 && command -v iptables >/dev/null 2>&1; then
  iptables -I INPUT -p udp --dport 500 -j ACCEPT 2>/dev/null || true
  iptables -I INPUT -p udp --dport 4500 -j ACCEPT 2>/dev/null || true
  iptables -I INPUT -p 50 -j ACCEPT 2>/dev/null || true
  iptables -I INPUT -p icmp -j ACCEPT 2>/dev/null || true
  if [ "$IPV6" = "1" ] && command -v ip6tables >/dev/null 2>&1; then
    ip6tables -I INPUT -p 50 -j ACCEPT 2>/dev/null || true
    ip6tables -I INPUT -p ipv6-icmp -j ACCEPT 2>/dev/null || true
  fi
  log "iptables 规则已添加"
fi

# ==================== 9. 启动服务 ====================
if [ "$INIT" = systemd ]; then
  systemctl enable --now nftables >/dev/null 2>&1 || true
  nft flush ruleset 2>/dev/null || true
  nft -f /etc/nftables.conf 2>/dev/null || true
  systemctl enable --now "$STRONGSWAN_SVC" >/dev/null 2>&1 || true
  systemctl restart "$STRONGSWAN_SVC"
  sleep 2
  systemctl is-active "$STRONGSWAN_SVC" >/dev/null || die "strongSwan 启动失败，请 journalctl -u $STRONGSWAN_SVC 查看"
else
  rc-update add nftables default >/dev/null 2>&1 || true
  rc-service nftables restart >/dev/null 2>&1 || true
  rc-update add strongswan default >/dev/null 2>&1 || true
  rc-service strongswan restart >/dev/null 2>&1 || die "strongSwan 启动失败"
fi
log "服务已启动"

# ==================== 10. 输出客户端配置 ====================
echo
echo "==================== 客户端配置 ===================="
echo "类型          : IKEv2/IPsec PSK"
echo "服务器地址    : $SERVER_ID"
echo "IPsec 标识符  : $IDENTIFIER"
echo "预共享密钥    : $PSK"
echo "用户名/密码   : 留空"
echo "CA 证书       : 留空"
echo "==================================================="
echo "移动网络兼容：安装 strongSwan VPN Client，导入 $PROFILE_FILE（IKEv2/EAP，UDP 封装）"
echo
warn "云端安全组必须放行：UDP 500、UDP 4500、ESP（IP 协议号 50）"
warn "Lightsail 的 IPv4 与 IPv6 防火墙是两套，都要加“所有协议/全部”规则"
warn "ESP 不是 TCP/UDP，只放行端口不够；否则会出现“已连接但收发包为 0”"
echo
echo "验证命令："
echo "  sudo swanctl --list-sas"
echo "  sudo cat /proc/net/nf_conntrack | grep -E '10.49.0.1|fd00:dead'"
echo "  journalctl -u $STRONGSWAN_SVC -f"
