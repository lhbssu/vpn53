# 故障排查手册

按「现象 → 定位 → 修复」组织。80% 的问题落在前四节。

---

## 0. 先建立基线

任何问题先跑这四条，确认链路每一层是否正常。

**服务器上：**

```bash
systemctl is-active openvpn-server@yg
ss -ulnp | grep ':53'
sysctl net.ipv4.ip_forward
iptables -t nat -L POSTROUTING -n -v
```

期望：

```
active
UNCONN 0 0 0.0.0.0:53 0.0.0.0:* users:(("openvpn",pid=...))
net.ipv4.ip_forward = 1
MASQUERADE all -- * eth0 10.8.0.0/24 0.0.0.0/0
```

**客户端（VPN 已连接）：**

```powershell
ping 10.8.0.1 -n 3
ping 8.8.8.8 -n 3
nslookup baidu.com
curl.exe -s -m 10 ifconfig.me
```

| 第几条失败 | 故障层 | 跳到 |
|---|---|---|
| `10.8.0.1` 不通 | 隧道未建立 | §1 |
| `8.8.8.8` 不通 | 转发/NAT | §2 |
| DNS 超时 | 解析 | §3 |
| HTTP 卡住 | MTU/分片 | §4 |
| 全通但抓不到代理 | 应用层配置 | §5 |

---

## 1. 隧道未建立

### 1.1 服务没起来

```bash
systemctl status openvpn-server@yg --no-pager
journalctl -u openvpn-server@yg -n 40 --no-pager
```

常见报错与成因：

| 报错 | 成因 | 修复 |
|---|---|---|
| `Address already in use (errno=98)` | 53 被 systemd-resolved 占用 | §1.2 |
| `--ca fails ... No such file or directory` | 证书在 `/root`，被 ProtectHome 隐藏 | §1.3 |
| `Unrecognized option ... in yg.conf:NN: xxx` | 配置文件被污染（常见于粘贴命令时误追加） | §1.4 |
| `Cannot open TUN/TAP` | 内核模块缺失 | `modprobe tun`，或换支持 TUN 的实例 |
| `sndbuf/rcvbuf not supported` | DCO 模式下不支持用户态缓冲参数 | 删掉这两行 |

### 1.2 端口 53 被占用

```bash
ss -ulnp | grep ':53'
```

如果显示 `systemd-resolve`：

```bash
mkdir -p /etc/systemd/resolved.conf.d
printf '[Resolve]\nDNSStubListener=no\n' > /etc/systemd/resolved.conf.d/no-stub.conf
systemctl restart systemd-resolved
ln -sf /run/systemd/resolve/resolv.conf /etc/resolv.conf
systemctl restart openvpn-server@yg
```

改完一定要验证 DNS 仍可用：

```bash
getent hosts baidu.com
```

不通就写死解析器：

```bash
printf 'nameserver 223.5.5.5\nnameserver 119.29.29.29\n' > /etc/resolv.conf
```

### 1.3 证书路径问题

`openvpn-server@.service` 的 unit 里有 `ProtectHome=yes`，服务进程看到的 `/root`、`/home` 是**空目录**。

症状：

```
Options error: --ca fails with '/root/xxx/ca.crt': No such file or directory (errno=2)
```

修复：把证书放到 `/etc/openvpn/server/`，配置里用**相对路径**。

```bash
cp /root/vpn-pki/pki/ca.crt              /etc/openvpn/server/
cp /root/vpn-pki/pki/issued/server.crt   /etc/openvpn/server/
cp /root/vpn-pki/pki/private/server.key  /etc/openvpn/server/
cp /root/vpn-pki/pki/dh.pem              /etc/openvpn/server/
chmod 600 /etc/openvpn/server/server.key
```

配置里写 `ca ca.crt` 而不是绝对路径。

### 1.4 配置文件被污染

粘贴命令时两条命令粘连，最容易把不该有的内容写进配置。典型：

```
# 末尾多出一行命令输出
verb 3
inactive
```

```bash
# 检查有没有异常行
grep -nE '^(inactive|active|server.*\$|root@)' /etc/openvpn/server/yg.conf
```

清理并重启：

```bash
sed -i '/^inactive$/d; /^active$/d' /etc/openvpn/server/yg.conf
systemctl restart openvpn-server@yg
```

**预防**：一次只粘一行，或用 `&&` 显式串联。

### 1.5 客户端连不上，但服务端正常

客户端日志路径：

```
C:\Program Files\OpenVPN\log\yg.log
```

或 GUI 里「View Log」。

| 客户端报错 | 成因 |
|---|---|
| `Connection reset, restarting` | 端口/安全组没放行 |
| `TLS Error: TLS key negotiation failed` | UDP 被中间设备丢弃 |
| `AUTH_FAILED` | 证书不匹配（用了旧 profile） |
| `Options error: Unrecognized option` | profile 里残留了 `no-replay` 等旧选项 |
| `VERIFY ERROR: depth=0, CN=...` | CA 不匹配，重新下发 profile |

---

## 2. 隧道通但出不了网

`ping 10.8.0.1` 通、`ping 8.8.8.8` 不通。

### 2.1 IP 转发关闭

```bash
sysctl net.ipv4.ip_forward
```

若为 `0`：

```bash
echo 'net.ipv4.ip_forward = 1' > /etc/sysctl.d/99-vpn53-forward.conf
sysctl --system
```

### 2.2 NAT 规则缺失

```bash
iptables -t nat -L POSTROUTING -n -v
```

缺 MASQUERADE 就补：

```bash
NIC=$(ip route get 8.8.8.8 | awk '{print $5; exit}')
iptables -t nat -A POSTROUTING -s 10.8.0.0/24 -o "$NIC" -j MASQUERADE
netfilter-persistent save
```

### 2.3 网卡名不是 eth0

```bash
ip route get 8.8.8.8
```

看 `dev` 后面的名字。如果不是 `eth0`（常见于换了镜像/网卡重命名），所有写死 `eth0` 的规则都失效。

```bash
NIC=$(ip route get 8.8.8.8 | awk '{print $5; exit}')
iptables -t nat -A POSTROUTING -s 10.8.0.0/24 -o "$NIC" -j MASQUERADE
sed -i "s/eth0/$NIC/g" /etc/systemd/system/fq-qdisc.service
systemctl daemon-reload && systemctl restart fq-qdisc
netfilter-persistent save
```

### 2.4 FORWARD 链被 DROP

云厂商的安全组件有时会插入 FORWARD 规则：

```bash
iptables -L FORWARD -n -v
```

若默认策略是 DROP 且没有放行 tun0：

```bash
iptables -A FORWARD -i tun0 -j ACCEPT
iptables -A FORWARD -o tun0 -j ACCEPT
```

### 2.5 conntrack 表满

```bash
dmesg | grep -i 'nf_conntrack: table full'
```

有输出就加大：

```bash
sysctl -w net.netfilter.nf_conntrack_max=262144
echo 'net.netfilter.nf_conntrack_max = 262144' >> /etc/sysctl.d/99-vpn53-tune.conf
```

---

## 3. DNS 问题

### 3.1 现象

`ping 8.8.8.8` 通，浏览器域名解析失败，`nslookup` 超时。

### 3.2 服务端换更可靠的 DNS

```bash
sed -i 's/push "dhcp-option DNS .*"/push "dhcp-option DNS 223.5.5.5"/' /etc/openvpn/server/yg.conf
systemctl restart openvpn-server@yg
```

阿里云内网 DNS（`100.100.2.136`）从机房解析最快，但离开机房就失效，不建议推给客户端。

### 3.3 客户端防止 DNS 泄漏

Windows 上如果本地 DNS 优先，会出现「VPN 通但解析走本地」的情况。profile 里加：

```
block-outside-dns
```

### 3.4 验证服务端自己能否解析

```bash
getent hosts baidu.com
```

失败说明服务器 resolver 坏了，见 §1.2 尾部。

---

## 4. MTU 与分片

### 4.1 现象

- ping 通、小流量正常（打开百度首页 OK）
- 大流量卡住（视频、下载、SSH 登录后卡死）
- 浏览器部分站点白屏

### 4.2 定位

```powershell
ping <server-ip> -n 4 -l 1400 -f
```

`-f` 是不分片标志。如果 1400 失败、1300 成功，说明路径 MTU 在 1300 左右。

### 4.3 修复

**服务端**（已由脚本设置，确认存在）：

```bash
grep -E 'tun-mtu|mssfix' /etc/openvpn/server/yg.conf
```

应该是：

```
tun-mtu 1400
mssfix 1360
```

**客户端**再降一档（改 profile）：

```
tun-mtu 1280
mssfix 1240
```

验证客户端是否生效：

```powershell
ipconfig | Select-String "10.8.0"
```

MTU 列应为设定值。改了 profile 必须**断开重连**才生效。

---

## 5. 应用层

### 5.1 同时开 VPN 和代理软件

两个 TUN 网卡会抢路由表，表现为「VPN 断了、代理也断」。

规则：

- OpenVPN 占 TUN
- 代理软件用 **SOCKS 模式**（`127.0.0.1:10808`），不开 TUN

### 5.2 443 端口被 DNAT 劫持

服务器上手工加过 443 的 DNAT 转发后，浏览器报 `ERR_CERT_COMMON_NAME_INVALID`。

成因：DNAT 规则 `in` 字段是 `*`，隧道内（`tun0`）的 HTTPS 也被转发到了远端节点。

检查：

```bash
iptables -t nat -L PREROUTING -n -v
```

`in` 列（第 4 列）必须是网卡名，不能是 `*`。

修复：删掉无网卡限定的那条规则。

```bash
iptables -t nat -D PREROUTING -p tcp --dport 443 -j DNAT --to-destination <target>
netfilter-persistent save
```

确需保留 443 转发的话，规则必须带 `-i <NIC>`：

```bash
iptables -t nat -A PREROUTING -i eth0 -p tcp --dport 443 -j DNAT --to-destination <target>
```

更省事的做法是换非 443 端口，彻底避开与正常 HTTPS 的冲突。

### 5.3 分流

只想让部分流量走 VPN：

**服务端**注释掉推送的默认路由：

```
# push "redirect-gateway def1 bypass-dhcp"
```

**客户端**手动指定：

```
route-nopull
route 8.8.8.0 255.255.255.0 vpn_gateway
route 1.1.1.0 255.255.255.0 vpn_gateway
```

---

## 6. 性能与延迟

### 6.1 分段测量

```bash
# 客户端 → 服务器（物理距离，改不了）
ping <server-ip> -n 50
```

```bash
# 服务器 → 目标（选机房位置）
mtr -r -c 20 <target-ip>
```

判断：

- 第一段 10-15ms（邻省）→ 已经到物理极限
- 第一段 30ms+ → 机房太远，换近的
- 第二段高 → 目标服务器太远，或线路绕行

### 6.2 服务端已做的优化

| 项 | 作用 | 检查 |
|---|---|---|
| BBR | 高延迟链路吞吐 | `sysctl net.ipv4.tcp_congestion_control` |
| fq qdisc | 降低抖动 | `tc qdisc show dev eth0` |
| DCO | 内核转发，降 CPU 和延迟 | `journalctl -u openvpn-server@yg \| grep DCO` |
| MTU 1400 | 避免分片 | `grep tun-mtu /etc/openvpn/server/yg.conf` |
| 16MB 缓冲 | 高 BDP | `sysctl net.core.rmem_max` |

### 6.3 客户端侧

关掉网卡的中断合并与节能（Windows）：

```powershell
Get-NetAdapterAdvancedProperty -Name "以太网" | Where-Object {$_.DisplayName -match "Interrupt|Energy|Green"}
```

逐项禁用：

```powershell
Disable-NetAdapterAdvancedProperty -Name "以太网" -DisplayName "Interrupt Moderation"
```

高性能电源计划：

```powershell
powercfg /setactive 8c5e7fda-e8bf-4a96-9a85-a6e23a8c635c
```

### 6.4 基准参考

同城/邻省到服务器的正常 RTT：

| 距离 | 期望 RTT |
|---|---|
| 同城 | 1-5ms |
| 邻省 | 8-15ms |
| 跨 2-3 省 | 20-30ms |
| 跨境（港/日） | 30-50ms |

超过这个范围说明链路绕行或拥塞。

---

## 7. 其他

### 7.1 apt 锁冲突

```
Could not get lock /var/lib/dpkg/lock-frontend. It is held by process NNNN (unattended-upgr)
```

**不要删锁文件。** 正确做法：

```bash
systemctl stop unattended-upgrades
pkill -f unattended-upgr
dpkg --configure -a
apt-get install -y <package>
```

或者带超时等待：

```bash
apt-get -o DPkg::Lock::Timeout=600 install -y <package>
```

### 7.2 重启后配置丢失

逐个确认：

```bash
systemctl is-enabled openvpn-server@yg
systemctl is-enabled fq-qdisc
systemctl is-enabled netfilter-persistent
grep MASQUERADE /etc/iptables/rules.v4
sysctl net.ipv4.ip_forward
```

任何一项缺失 → 重跑 `vpn53.sh`（幂等，不会重复添加规则）。

### 7.3 镜像/迁移

用云厂商的「自定义镜像」最省事，配置全部保留，只需：

1. 新实例安全组放行 UDP 53
2. 客户端 profile 里的 `remote` 改成新公网 IP

跨厂商迁移，在新机器上重跑 `vpn53.sh`，然后把客户端 profile 里的 IP 换掉即可（证书不用换，除非想重签）。

### 7.4 日志位置

| 内容 | 路径 |
|---|---|
| 服务日志 | `journalctl -u openvpn-server@yg` |
| 在线客户端 | `/var/log/openvpn-status.log` |
| 客户端 profile | `/root/client-<name>.ovpn` |
| PKI | `/root/vpn-pki/pki/` |
| 防火墙 | `/etc/iptables/rules.v4` |
| 服务端配置 | `/etc/openvpn/server/yg.conf` |
