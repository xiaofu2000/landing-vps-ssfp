#!/bin/bash
# 落地 VPS 生产级 SSFP 与双段 RTT 时序整形一键验收脚本
# 在落地机上以 root 执行，检查：NTP、sysctl、ssfp check、多模板 dev test、root 零误伤、nft/tc 队列健康与内核日志

set -euo pipefail
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
export LC_ALL=C

SSFP_BIN="${SSFP_BIN:-/usr/local/bin/ssfp}"
SSFP_CONF="${SSFP_CONF:-/etc/ssfp/config.toml}"
SSFP_USER_GROUP="${SSFP_USER_GROUP:-daily}"
LATENCY_BIN="${LATENCY_BIN:-/usr/local/sbin/ssfp-latency}"

echo "=== 1. 检查系统时钟与关键内核参数 ==="
timedatectl status | grep -E "System clock synchronized|NTP service" || true
sysctl net.ipv4.tcp_rmem net.ipv4.tcp_slow_start_after_idle net.netfilter.nf_conntrack_acct

echo ""
echo "=== 2. 检查服务运行状态 ==="
systemctl is-active ssfp.service
if systemctl list-unit-files ssfp-latency.service >/dev/null 2>&1; then
    systemctl is-active ssfp-latency.service || echo "提示：ssfp-latency.service 未启用"
fi

echo ""
echo "=== 3. 执行 ssfp check 体检 ==="
"$SSFP_BIN" check -c "$SSFP_CONF"

echo ""
echo "=== 4. 多模板出站链路与 SYN 改写自测（用户：${SSFP_USER_GROUP}）==="
for dev in apple windows android; do
    if "$SSFP_BIN" ctl list | grep -qE "\b${dev}\b"; then
        "$SSFP_BIN" ctl dev test "${SSFP_USER_GROUP}/${dev}"
    else
        echo "跳过未创建的设备：${SSFP_USER_GROUP}/${dev}"
    fi
done

echo ""
echo "=== 5. 验证落地机 root 自身直连零误伤（应保持低裸延迟）==="
for i in 1 2; do
    curl --noproxy '*' -sS --max-time 6 -o /dev/null \
        -w "root->1.1.1.1 第${i}次 connect=%{time_connect}s total=%{time_total}s\n" https://1.1.1.1
done

echo ""
echo "=== 6. 验证 nftables 规则集完整性 ==="
nft list ruleset >/dev/null && echo "OK   nft list ruleset 正常通过"

if [[ -x "$LATENCY_BIN" ]]; then
    echo ""
    echo "=== 7. 查看 ssfp-latency 实时统计与丢包情况 ==="
    "$LATENCY_BIN" status
fi

echo ""
echo "=== 8. 检查最近内核日志（确认无异常告警）==="
dmesg -T | tail -n 10
echo ""
echo "全部验收项目执行完毕。"
