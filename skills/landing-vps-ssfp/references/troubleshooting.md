# 故障排查与回滚手册

## 1. SSFP 体检与服务类问题

| 现象 | 常见原因 | 处理方式 |
|---|---|---|
| 客户端全部连不上 SSFP，日志提示解密/时间戳错误 | 落地机与中转机/客户端时钟偏差 > 30 秒 | 运行 `timedatectl status` 检查 `System clock synchronized: yes`；安装并启动 `systemd-timesyncd` 或 `chrony` |
| `ssfp check` 提示 `tcp_rmem 上限 < 25165824` | 未应用 `/etc/sysctl.d/99-ssfp.conf` | 执行 `sysctl -p /etc/sysctl.d/99-ssfp.conf` 后重新 `ssfp check` |
| `ssfp check` 提示 eBPF 挂载失败 `Operation not permitted` | 机器为 OpenVZ/LXC 容器或 systemd unit 缺少能力 | 检查 `systemd-detect-virt -c`；确认 `ssfp.service` 含 `AmbientCapabilities=CAP_NET_ADMIN CAP_BPF CAP_PERFMON` 且 `LimitMEMLOCK=infinity` |
| `ssfp ctl dev test` 通过但 `rewritten = 0` | 出站网卡与 `syn_rewrite_iface` 不一致 | 用 `ip -4 route get 1.1.1.1` 确认真实出口网卡，写入 `syn_rewrite_iface` 并重启 `ssfp` |
| 监听 WG 内网口时开机启动 `ssfp` 报 `Cannot assign requested address` | `ssfp` 启动早于 `wg-quick@<iface>` | 在 `ssfp.service` 的 `[Unit]` 中加入 `After=wg-quick@<iface>.service` 与 `Wants=wg-quick@<iface>.service` |

---

## 2. 双段 RTT 时序整形（`ssfp-latency`）类问题

| 现象 | 常见原因 | 处理方式 |
|---|---|---|
| `mark_pure_ack` 命中计数恒为 0 | `net.netfilter.nf_conntrack_acct` 为 `0` | 执行 `sysctl -w net.netfilter.nf_conntrack_acct=1` 并确认 `/etc/sysctl.d/99-ssfp-latency.conf` 已持久化，新建连接即可命中 |
| `nft list table inet ssfp_latency` 报错 `Aborted` | 使用了旧版位域组合集合语法（`nftables 1.0.6` bug） | 更新为本 Skill 的 `scripts/ssfp-latency.sh`（使用独立子链 `mark_pure_ack` 逐项匹配），先 `nft delete table inet ssfp_latency` 再重启服务 |
| 浏览器实测检测站仍显示旧延迟 | 浏览器复用了启动整形前建立的 HTTP/2 长连接 | 新开无痕窗口或等待旧连接关闭后重测（无需重连本机 VPN） |
| 并发打开多标签时偶尔卡顿 1 秒 | `ifb` 队列或 `netem limit` 过小导致丢 `SYN-ACK` / `ACK` | 运行 `/usr/local/sbin/ssfp-latency status` 检查 `dropped` 与 `overlimits`；适当调大 `/etc/ssfp/latency.conf` 中的 `IFB_TXQLEN`、`IFB_NETEM_LIMIT`、`ACK_NETEM_LIMIT` 并重启 |
| Aroma 得分骤降到 `< 0.1` | `ACK_START_ORIG_PKTS` 被调大（如 `5`），放过了 `ServerHello` 确认 ACK | 将 `/etc/ssfp/latency.conf` 中的 `ACK_START_ORIG_PKTS` 保持为 `2`，重启 `ssfp-latency` |
| `ssfp-latency` 启动失败提示 `clsact 队列尚未就绪` | `ssfp.service` 未运行或 `syn_rewrite_iface = "off"` | 先确认 `systemctl is-active ssfp` 且 `tc qdisc show dev <IFACE>` 含 `qdisc clsact` |

---

## 3. 一键回滚操作

### 仅关闭双段 RTT 时序整形（保留 SSFP 正常运行）
```bash
systemctl disable --now ssfp-latency.service
# 确认 eth0 已恢复默认 fq_codel，且 clsact 与 syn_rewrite 完好
tc qdisc show dev eth0
tc filter show dev eth0 egress
```

### 完整回退 SSFP 配置到变更前备份
```bash
# 查看备份目录
ls -ld /var/backups/ssfp-before-prod-*
# 按需从对应备份目录恢复 config.toml / ssfp.service 后重载
systemctl daemon-reload && systemctl restart ssfp
```
> 注意：切勿整机恢复防火墙或路由快照，避免误伤同时运行的 WireGuard、SSH 或其他业务规则。
