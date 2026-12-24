# 生产配置模板汇总

> 本文档中所有 IP（如 `203.0.113.10`、`198.51.100.20`、`172.29.67.2`）均为 RFC 5737 / 内网示例占位符，部署时按目标落地机实际探测结果替换。

---

## 1. `/etc/sysctl.d/99-ssfp.conf`（SSFP 窗口缩放与长连接调优）

```ini
# Windows wscale 8 需要接收缓冲上限 >= 12 MB，Android wscale 9 需要 >= 24 MB
net.ipv4.tcp_rmem = 4096 131072 33554432
# 长连接空闲后不回退慢启动
net.ipv4.tcp_slow_start_after_idle = 0
```

## 2. `/etc/sysctl.d/99-ssfp-latency.conf`（双段 RTT 整形必需）

```ini
# 必须开启 conntrack 包计数，否则 nftables 中 ct original packets 恒为 0
net.netfilter.nf_conntrack_acct = 1
```

---

## 3. `/etc/ssfp/config.toml`（SSFP 生产配置）

```toml
# 监听地址：
# - 经 WireGuard 中转隧道接入时，推荐仅听隧道内网口（例如 172.29.67.2:8388），公网不暴露端口
# - 公网直连接入时，写 "0.0.0.0:8388"
listen = "172.29.67.2:8388"
method = "2022-blake3-aes-128-gcm"

# 服务端 PSK：新安装用 `openssl rand -base64 16` 生成；已有部署切勿修改此行！
password = "<SERVER_PSK_BASE64_16B>"

# 写进链接和订阅的公网地址（消除 ssfp check 警告）
public_host = "203.0.113.10"

# 显式指定出口公网 IPv4 与 eBPF 挂接网卡
egress_v4 = "203.0.113.10"
syn_rewrite_iface = "eth0"

# 设备未指定模板时的默认模板
default_template = "apple"

udp = true
block_quic = true      # 丢弃 UDP 443（QUIC），让浏览器回落 TCP 以生效 SYN 指纹与时序整形
udp_idle_s = 120
block_private = true   # 拒绝经代理访问内网地址
first_data_wait_ms = 50
connect_timeout_s = 10
prefer_ipv4 = true     # 若落地机无公网 IPv6，强烈建议开启以避免无效探测
tcp_keepalive_s = 30
tcp_idle_s = 600
dns_timeout_s = 5
dns_cache_s = 60

# 管理看板仅听本机，通过 SSH 端口转发访问
console_listen = "127.0.0.1:43480"
state_dir = "/var/lib/ssfp"
log = "/dev/null"

# 若内核支持 bbr 且为公网直连可设为 "bbr"；经本地 WG 中转时留空即可
client_congestion = ""
```

权限建议：`chown root:ssfp-lab /etc/ssfp/config.toml && chmod 640 /etc/ssfp/config.toml`。

---

## 4. `/etc/systemd/system/ssfp.service`（最小权限生产单元）

```ini
[Unit]
Description=ssfp Shadowsocks 2022 server (egress fingerprint follows client OS)
# 若监听 WireGuard 内网口，将 wg-quick@wg0.service 替换为实际隧道单元；公网监听可省略该项
After=network-online.target wg-quick@wg0.service
Wants=network-online.target wg-quick@wg0.service

[Service]
Type=simple
User=ssfp-lab
Group=ssfp-lab
ExecStart=/usr/local/bin/ssfp /etc/ssfp/config.toml
StateDirectory=ssfp
StateDirectoryMode=0700
WorkingDirectory=/var/lib/ssfp
UMask=0077
LimitCORE=0
LimitNOFILE=65536
LimitMEMLOCK=infinity
AmbientCapabilities=CAP_NET_ADMIN CAP_BPF CAP_PERFMON
CapabilityBoundingSet=CAP_NET_ADMIN CAP_BPF CAP_PERFMON
PrivateTmp=yes
ProtectSystem=strict
ProtectHome=on
PrivateDevices=yes
NoNewPrivileges=true
ProtectKernelTunables=yes
ProtectControlGroups=true
RestrictNamespaces=yes
RestrictAddressFamilies=AF_INET AF_INET6 AF_NETLINK AF_UNIX
Restart=on-failure
RestartSec=2

[Install]
WantedBy=multi-user.target
```

---

## 5. `/etc/ssfp/latency.conf`（双段 RTT 时序整形配置）

```bash
# 出口网卡与公网 IPv4（填 "auto" 将通过 `ip -4 route get 1.1.1.1` 自动探测）
IFACE="eth0"
EGRESS_IP="auto"

# SSFP 运行用户名（用于 nftables meta skuid 进程级精准匹配，避免误伤其他服务）
SSFP_USER="ssfp-lab"

# 绕过整形的白名单 IP/CIDR（空格分隔；按实际中转机与管理白名单 IP 补充）
BYPASS_IPV4="198.51.100.20 127.0.0.0/8 10.0.0.0/8 172.16.0.0/12 192.168.0.0/16"

# 第一段（握手）：入站 SYN-ACK 延迟（建议设为客户端到落地机真实往返 RTT 减 15~25ms）
HANDSHAKE_DELAY_MS=145
HANDSHAKE_JITTER_MS=6

# 第二段（传输）：出站 0 载荷纯 TCP ACK 延迟（严格 0 抖动 FIFO，防同流 ACK 乱序）
ACK_DELAY_MS=145

# 纯 ACK 延迟起始阈值（出站包序号严格大于此值才延迟）
# 实测最优值为 2（仅跳过包 1 SYN 与包 2 三次握手 ACK，接管包 4 ServerHello 确认 ACK）
# 切勿随意改为 5，否则会漏出 TLS 握手期裸 RTT 导致 Aroma 等检测站掉分
ACK_START_ORIG_PKTS=2

# 高并发防丢包队列上限
IFB_DEV="ssfpifb0"
IFB_TXQLEN=1000
IFB_NETEM_LIMIT=2000
ACK_NETEM_LIMIT=4000
```

---

## 6. `/etc/systemd/system/ssfp-latency.service`

```ini
[Unit]
Description=SSFP 日常代理双段 TCP 时序整形服务
Wants=network-online.target
After=network-online.target ssfp.service
PartOf=ssfp.service
StartLimitIntervalSec=300
StartLimitBurst=4

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/usr/local/sbin/ssfp-latency start
ExecStop=/usr/local/sbin/ssfp-latency stop
Restart=on-failure
RestartSec=10s
TimeoutStartSec=45s
TimeoutStopSec=10s
UMask=0077
NoNewPrivileges=yes
ProtectHome=true
PrivateTmp=true

[Install]
WantedBy=multi-user.target
```

---

## 7. nftables 增量放行示例（零断流）

假设落地机已有表 `inet <ALLOWLIST_TABLE>`，其中 `wg0` 的默认拦截规则位于某个 `handle`：

```bash
# 1. 查出 wg0 drop 规则句柄
DROP_HANDLE=$(nft -a list table inet <ALLOWLIST_TABLE> \
  | awk '/iifname "wg0" counter.*drop/ {for(i=1;i<=NF;i++) if($i=="handle") print $(i+1)}' | head -n1)

# 2. 在 drop 之前热插入 TCP + UDP 8388 放行规则（零断流）
nft insert rule inet <ALLOWLIST_TABLE> input position "$DROP_HANDLE" \
  iifname "wg0" ip saddr 172.29.67.1 ip daddr 172.29.67.2 tcp dport 8388 counter accept
nft insert rule inet <ALLOWLIST_TABLE> input position "$DROP_HANDLE" \
  iifname "wg0" ip saddr 172.29.67.1 ip daddr 172.29.67.2 udp dport 8388 counter accept

# 3. 将同样两行写入对应的持久化 .nft 文件，并用 --check 验证语法
nft --check -f /etc/<allowlist-dir>/allowlist.nft
```
