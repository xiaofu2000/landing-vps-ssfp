# landing-vps-ssfp

将一台 Linux 落地 VPS（家宽 / 独享落地机）配置为 **生产级 SSFP（Shadowsocks 2022 + eBPF 出站 TCP 指纹伪装）+ 内核级双段 RTT 时序整形** 的可复用 Agent Skill。

本仓库采用跨 Agent 通用的 Skill 目录规范（兼容 Antigravity、Claude Code、Codex），所有配置、脚本与示例均已**参数化与脱敏**，可直接交给 AI 助手在新的 Linux 落地 VPS 上按标准流程执行与验收。

---

## 核心能力

1. **SSFP 生产部署与加固**
   - 保持出口标准以太网 `MSS = 1460`（避免 WireGuard/OpenVPN 等 L3 隧道的 MTU 缩水特征）；
   - 按设备密钥分配 OS 模板（`apple` / `windows` / `android` / `linux`），通过 `eth0 egress` TC eBPF 改写 TCP SYN（TTL、窗口、WScale、TCP 选项顺序）；
   - 自动补齐 SS2022 强依赖的 **NTP 时钟同步**（`systemd-timesyncd`）与 `99-ssfp.conf` 内核调优（`tcp_rmem` 上限 32 MB）；
   - 最小权限专用用户运行 + 防火墙增量放行（支持仅监听 WireGuard 隧道内网口供中转接入，或公网端口接入）；
   - 变更前完整备份，绝不破坏已有代理（如 `danted`）或 SSH 配置。

2. **内核级双段 RTT 时序整形（`ssfp-latency`）**
   - **进程级精准隔离（零误伤）**：仅对 SSFP 进程发起的公网出站 TCP 连接打独立 `ct mark`，绝不碰 SSFP 自身的 `SO_MARK`，不影响入站 SSH、WireGuard、中转白名单、已有回退代理及系统自身流量；
   - **握手段（`eth0 ingress`）**：仅将命中 `ct mark` 的入站 `SYN-ACK` 重定向至高并发 `ifb`（`txqueuelen=1000`、`netem limit=2000`）注入延迟，对齐 TCP 握手 RTT 且保持首包间隔 `< 1 ms`；
   - **传输段（`eth0 root prio`）**：在 `nftables` 中使用标准独立子链（规避 `nftables 1.0.6` 位域组合集合打印崩溃 bug），精确匹配 `ct original packets > 2` 且 TCP 载荷长度严格为 0 的出站纯 `ACK`，送入 `1:3` 零抖动严格 FIFO `netem` 队列，防止 Cloudflare / Fastly 等服务端平滑 RTT 在传输期间衰减回落地机裸延迟；带载荷的请求包走 `1:2 fq_codel`（0 额外延迟）；
   - **可配置 & 一键回滚**：所有延迟与阈值集中在 `/etc/ssfp/latency.conf`，停止服务即原子还原 `eth0` 默认 `fq_codel`。

---

## 仓库结构

```text
landing-vps-ssfp/
├── README.md
├── LICENSE
├── .gitignore
└── skills/
    └── landing-vps-ssfp/
        ├── SKILL.md                        # 主 Skill 执行手册与安全红线
        ├── scripts/
        │   ├── ssfp-latency.sh             # 参数化双段 RTT 时序整形控制脚本
        │   └── verify-landing.sh           # 落地机一键体检、零误伤与丢包验证脚本
        └── references/
            ├── templates.md                # config.toml / systemd / sysctl / nftables 生产模板
            ├── rtt-shaping-guide.md        # 双段 RTT 整形数学原理、阈值实测对比与技术边界
            └── troubleshooting.md          # 常见故障与回滚指南
```

---

## 使用方式

将该 Skill 目录（`skills/landing-vps-ssfp`）放入你的 Agent Skill 目录，或在对话中直接引用本仓库的 `skills/landing-vps-ssfp/SKILL.md`，然后向 AI 助手提供新落地 VPS 的连接信息与目标延迟即可，例如：

```text
请按照 landing-vps-ssfp skill，把这台落地 VPS（203.0.113.10，SSH root）配置好生产级 SSFP 和双段 RTT 时序整形：
- 监听模式：仅监听 WireGuard 内网 172.29.67.2:8388（允许来自 172.29.67.1 的 TCP/UDP）
- 设备模板：apple、windows、android
- 时序整形延迟：145ms（本机到落地机实测约 170ms）
```

---

## 已知边界说明

- **可稳定通过**：`fpprobe`（TCP 握手 RTT、内核 RTT、首包间隔、OS 一致性）、Cloudflare `clientTcpRtt`（如 `who.1ms.dog` 同连接下载后不衰减）、Fastly `Aroma`（`tcpi_min_rtt / tcpi_rtt` 实测可达 `0.98+ / 1.0`）。
- **物理边界**：在 Split-TCP 代理下，若目标站点（如 WHOX Sigil `A34` / `A35`）在多路复用期间抓取带数据载荷包的捎带确认作为整条连接历史最低值（`tcpi_min_rtt`），或结合光纤光速严格校验 IP 地理位置与跨洋绝对延迟，纯代理层时序整形无法打破物理光速限制，此类极限场景需改用目标地区本地云桌面 / 远程浏览器。

---

## 许可证

MIT License，见 [LICENSE](./LICENSE)。
