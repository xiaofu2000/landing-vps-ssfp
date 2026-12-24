# 双段 RTT 时序整形深度原理与实测调参指南

本文档沉淀自真实生产环境的抓包分析、靶机源码拆解与多轮回归实测，供后续部署和调参时直接复用，避免重复踩坑。

---

## 一、核心物理公式：为什么必须做「双段整形」？

设：
- 客户端到落地机的往返延迟为 $L$（例如跨境链路 $L \approx 165\text{ ms}$）；
- 落地机到目标网站的往返延迟为 $R$（例如同城/美西 CDN $R \approx 6\sim 15\text{ ms}$）；
- 落地机在入站方向施加延迟 $D_{\text{down}}$，在出站纯 ACK 上施加延迟 $D_{\text{up,ack}}$，在出站带载荷数据包上施加延迟 $D_{\text{up,data}}$。

那么：
- **目标网站测到的内核 TCP RTT**：
  $$\text{RTT}_{\text{server}} = R + D_{\text{down}} + D_{\text{up,ack}}$$
- **浏览器测到的应用层 RTT（HTTP / JS `/ping`）**：
  $$\text{RTT}_{\text{browser}} = R + L + D_{\text{down}} + D_{\text{up,data}}$$
- **两者差值**：
  $$\Delta = \text{RTT}_{\text{browser}} - \text{RTT}_{\text{server}} = L + D_{\text{up,data}} - D_{\text{up,ack}}$$

由此可得出 3 条铁律：
1. **全局整口加 `netem` 无效**：$D_{\text{down}} > 0$ 或 $D_{\text{up,data}} = D_{\text{up,ack}}$ 时，$\Delta$ 永远等于 $L$，不仅没消掉差值，还把浏览速度拖慢一倍。
2. **仅延迟握手 `SYN-ACK` 只能过 `fpprobe`，过不了 Cloudflare / Fastly**：
   - `fpprobe` 在刚 `accept()` 时就记录了握手 RTT，所以单段 `SYN-ACK` 延迟即可变绿；
   - 但 `who.1ms.dog` 等站点会在同一条 HTTP/2 连接下载几百 KB HTML/JS 后再读取 Cloudflare `request.cf.clientTcpRtt`（平滑均值 $srtt = \frac{7}{8}srtt + \frac{1}{8}\text{sample}$）。如果不延迟传输期的纯 `ACK`，十几个 6 ms 的数据确认包就会把 `clientTcpRtt` 从 140 ms 冲刷回 9 ms。
3. **双段精准整形（`SYN-ACK` + 0 载荷出站纯 `ACK`，放行带载荷数据包）**：
   - 令 $D_{\text{down}} = 0$（仅握手的 `SYN-ACK` 例外延迟 $D$）、$D_{\text{up,data}} = 0$、$D_{\text{up,ack}} = D \approx L - 20\text{ ms}$；
   - 结果：网站测到的握手 RTT 与传输期平滑 RTT 均稳定在 $R + D$，浏览器应用层 RTT 仍保持 $R + L$（不被翻倍拖慢），**两者差值直接缩小到 $L - D \approx 15\sim 30\text{ ms}$**，且几乎与目标网站距离 $R$ 无关。

---

## 二、为什么必须与 SSFP 的 `SO_MARK` 彻底解耦？

SSFP 使用 socket 级别的 `SO_MARK`（`skb->mark`）向挂载在 `eth0 egress`（`clsact`）的 `syn_rewrite` eBPF 传递设备 OS 模板。

因此 `ssfp-latency` 采用完全正交的两套内核标记：
1. **`ct mark`（`0x5f500075`）**：在 `nftables` `output` 链（`priority -5`，位于 conntrack `-200` 之后）对 `ssfp-lab` 新建外网 `SYN` 写入连接跟踪标记；入站 `SYN-ACK` 在 `eth0 ingress` 经 `tc action ct` 读取该标记，重定向至 `ifb` 延迟。
2. **`meta priority`（`1:3`）**：在 `nftables` `output` 链将传输期 0 载荷纯 TCP `ACK` 标记为 `skb->priority = 1:3`，交由 `eth0 root prio` 的 `1:3` 队列（`netem` FIFO）延迟；其他所有包（SSH、WireGuard、`danted`、SSFP 带载荷数据包）按 `priomap` 全部走 `1:2`（`fq_codel`，0 额外延迟）。
3. **`clsact` 完全不动**：`eth0` 的 `clsact` 挂载点在 `parent ffff:fff1`，替换 `root` 队列为 `prio` 或恢复 `fq_codel` 时，完全不影响 `ssfp` 的 `syn_rewrite` eBPF。

---

## 三、关键实测参数与避坑记录

### 1. 为什么 `ACK_START_ORIG_PKTS` 必须设为 `2`，而不是 `5`？

实测对比（相同链路，$L \approx 170\text{ ms}$，$D = 145\text{ ms}$）：

| 检测指标 | `ACK_START_ORIG_PKTS = 5` | `ACK_START_ORIG_PKTS = 2`（推荐） |
|---|---|---|
| **Fastly Aroma**（`tcpi_min_rtt / tcpi_rtt`） | ❌ 跌至 `0.037 ~ 0.042`（被判代理） | ✅ **`0.984 ~ 0.991`**（真人满分档） |
| **`who.1ms.dog`**（首包 / 下完 HTML+JS） | `100 ms` / `152 ms` | ✅ **`131 ms` / `151 ms`** |
| **`fpprobe`**（握手 RTT / 首包间隔） | `155 ms` / `0.09 ms` | ✅ **`152 ms` / `0.06 ms`** |

**原因**：
- 出站包 #1 是 `SYN`，包 #2 是三次握手 `ACK`（必须跳过，因为 `SYN-ACK` 已在入站延迟过一次，再延会双重延迟）；
- 包 #3 是 `TLS ClientHello`（带数据载荷，天然不匹配纯 ACK 规则）；
- **包 #4 是收到服务端 `ServerHello + 证书` 后内核发出的纯 `ACK`**！一旦把阈值提高到 `5`，包 #4 就会以 5 ms 裸延迟发回服务端，瞬间把 `tcpi_min_rtt` 拉崩。因此 `> 2` 是数学与实测上的最优边界。

### 2. 必须开启 `net.netfilter.nf_conntrack_acct = 1`
Debian 默认为 `0`。关闭时 `ct original packets` 永远为 `0`，整条传输期纯 ACK 规则完全不触发。必须通过 `/etc/sysctl.d/99-ssfp-latency.conf` 持久化开启。

### 3. 避开 `nftables 1.0.6` 位域组合集合 `Aborted` Bug
在 Debian 12 自带的 `nftables 1.0.6` 中，把 `tcp doff . ip length { 5 . 40, ... }` 写成匿名组合集合时，`nft --check` 和加载能通过，但运行 `nft list table` / `nft list ruleset` 会触发用户态反序列化崩溃（`Aborted`）。
本 Skill 脚本使用标准独立子链 `mark_pure_ack` 逐项匹配 `tcp doff 5..15` 对应的 `ip length 40..80`（先用 `ip length > 80 return` 快速放行所有大包），100% 精确识别所有 IPv4 0 载荷纯 ACK（含无选项 40B、带 TS 52B、带 1~3 个 SACK 块 60~80B），且 `nft list` 永远稳定。

### 4. `ifb` 队列与纯 ACK 抖动策略
- `ifb` 默认 `txqueuelen` 只有 `32`，日常多标签浏览并发建连超过 32 个 `SYN-ACK` 时会静默丢包触发 1 秒 RTO 重传；必须设为 `txqueuelen 1000`、`netem limit 2000`。
- **传输期纯 ACK（`1:3`）严禁加抖动（jitter）**：同一条连接会有连续纯 ACK，若加随机抖动会导致后发 ACK 先到；保持 0 抖动严格 FIFO 可彻底避免同流乱序。握手段单连接仅 1 个 `SYN-ACK`，可安全加 `±6~8 ms` 微抖动。

---

## 四、各检测靶机能力与技术边界

| 检测站 / 机制 | 服务端采样口径 | 本套方案实测结果 |
|---|---|---|
| **自建 `fpprobe`** | 建连瞬间 `handshake_rtt` / `kernel_rtt` vs JS `/ping` | ✅ **通过**（差值 < 30 ms，首包间隔 < 0.2 ms） |
| **`who.1ms.dog`**（Cloudflare） | `request.cf.clientTcpRtt`（平滑均值 `srtt`）vs 浏览器 RTT | ✅ **通过**（加载完整 HTML+JS 后保持 150 ms 不衰减） |
| **`Aroma`**（Fastly） | `tcpi_min_rtt / tcpi_rtt` | ✅ **通过**（得分 `0.98+ / 1.0`） |
| **WHOX Sigil `A06`（隧道检测）** | TCP SYN `MSS / MTU` | ✅ **通过**（SSFP 保持原生 `MSS = 1460`，无 VPN 隧道缩水） |
| **WHOX Sigil `A34` / `A35`** | 整条连接历史最低值 `tcpi_min_rtt`（含带载荷包捎带确认）+ 光纤光速地理半径 | ⚠️ **Split-TCP 物理边界**：只要带数据载荷的包顺路捎带 ACK，就会向服务端暴露落地机裸延迟；若要连此类极限检测也物理满分，需将浏览器运行在落地机同城云桌面中 |

### 如何为不同地区链路选 `HANDSHAKE_DELAY_MS` / `ACK_DELAY_MS`？
1. 先从日常客户端经代理对低延迟站点测 3 次复用连接应用层 RTT，记中位数为 $L$；
2. 设 `HANDSHAKE_DELAY_MS = L - 25`、`ACK_DELAY_MS = L - 25`（下限不低于 `30`，如 $L \approx 170\text{ ms}$ 则取 `145`；如美日/港日线路 $L \approx 60\text{ ms}$ 则取 `35`）；
3. 修改 `/etc/ssfp/latency.conf` 后运行 `systemctl restart ssfp-latency` 立即生效。
