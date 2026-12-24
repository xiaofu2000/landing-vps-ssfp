---
name: landing-vps-ssfp
description: >-
  将 Linux 落地 VPS（家宽或独享出口机）部署并加固为生产级 SSFP（Shadowsocks 2022 + TC eBPF
  出站 TCP 指纹伪装）加内核级双段 RTT 时序整形（握手 SYN-ACK + 传输期纯 TCP ACK 延迟）。
  当用户要求在新落地 VPS 上安装或从实验态升级 SSFP、消除 SSFP 体检告警、配置多系统设备指纹模板，
  或在落地机上部署无 WireGuard 依赖、零误伤、可回滚的 TCP RTT 时序整形时使用本 Skill。
---

# 落地 VPS 生产级 SSFP 与双段 RTT 时序整形部署手册

本 Skill 用于将一台 Linux 落地 VPS（推荐 Debian / Ubuntu、KVM 或独立物理机、内核 ≥ 5.10）配置为：
1. **生产级 SSFP 服务端**（Shadowsocks 2022 多用户 + `eth0 egress` TC eBPF 改写 TCP SYN 指纹 + NTP 时间同步 + 内核缓冲调优）；
2. **内核级双段 RTT 时序整形**（`ssfp-latency`：入站 `SYN-ACK` 延迟 + 传输期 0 载荷出站纯 TCP `ACK` FIFO 延迟，进程级 `ct mark` 隔离，零误伤、零丢包、可一键回滚）。

> 详细配置模板见 [references/templates.md](./references/templates.md)，RTT 原理与调参依据见 [references/rtt-shaping-guide.md](./references/rtt-shaping-guide.md)，故障排查见 [references/troubleshooting.md](./references/troubleshooting.md)。

---

## 一、安全红线（严禁违反）

1. **不破坏现有服务与管理通道**：绝不修改 `sshd_config`、SSH 密钥或登录用户；若宿主机已有其他代理服务（如 `danted`、Xray、WireGuard 隧道），完整保留作为回退备份，严禁卸载或重启原有隧道。
2. **防火墙仅允许增量放行与独立表**：绝不执行 `nft flush ruleset`、绝不启用未开启的防火墙、绝不更改默认策略。对已有 `nftables` 白名单表，只在其 `drop` 规则前用 `handle` 精准 `insert` 新规则，并持久化后运行 `nft --check` 校验。
3. **保护已有服务端 PSK**：若机器已安装 `ssfp`，**严禁执行 `ssfp init --force` 或改动 `/etc/ssfp/config.toml` 中的 `password`**，以免所有客户端密钥失效。
4. **先备份、后变更**：修改任何系统配置前，将原文件备份到 `/var/backups/ssfp-before-prod-<UTC时间戳>/`（权限 `700`）。
5. **不触碰用户本机 VPN 状态**：绝不私自断开或重连用户本机 VPN 客户端；绝不重启远程服务器。
6. **凭据保密**：服务端 PSK、设备密钥、`ss://` 链接和看板令牌（`/var/lib/ssfp/admin.token`）属于机密凭据，严禁写入代码仓库、日志或公开工具。

---

## 二、前置信息收集

仅询问缺失且必需的信息；能从服务器探测到的信息先探测，不要反复打扰用户：

| 参数 | 是否必需 | 默认值 / 说明 |
|---|---|---|
| 落地机 SSH 目标 | 必需 | 主机、端口、登录方式（密钥或密码） |
| 监听模式与地址 | 建议确认 | 若机器存在中转 WireGuard 网卡（如 `wg-*`），**优先建议仅监听 WG 内网 IP**（如 `172.29.67.2:8388`），公网不暴露端口；否则监听 `0.0.0.0:8388` |
| 出口公网 IPv4 | 自动探测 | 通过 `ip -4 route get 1.1.1.1` 提取 |
| 需要启用的设备模板 | 可选 | 默认创建用户 `daily`，启用 `apple`、`windows`、`android`（`ssfp ctl user add` 会自动生成全套默认设备） |
| RTT 时序整形目标延迟 | 可选 | 若用户不启用整形可跳过阶段 3；启用时推荐设为 **客户端到落地机真实往返延迟减 15~25 ms**（例如中美常见 `170 ms` → `HANDSHAKE_DELAY_MS=145`、`ACK_DELAY_MS=145`） |
| 白名单绕过 IP | 自动探测 | 自动采集现有防火墙中的中转机/管理机白名单 IP，避免对管理或回源连接施加整形 |

---

## 三、标准执行流程

### 阶段 1：只读环境预检

一次性通过 SSH 执行只读探测，核实以下信息后再动手：

```bash
uname -m; uname -r
cat /etc/os-release | head -n 3
systemd-detect-virt || true; systemd-detect-virt -c || true
ip -4 a; ip -4 route get 1.1.1.1; ip -6 route show
ss -tulnp
timedatectl status || true
sysctl net.ipv4.tcp_rmem net.netfilter.nf_conntrack_acct 2>&1 || true
tc qdisc show
nft list ruleset 2>/dev/null | head -n 80 || true
command -v ssfp && ssfp version && systemctl status ssfp --no-pager || echo "SSFP_NOT_INSTALLED"
modinfo ifb act_ct sch_prio 2>&1 | grep -E "filename:|ERROR" || true
```

核对要点：
- **架构与内核**：需 `x86_64` 或 `aarch64`，内核 ≥ 5.10，且非 OpenVZ/LXC 容器（容器通常无法加载 TC eBPF）。
- **识别现状**：区分「全新安装」还是「从仅限检测站的隔离实验模式升级」（如果存在 `ssfp-guard.service`、`IPAddressAllow`、`TasksMax=24` 或单站测试脚本，则按升级路径清理测试限制）。
- **检查 IPv6**：若 `eth0` 无公网 IPv6 路由，配置中设置 `prefer_ipv4 = true`。
- **检查防火墙与已有隧道**：记下已有白名单表名、`wg-*` 网卡名、内网对端 IP 及 `drop` 规则句柄。

---

### 阶段 2：部署 / 升级生产级 SSFP

#### 2.1 备份现有配置
将 `/etc/ssfp`、`/etc/systemd/system/ssfp*.service` 以及待增量修改的防火墙文件（如 `/etc/<allowlist-dir>/allowlist.nft`）备份到 `/var/backups/ssfp-before-prod-$(date -u +%Y%m%dT%H%M%SZ)/`（`chmod 700`）。

#### 2.2 安装或升级 SSFP 二进制（如未安装）
- 若尚未安装，参考 `aidever/ssfp` 官方发布包（或官方 `install.sh`）安装 `/usr/local/bin/ssfp` 并校验 SHA256；创建最小权限系统用户（如 `ssfp-lab` 或 `ssfp`，无登录 shell）。
- 若已安装，保留现有 `/usr/local/bin/ssfp` 与 `/var/lib/ssfp/`，**不轮换已有服务端 PSK**。

#### 2.3 启用 NTP 时钟同步（SS2022 强制要求）
Shadowsocks 2022 要求两端时间误差 ≤ 30 秒，否则全部连接会被拒：
```bash
export DEBIAN_FRONTEND=noninteractive
apt-get update -qq && apt-get install -y -qq systemd-timesyncd
systemctl enable --now systemd-timesyncd
sleep 3 && timedatectl status
```
必须确认 `System clock synchronized: yes`。

#### 2.4 写入内核调优 `/etc/sysctl.d/99-ssfp.conf`
确保 Windows (`wscale=8`) 和 Android (`wscale=9`) 模板的接收窗口缩放生效，并关闭空闲慢启动（模板见 [references/templates.md](./references/templates.md)）：
```bash
sysctl -p /etc/sysctl.d/99-ssfp.conf
```
确认 `net.ipv4.tcp_rmem` 上限 ≥ `33554432`。

#### 2.5 写入生产级 `/etc/ssfp/config.toml` 与 `ssfp.service`
按 [references/templates.md](./references/templates.md) 配置：
- `listen`：有 WG 中转隧道时优先填 `<WG_LOCAL_IP>:8388`（仅内网监听），否则 `0.0.0.0:8388`；
- `public_host`：填落地机公网 IPv4（消除 `ssfp check` 警告）；
- `egress_v4` 与 `syn_rewrite_iface`：显式写明公网 IPv4 和出口网卡（如 `eth0`）；
- `udp = true`、`block_quic = true`（丢弃 UDP 443 让浏览器回落 TCP 生效指纹）、`block_private = true`、`log = "/dev/null"`（防长期日志占满磁盘）；
- 若存在旧隔离测试服务 `ssfp-guard.service` / `table inet ssfp_lab`，停用并禁用它，同时在 `ssfp.service` 中移除 `IPAddressAllow` 与过低的资源上限，改为 `LimitNOFILE=65536`、`LimitMEMLOCK=infinity`、`Restart=on-failure`，并声明 `After=network-online.target`（以及若有 WG 隧道则加 `wg-quick@<WG_IFACE>.service`）。

#### 2.6 防火墙增量放行（零断流）
- **若使用自定义 `nftables` 白名单表**（如 `inet <ALLOWLIST_TABLE>`）：
  1. 用 `nft -a list table inet <TABLE>` 查出 `iifname "<WG_IFACE>" ... drop` 的 `handle`；
  2. 在该 `handle` 之前热插入两条 `accept` 规则（放行来自 `<WG_PEER_IP>` 到 `<WG_LOCAL_IP>` 的 TCP+UDP `8388`）；
  3. 同步写入持久化 `.nft` 文件并运行 `nft --check -f <FILE>` 验证。
- **若公网直连**：仅在已有活跃防火墙（`ufw` / `firewalld` / `nftables`）中增量放行 `<PORT>/tcp` 与 `<PORT>/udp`。

#### 2.7 创建日常用户与设备并自检
```bash
systemctl daemon-reload && systemctl enable --now ssfp
ssfp ctl user add daily        # 自动创建 windows, apple, android, linux, auto
ssfp check -c /etc/ssfp/config.toml
ssfp ctl dev test daily/apple
ssfp ctl dev test daily/windows
ssfp ctl dev test daily/android
```
验收硬指标：
- `ssfp check` 必须输出 **`结果：通过（0 项警告）`**；
- 三个模板的 `dev test` 均须返回 HTTP 响应且 **`本次改写 1 个 SYN，原样放行 0 个`**。

---

### 阶段 3：部署内核级双段 RTT 时序整形（`ssfp-latency`）

> 若用户明确不需要 RTT 时序整形，可跳过本阶段直接进入阶段 4。若落地机上曾有旧的单站测试服务（如 `fpprobe-latency.service`），先备份并 `systemctl disable --now` 停用，避免 `tc pref` 冲突。

#### 3.1 开启 conntrack 包计数（关键暗坑）
Debian 默认 `net.netfilter.nf_conntrack_acct = 0`，若不开启，`nftables` 中的 `ct original packets > 2` 永远为 0、不会命中任何纯 ACK！写入 `/etc/sysctl.d/99-ssfp-latency.conf` 并立即加载：
```bash
echo 'net.netfilter.nf_conntrack_acct = 1' > /etc/sysctl.d/99-ssfp-latency.conf
sysctl -p /etc/sysctl.d/99-ssfp-latency.conf
```

#### 3.2 部署脚本、配置与 systemd 服务
1. 将本 Skill 附带的 [scripts/ssfp-latency.sh](./scripts/ssfp-latency.sh) 安装到 `/usr/local/sbin/ssfp-latency`（`chmod 700`）；
2. 按实际网卡、公网 IPv4、SSFP 运行用户、白名单绕过 IP 与目标延迟写入 `/etc/ssfp/latency.conf`（模板见 [references/templates.md](./references/templates.md)）：
   - **关键参数约束**：`ACK_START_ORIG_PKTS` **必须保持 `2`**（只跳过包 1 `SYN` 与包 2 三次握手 `ACK`，接管包 4 `ServerHello` 确认 ACK；实测调大到 `5` 会导致 Fastly Aroma 得分从 `0.99` 跌至 `0.04`，详见 [references/rtt-shaping-guide.md](./references/rtt-shaping-guide.md)）；
   - **纯 ACK 队列严禁加抖动**：`ACK_DELAY_MS` 使用 0 抖动严格 FIFO，防止同流 ACK 乱序；握手段 `HANDSHAKE_DELAY_MS` 可加 `±6~8 ms` 微抖动；
   - **高并发队列上限**：`IFB_TXQLEN=1000`、`IFB_NETEM_LIMIT=2000`、`ACK_NETEM_LIMIT=4000`，防止浏览器多标签并发建连时丢 `SYN-ACK` 或 `ACK`；
   - **独立子链规避 nftables bug**：脚本已采用 `mark_pure_ack` 独立子链逐项匹配 `tcp doff 5..15` 对应的 0 载荷包长，避免 `nftables 1.0.6` 对位域组合集合执行 `nft list` 时 `Aborted` 崩溃。
3. 写入 `/etc/systemd/system/ssfp-latency.service`（模板见 [references/templates.md](./references/templates.md)）并启用：
   ```bash
   systemctl daemon-reload
   systemctl enable --now ssfp-latency.service
   ```

---

### 阶段 4：全项验收与交付

将 [scripts/verify-landing.sh](./scripts/verify-landing.sh) 上传到落地机（或通过 SSH 执行），验证以下全部通过项：

1. **SSFP 体检**：`ssfp check` 通过且 **0 项警告**，`eBPF` 统计 `adjust_fail == 0`、`unchanged == 0`。
2. **多模板实测**：`daily/apple`、`daily/windows`、`daily/android` 经 `ssfp ctl dev test` 均正常连通，建连耗时自动落入 `HANDSHAKE_DELAY_MS + 裸延迟` 区间，且每次均改写 1 个 SYN。
3. **零误伤验证**：落地机 `root` 自身直连 `1.1.1.1` 建连保持裸延迟（如 `5~15 ms`，远小于 `HANDSHAKE_DELAY_MS`），证明 SSH / 系统流量 / 其他进程完全不受影响。
4. **队列与内核健康**：
   - `nft list ruleset` 正常退出（退出码 0）；
   - `/usr/local/sbin/ssfp-latency status` 中 `SYN-ACK` 命中数、`mark_pure_ack` 命中数与 `netem` 转发数一致，且 `dropped 0`、`overlimits 0`；
   - `dmesg -T | tail -n 20` 无内核报错或告警。
5. **客户端端到端复核**（若本机已接通中转或直连）：
   - `fpprobe`：OS 一致性通过，握手 RTT 与应用层 RTT 差距达标，首包间隔 `< 1 ms`；
   - `who.1ms.dog`：单条复用 HTTP/2 连接下载完整 HTML + JS 后再查 `/api/me`，Cloudflare `clientTcpRtt` 保持高位不衰减；
   - `Aroma`（`https://aroma.global.ssl.fastly.net/score`）：得分 ≥ `0.90`。

#### 交付清单（仅向用户展示，不提交到公开仓库）
- SSFP 运行状态摘要（版本、监听地址、出口 IP、eBPF 计数、`ssfp check` 结果）；
- `ssfp-latency` 当前延迟参数与验证数据（`root` 裸延迟 vs 代理延迟、零丢包统计）；
- 日常设备接入参数（`ssfp ctl sub daily` / 密钥）及看板 SSH 端口转发命令；
- 日常运维与一键回退命令（调参 `/etc/ssfp/latency.conf`、`systemctl stop ssfp-latency`、备份路径）。
