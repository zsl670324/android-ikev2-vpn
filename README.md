# Android 原生 IKEv2/IPsec VPN 一键部署

用单个 bash 脚本把 Linux VPS 部署成 IKEv2/IPsec VPN 服务端。Android 11+（含 Android 17）使用**系统自带 VPN 客户端**即可连接，无需安装任何第三方 App，无需导入证书。支持 IPv4/IPv6 双栈全流量隧道。

## 特性

- 单文件脚本，幂等可重复执行
- PSK 认证，手机端只需填 3 项（服务器地址、标识符、密钥）
- IPv4/IPv6 双栈：客户端同时获得 `10.49.0.0/24` 与 `fd00:dead:beef:4900::/64` 地址，TS 为 `0.0.0.0/0, ::/0`
- IPv4 出口 MASQUERADE，IPv6 出口 NAT66
- 系统防火墙默认拒绝入站，仅放行必要端口（含 DHCPv6 546/udp）及 `EXTRA_TCP_PORTS`（默认放行 8000/tcp），避免 DHCPv6 租约丢失导致 IPv6 消失
- MSS 钳制 1360，解决"连上但网页打不开"
- 自动识别主流发行版与防火墙后端

## 支持的系统

| 发行版 | 包管理器 |
| --- | --- |
| Debian / Ubuntu / Linux Mint / Raspberry Pi OS / Kali / Pop!_OS | apt |
| RHEL / CentOS Stream / Rocky / AlmaLinux / Fedora / Oracle Linux | dnf / yum（自动引导 EPEL） |
| Arch / Manjaro / EndeavourOS | pacman |
| openSUSE Leap / Tumbleweed / SLES | zypper |
| Alpine Linux | apk（OpenRC） |

## 支持的防火墙

- **nftables**（默认，写入 `/etc/nftables.conf`）
- **firewalld**（自动 `add-service=ipsec`）
- **ufw**（放行 500/4500/ESP/22 及额外 TCP 端口）
- **iptables**（无 nft 时兜底）

## 一键安装

在 VPS 上以 root 执行：

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/zsl670324/android-ikev2-vpn/main/ikev2-install.sh)
```

或下载后执行：

```bash
curl -fsSL -o ikev2-install.sh https://raw.githubusercontent.com/zsl670324/android-ikev2-vpn/main/ikev2-install.sh
bash ikev2-install.sh
```

也可以用仓库内的 `quick-install.sh`：

```bash
bash <(curl -fsSL https://raw.githubusercontent.com/zsl670324/android-ikev2-vpn/main/quick-install.sh)
```

### 可选环境变量

```bash
SERVER_ID=us.huxiao.ccwu.cc PSK=xxxx bash ikev2-install.sh   # 指定服务器标识与密钥
NO_IPV6=1 bash ikev2-install.sh                              # VPS 无 IPv6 出网时
EXTRA_TCP_PORTS="8000 8080" bash ikev2-install.sh            # 额外放行 TCP 端口（默认 8000，空格分隔）
EXTRA_TCP_PORTS="" bash ikev2-install.sh                     # 不额外放行 TCP 端口
POOL4=10.49.0.0/24 POOL6=fd00:dead:beef:4900::/64 bash ikev2-install.sh
DNS4=1.1.1.1,8.8.8.8 DNS6=2606:4700:4700::1111,2001:4860:4860::8888 bash ikev2-install.sh
```

## 安装后必须人工完成

脚本无法操作云端安全组，请在云厂商控制台放行：

| 协议/端口 | 用途 |
| --- | --- |
| UDP 500 | IKE 握手 |
| UDP 4500 | NAT-T 数据 |
| **IP 协议号 50 (ESP)** | 无 NAT 直连时的加密数据 |
| TCP 8000（或 `EXTRA_TCP_PORTS` 指定端口） | 脚本默认放行的额外 TCP 服务端口 |

⚠️ ESP 不是 TCP/UDP，只放行端口不够。Lightsail 里选"所有协议 / All"。Lightsail 的 IPv4 与 IPv6 防火墙是两套独立规则，都要加。

## 手机端配置

设置 → 网络和互联网 → VPN → 添加 VPN 配置：

| 字段 | 值 |
| --- | --- |
| 类型 | IKEv2/IPsec PSK |
| 服务器地址 | 脚本打印的公网 IPv4 |
| IPsec 标识符 | `android`（脚本打印值） |
| IPsec 预共享密钥 | 脚本打印的 PSK |
| 用户名/密码 | 留空 |
| CA 证书 | 留空 |

> **中国移动网络注意**：移动网络会拦截 ESP（协议 50）。用 IPv6/域名接入时 IKE 能连上但数据全丢，表现为"已连接但上不了网、检测不到 IPv6"。服务器地址必须填 **IPv4 地址**，走 NAT-T/UDP 4500。联通网络无此限制。隧道内部仍是 IPv4/IPv6 双栈，与手机用哪个地址接入无关。

## 排障

```bash
sudo swanctl --list-sas                                      # 查看 SA 与收发包计数
sudo cat /proc/net/nf_conntrack | grep -E '10.49.0.1|fd00:dead'  # 查看隧道内连接
journalctl -u strongswan -f                                  # 实时日志
sudo nft list ruleset                                        # 防火墙规则
```

常见现象：

| 现象 | 原因 / 处理 |
| --- | --- |
| 连上但收发包都是 0 | 云端未放行 ESP（协议 50） |
| 连上能 ping 但网页打不开 | MSS 黑洞，检查 MSS=1360 钳制规则 |
| 移动网络连上但上不了网 | 服务器地址改填 IPv4 地址 |
| IPv6 网站不通 / IPv6 连 SSH 卡住 | 先 `ip -6 addr show dev ens5` 看是否有 `2406:.../128` 全局地址；无地址多半是 DHCPv6(546/udp) 被防火墙挡住，重跑本脚本或手动放行 `udp dport 546` 后 `systemctl restart systemd-networkd`；VPS 无 IPv6 出网则用 `NO_IPV6=1` 重装 |

## 实现说明

- strongSwan 6.x，使用 `swanctl.conf`
- 两条连接分别绑定 VPS 的本地 IPv4/IPv6 地址，避免 `%any` 导致匹配问题
- 客户端 IDi 接受任意值（PSK 无绑定），"IPsec 标识符"填什么都可以
- 服务端 IDr 设为脚本探测的公网地址或 `SERVER_ID`
- 禁用无用的 `tpm` / `agent` 插件，日志干净
- 通过 IKEv2 CP 下发 `DNS4` / `DNS6`，全流量隧道内解析，避免 DNS 泄露

## License

MIT

## iOS 客户端（系统原生 VPN，无需 App）

安装脚本会同时生成 `/root/huxiao-ikev2-ios.mobileconfig`（IKEv2/EAP，含服务器证书和账号）。

安装步骤：
1. 把 `.mobileconfig` 传到 iPhone（AirDrop / 邮件附件 / 文件 App）
2. 点击文件 → 系统弹出"安装描述文件" → 输入锁屏密码确认
3. 安装后：设置 → 通用 → VPN → 会出现 "IKEv2 VPN" → 打开连接

描述文件内含明文密码，请妥善保管，不要外传。iOS 原生 IKEv2 会忽略服务端 CP 下发的 DNS，因此描述文件内已显式写入 `DNS`（与 `DNS4` / `DNS6` 一致），确保流量走隧道解析。

## DNS 泄露注意事项

- **安卓不要同时开启「私人 DNS」指定主机名**：严格模式的 DoT 会覆盖 VPN 下发的 DNS，导致查询绕过隧道发到该 DoT 服务器。连 VPN 时请把私人 DNS 设为「关闭」或「自动」。
- 服务器地址填**公网 IP** 可避免连接建立前的明文域名解析。
- 可通过 `DNS4` / `DNS6` 更换隧道内 DNS（默认 `1.1.1.1,8.8.8.8` 与 `2606:4700:4700::1111,2001:4860:4860::8888`），安卓与 iOS 两端都会同步。
- 验证：连接后访问 dnsleaktest.com，结果应只显示 Cloudflare/Google 等隧道内 DNS 的出口 IP，而不应出现本地运营商 DNS。

## 卸载

```bash
bash ikev2-install.sh uninstall              # 卸载配置，保留软件包，自动备份凭据
PURGE_PKGS=1 bash ikev2-install.sh uninstall  # 连软件包一起卸载
```

卸载会停止服务、清除配置与证书、恢复 sysctl 与防火墙（保留 SSH），并把凭据备份到 `/root/ikev2-backup-<时间戳>/`，方便以后重装沿用 PSK。