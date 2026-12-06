# vpn53

一键在 VPS 上部署 **OpenVPN over UDP/53** 服务端。

面向的场景很具体：**网络只放行 UDP 53（DNS 端口）出站**，其他端口一概被拦。把 VPN 隧道跑在 53 上，是这类环境里最省事、最稳的穿透方式。

零配置：公网 IP、网卡、发行版、包管理器、服务名全部自动探测，拿到就跑。

```bash
# 一条命令（需要 root）
curl -fsSL https://raw.githubusercontent.com/lhbssu/vpn53/main/vpn53.sh | sudo bash
```

> 推荐下载后审阅再执行：
> ```bash
> curl -fsSLO https://raw.githubusercontent.com/lhbssu/vpn53/main/vpn53.sh
> less vpn53.sh
> sudo bash vpn53.sh
> ```

---

## 为什么不做成 SoftEther

很多人会先想到 SoftEther，因为它自带 "OpenVPN Clone"。实测结论：**它的 OpenVPN 实现是残缺的**。

| 现象 | 原因 |
|---|---|
| 客户端日志刷 `bad packet ID (may be a replay)` | SoftEther 数据通道 packet-id 构造不符合 OpenVPN 规范 |
| 加 `no-replay` 后不报错，但 `ping` 网关仍不通 | 服务端也在丢弃客户端的包，双向不兼容 |
| 升级 4.31 → 4.44 依旧 | 该模块多年未修 |

结论：要跑 OpenVPN，就用**真正的 OpenVPN 服务端**。本项目就是这么做的，客户端 2.5 / 2.6 / 2.7 全兼容，不再需要任何 hack 参数。

---

## 特性

- **UDP 53 监听** — 天然穿过只放行 DNS 的网关
- **DCO 内核加速** — 内核态数据面，延迟和吞吐都优于用户态（内核支持时自动启用）
- **BBR + fq** — 高延迟链路吞吐更好，大流量时游戏/语音包不被排队
- **MTU 1400 + MSS 1360** — 避免 UDP 封装后的分片丢包
- **幂等** — 重复执行不会破坏已有配置，可安全重跑
- **零配置** — 公网 IP、网卡、发行版、包管理器、服务名全部自动探测，拿到就跑
- **端口自动回退** — 53 被别的进程占用时自动换到 5353/5533，不会失败退出
- **开箱即用** — 自动生成 PKI，直接产出内嵌证书的 `.ovpn`，导入即用
- **systemd 全托管** — 服务、防火墙、qdisc 全部开机自恢复

---

## 仓库结构

```
.
├── vpn53.sh                  UDP/53 隧道部署
├── scripts/
│   └── lint.sh               本地静态检查（bash -n + shellcheck + shfmt）
├── docs/
│   └── troubleshooting.md    完整排查手册
├── examples/
│   └── client-template.ovpn  客户端配置模板（占位符，勿直接用）
├── CHANGELOG.md
├── LICENSE                   MIT
└── .github/workflows/lint.yml  CI（可选，需 token 带 workflow scope）
```

---

## 要求

| 项目 | 要求 |
|---|---|
| 系统 | Debian 11+ / Ubuntu 20.04+ / RHEL 8+ / Rocky / Alma / Fedora |
| 架构 | x86_64 / arm64，任意 VPS 或自建 |
| 权限 | root |
| 云厂商 | 任意。公网 IP 自动探测支持阿里云、腾讯云、AWS、GCP、Azure、DigitalOcean，其余走公共 IP 服务 |
| 端口 | 安全组放行 **UDP 53**、**TCP 22** |
| 桌面系统 | 不支持（需要 systemd + root，建议用 VPS） |

> 部分云厂商禁止绑定 53 端口（视作 DNS 服务）。阿里云、腾讯云、Vultr、DigitalOcean 实测可用。若 53 不可用，脚本会自动回退到 5353 并提示。

---

## 先看一眼再动手

不确定环境是否满足，跑预检模式，**不写任何东西**：

```bash
bash vpn53.sh --check
```

输出类似：

```
==> Preflight
[info] system: Debian GNU/Linux 12 (bookworm)
[ ok ] package manager: apt
[ ok ] interface: eth0
[ ok ] public ip: 203.0.113.10 (auto)
[info] kernel: 6.8.0-45-generic  arch: x86_64

==> Port 53/udp
[ ok ] free

Preflight complete - nothing was changed.
  system   : Debian GNU/Linux 12 (bookworm) (pkg: apt)
  iface    : eth0
  public ip: 203.0.113.10
  listen   : udp/53
  tunnel   : 10.8.0.1/24  mtu 1400

Run without --check to deploy.
```

---

## 快速开始

### 1. 部署

```bash
sudo bash vpn53.sh
```

跑完会打印类似：

```
=================== done ====================
  endpoint   : 47.97.154.68:53/udp
  tunnel     : 10.8.0.1/24  mtu 1400
  profile    : /root/client-yg.ovpn
```

### 2. 放行安全组

云控制台 → 安全组 → 入方向，加：

| 协议 | 端口 | 用途 |
|---|---|---|
| UDP | 53 | 隧道 |
| TCP | 22 | SSH |

### 3. 下载客户端配置

```bash
# 在你自己电脑上执行
scp root@47.97.154.68:/root/client-yg.ovpn .
```

Windows 上建议放到：

```
C:\Program Files\OpenVPN\config\
```

### 4. 连接

装 [OpenVPN GUI](https://openvpn.net/community-downloads/) 或 OpenVPN Connect，托盘右键 → Connect。

**不弹用户名密码** —— 认证走的是证书（mTLS），`.ovpn` 里已经内嵌了客户端证书和私钥。

### 5. 验证

```powershell
ping 10.8.0.1 -n 3          # 隧道内网关
ping 8.8.8.8 -n 3           # 出网
curl.exe -s ifconfig.me     # 应返回服务器公网 IP
```

三条都正常就完成了。

---

## 参数

```bash
bash vpn53.sh --help
```

| 参数 | 默认 | 说明 |
|---|---|---|
| `-p, --port` | `53` | UDP 监听端口 |
| `-n, --net` | `10.8.0.0/24` | 隧道网段（仅支持 /24） |
| `-c, --client` | `yg` | 客户端证书 CN |
| `-m, --mtu` | `1400` | 隧道 MTU |
| `--ip` | 自动 | 覆盖公网 IP 检测 |
| `-f, --force` | 否 | 覆盖已有服务端配置 |
| `--no-tune` | 否 | 跳过内核调优 |
| `--no-port-fallback` | 否 | 端口被占时直接失败，不自动换端口 |
| `--check` | — | 只做预检，不改动任何东西 |
| `--uninstall` | — | 卸载服务、配置、防火墙规则 |

不传任何参数就是最短路径，一切自动：

```bash
sudo bash vpn53.sh
```

也可以用环境变量：

```bash
VPN_PORT=53 CLIENT_NAME=phone sudo -E bash vpn53.sh
```

---

## 多设备

每台设备一张独立证书，便于单独吊销：

```bash
cd /root/vpn-pki
./easyrsa --batch build-client-full phone nopass
```

然后按 `/root/client-yg.ovpn` 的格式，把这两段替换成新的：

```bash
sed -n '/BEGIN CERTIFICATE/,/END CERTIFICATE/p' /root/vpn-pki/pki/issued/phone.crt
cat /root/vpn-pki/pki/private/phone.key
```

吊销某台设备：

```bash
cd /root/vpn-pki
./easyrsa --batch revoke phone
./easyrsa gen-crl
cp pki/crl.pem /etc/openvpn/server/
echo 'crl-verify crl.pem' >> /etc/openvpn/server/yg.conf
systemctl restart openvpn-server@yg
```

---

## 日常运维

```bash
# 在线客户端
cat /var/log/openvpn-status.log

# 服务状态
systemctl status openvpn-server@yg

# 实时日志
journalctl -u openvpn-server@yg -f

# 重启
systemctl restart openvpn-server@yg

# 防火墙规则
iptables -t nat -L POSTROUTING -n -v
iptables -t nat -L PREROUTING  -n -v
```

---

## 常见问题

完整版见 [docs/troubleshooting.md](docs/troubleshooting.md)，这里列最高频的几条。

<details>
<summary><b>53 端口被 systemd-resolved 占用，服务起不来</b></summary>

```
Options error: --dh fails with ... Address already in use (errno=98)
```

`systemd-resolved` 的 DNS stub 绑在 `127.0.0.53:53`，OpenVPN 要绑 `0.0.0.0:53`，通配地址与子地址冲突。

脚本已自动处理（写 `/etc/systemd/resolved.conf.d/no-stub.conf`）。手动修：

```bash
printf '[Resolve]\nDNSStubListener=no\n' > /etc/systemd/resolved.conf.d/no-stub.conf
systemctl restart systemd-resolved
ln -sf /run/systemd/resolve/resolv.conf /etc/resolv.conf
systemctl restart openvpn-server@yg
```
</details>

<details>
<summary><b>证书放在 /root 下，服务读不到</b></summary>

```
Options error: --ca fails with '/root/pki/ca.crt': No such file or directory (errno=2)
```

`openvpn-server@.service` 带 `ProtectHome=yes`，把 `/root` 整个隐藏成空目录。证书必须放 `/etc/openvpn/server/`，脚本已这么做。
</details>

<details>
<summary><b>浏览器报 ERR_CERT_COMMON_NAME_INVALID</b></summary>

服务器上手工加过 443 的 DNAT，但没限定入站网卡，隧道内的 HTTPS 被一并劫持到了别的服务器。

检查：

```bash
iptables -t nat -L PREROUTING -n -v | grep 443
```

第 4 列（`in`）必须是网卡名，不能是 `*`。

删掉那条规则：

```bash
iptables -t nat -D PREROUTING -p tcp --dport 443 -j DNAT --to-destination <目标>
netfilter-persistent save
```

如果确实需要 443 转发，必须带 `-i <网卡>`，并且优先考虑换用非 443 端口，彻底避开与正常 HTTPS 的冲突。
</details>

<details>
<summary><b>连上了、ping 网关通，但网页打不开</b></summary>

按顺序测：

```powershell
ping 10.8.0.1 -n 3      # 不通 → 隧道问题
ping 8.8.8.8 -n 3       # 不通 → NAT/转发问题
nslookup baidu.com      # 超时 → DNS 问题
```

- `10.8.0.1` 不通 → SecureNAT/NAT 规则缺失，重跑脚本
- `8.8.8.8` 不通 → `sysctl net.ipv4.ip_forward` 应为 `1`
- DNS 超时 → 服务端配置里换 DNS，或在客户端加 `block-outside-dns`
- 全通但网页卡 → MTU 分片，客户端加 `tun-mtu 1280`
</details>

<details>
<summary><b>apt 报「Could not get lock ... held by unattended-upgr」</b></summary>

```bash
systemctl stop unattended-upgrades
pkill -f unattended-upgr
dpkg --configure -a
```

**不要删锁文件。** 脚本已在部署时禁用自动更新。
</details>

<details>
<summary><b>OpenVPN 2.6+ 报 no-replay 是未知选项</b></summary>

2.6 起移除了 `--no-replay`。这个选项只在配合 SoftEther 的残缺 OpenVPN 实现时才需要，用本项目（标准 OpenVPN 服务端）不需要，配置里也不要写。
</details>

<details>
<summary><b>延迟高 / 打游戏卡</b></summary>

先分段：

```bash
# 客户端 → 服务器
ping <server-ip> -n 50
```

```bash
# 服务器 → 目标
mtr -r -c 20 <target-ip>
```

如果第一段已经是 10-15ms（同城/邻省），那是物理极限，软件调不动。剩下的延迟全在「服务器 → 目标」这段，只能靠**选更近的机房**或**给目标选更近的区服**解决。

服务端能做的已经做完了：BBR、fq、DCO、MTU 1400。抖动（不是平均延迟）主要由 `fq` 队列和 MTU 控制，脚本已启用。
</details>

---

## 安全说明

- 服务端使用 **mTLS**（双向证书认证），没有证书无法握手
- 私钥权限 `600`，仅在 `/etc/openvpn/server/` 和 `/root/vpn-pki/`
- 建议定期轮换：删除 `pki/` 重跑脚本即可签一套新的
- 本项目不处理隐蔽性：UDP 53 的流量特征仍然可被 DPI 识别。需要抗审查场景请叠加 REALITY / WebSocket + CDN 等外层
- 请遵守所在网络与所在地区的相关规定，仅用于自己拥有或已获授权的网络环境

---

## 卸载

```bash
sudo bash vpn53.sh --uninstall
```

删除服务、配置、iptables 规则和 qdisc 服务，保留 PKI（如需彻底删除：`rm -rf /root/vpn-pki`）。

---

## License

[MIT](LICENSE)
