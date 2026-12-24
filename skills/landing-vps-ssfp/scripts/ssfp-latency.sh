#!/bin/bash
# SSFP 生产级双段 RTT 时序整形控制脚本（参数化通用版）
#
# 工作原理：
#   1. 握手段（ingress）：nftables 独立表为 SSFP 进程发起的公网新建 TCP 连接打上 ct mark；
#      eth0 ingress 两级 tc flower 仅对入站 SYN-ACK 查 ct，命中专属 ct_mark 后重定向至高并发 ifb netem 延迟。
#   2. 传输段（egress）：nftables 独立子链 mark_pure_ack 仅匹配带专属 ct_mark、ct original packets > ACK_START_ORIG_PKTS
#      且 IPv4 TCP 载荷长度严格为 0 的出站纯 ACK，设置 meta priority 1:3，送入 eth0 root prio 的 1:3 netem（0 抖动严格 FIFO）。
#   3. 零误伤隔离：不碰 SSFP 自身使用的 SO_MARK 与 clsact egress eBPF；SSH、WireGuard、回退代理、
#      白名单绕过 IP、系统自身流量及带载荷的出站请求包均走 1:2 fq_codel（0 额外延迟）。
#
# 配置文件：/etc/ssfp/latency.conf
# 用法：ssfp-latency {start|stop|restart|status}

set -euo pipefail
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
export LC_ALL=C

readonly CONF_FILE="${SSFP_LATENCY_CONF:-/etc/ssfp/latency.conf}"

# 默认参数（均可在 /etc/ssfp/latency.conf 中覆写）
IFACE="auto"
EGRESS_IP="auto"
SSFP_USER="ssfp-lab"
BYPASS_IPV4="127.0.0.0/8 10.0.0.0/8 172.16.0.0/12 192.168.0.0/16"

HANDSHAKE_DELAY_MS=145
HANDSHAKE_JITTER_MS=6
ACK_DELAY_MS=145
# 实测最优值为 2（仅跳过包 1 SYN 与包 2 三次握手 ACK，接管包 4 ServerHello 确认 ACK）
ACK_START_ORIG_PKTS=2

IFB_DEV="ssfpifb0"
IFB_ALIAS="ssfp-latency-ifb"
IFB_TXQLEN=1000
IFB_NETEM_LIMIT=2000
ACK_NETEM_LIMIT=4000

NFT_TABLE="ssfp_latency"
CT_MARK="0x5f500075"
TC_PREF="41675"

if [[ -f "$CONF_FILE" ]]; then
    # shellcheck disable=SC1090
    source "$CONF_FILE"
fi

# 自动探测默认公网出口网卡与 IPv4（当配置为 auto 时）
detect_egress() {
    local route_line
    route_line="$(ip -4 route get 1.1.1.1 2>/dev/null | head -n1 || true)"
    if [[ "$IFACE" == "auto" ]]; then
        IFACE="$(awk '{for(i=1;i<=NF;i++) if($i=="dev") {print $(i+1); exit}}' <<<"$route_line")"
    fi
    if [[ "$EGRESS_IP" == "auto" ]]; then
        EGRESS_IP="$(awk '{for(i=1;i<=NF;i++) if($i=="src") {print $(i+1); exit}}' <<<"$route_line")"
    fi
    if [[ -z "$IFACE" || -z "$EGRESS_IP" ]]; then
        echo "无法自动探测出口网卡或公网 IPv4，请在 $CONF_FILE 中显式配置 IFACE 和 EGRESS_IP" >&2
        return 1
    fi
}

# 将空格/逗号分隔的白名单列表格式化为 nftables set 元素字符串
format_bypass_elements() {
    local raw="${BYPASS_IPV4//,/ }"
    local items=()
    local item
    for item in $raw; do
        [[ -n "$item" ]] && items+=("$item")
    done
    if [[ ${#items[@]} -eq 0 ]]; then
        items=("127.0.0.0/8" "10.0.0.0/8" "172.16.0.0/12" "192.168.0.0/16")
    fi
    local IFS=", "
    echo "${items[*]}"
}

# 等待出口网卡、路由与 ssfp 挂载的 clsact 队列就绪
wait_ready() {
    detect_egress
    local ready=0
    for _ in $(seq 1 20); do
        if tc qdisc show dev "$IFACE" | grep -q "qdisc clsact " && \
           ip -4 route get 1.1.1.1 | grep -q "dev $IFACE src $EGRESS_IP "; then
            ready=1
            break
        fi
        sleep 1
    done
    if [[ "$ready" != 1 ]]; then
        echo "出口网卡 $IFACE（$EGRESS_IP）或 ssfp 的 clsact 队列尚未就绪，停止加载时序整形" >&2
        return 1
    fi
}

# 清理本服务创建的所有规则、队列与虚拟网卡，并原子恢复默认 fq_codel（不动 clsact 与其他表）
stop_shaping() {
    detect_egress || true

    if [[ -n "$IFACE" ]]; then
        if tc filter show dev "$IFACE" ingress chain 0 pref "$TC_PREF" 2>/dev/null | grep -q "handle 0x75 "; then
            tc filter del dev "$IFACE" ingress chain 0 protocol ip pref "$TC_PREF" handle 0x75 flower || true
        fi
        if tc filter show dev "$IFACE" ingress chain 1 pref "$TC_PREF" 2>/dev/null | grep -q "handle 0x76 "; then
            tc filter del dev "$IFACE" ingress chain 1 protocol ip pref "$TC_PREF" handle 0x76 flower || true
        fi
        if tc qdisc show dev "$IFACE" 2>/dev/null | grep -q "qdisc prio 1: root"; then
            tc qdisc replace dev "$IFACE" root fq_codel || true
        fi
    fi

    nft delete table inet "$NFT_TABLE" 2>/dev/null || true

    if [[ -f "/sys/class/net/$IFB_DEV/ifalias" && "$(cat "/sys/class/net/$IFB_DEV/ifalias")" == "$IFB_ALIAS" ]]; then
        ip link del dev "$IFB_DEV" || true
    fi
    echo "已停止 SSFP 双段时序整形并恢复默认队列"
}

# 启动双段时序整形
start_shaping() {
    wait_ready

    if ! id -u "$SSFP_USER" >/dev/null 2>&1; then
        echo "未找到 SSFP 运行用户：$SSFP_USER，请检查 $CONF_FILE 中的 SSFP_USER" >&2
        return 1
    fi

    # 确保 conntrack 包计数与所需内核模块就绪
    sysctl -qw net.netfilter.nf_conntrack_acct=1
    if [[ ! -d /sys/module/ifb ]]; then modprobe ifb numifbs=0; fi
    modprobe act_ct 2>/dev/null || true
    modprobe sch_prio 2>/dev/null || true

    # 幂等启动：若已有旧残留则先清理
    if [[ -e "/sys/class/net/$IFB_DEV" ]] || \
       nft list table inet "$NFT_TABLE" >/dev/null 2>&1 || \
       tc qdisc show dev "$IFACE" | grep -q "qdisc prio 1: root" || \
       [[ -n "$(tc filter show dev "$IFACE" ingress pref "$TC_PREF" 2>/dev/null)" ]]; then
        stop_shaping >/dev/null
    fi

    trap stop_shaping EXIT

    # 1. 配置出口网卡 root prio 队列（完全独立于 parent ffff:fff1 的 clsact 与 syn_rewrite eBPF）
    #    全部普通包经 priomap 进入 1:2 (fq_codel, 0 延迟)；仅 meta priority 1:3 的纯 ACK 进 1:3 (netem FIFO)
    tc qdisc replace dev "$IFACE" root handle 1: prio bands 3 priomap 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1 1
    tc qdisc add dev "$IFACE" parent 1:1 handle 11: fq_codel
    tc qdisc add dev "$IFACE" parent 1:2 handle 12: fq_codel
    if [[ "${ACK_DELAY_MS:-0}" -gt 0 ]]; then
        tc qdisc add dev "$IFACE" parent 1:3 handle 13: netem limit "$ACK_NETEM_LIMIT" delay "${ACK_DELAY_MS}ms"
    else
        tc qdisc add dev "$IFACE" parent 1:3 handle 13: fq_codel
    fi

    # 2. 创建高并发 ifb 虚拟网卡用于握手 SYN-ACK 延迟
    ip link add name "$IFB_DEV" type ifb
    ip link set dev "$IFB_DEV" alias "$IFB_ALIAS"
    ip link set dev "$IFB_DEV" txqueuelen "$IFB_TXQLEN"
    if [[ -e "/proc/sys/net/ipv6/conf/$IFB_DEV/disable_ipv6" ]]; then
        echo 1 > "/proc/sys/net/ipv6/conf/$IFB_DEV/disable_ipv6"
    fi
    ip link set dev "$IFB_DEV" up

    if [[ "${HANDSHAKE_JITTER_MS:-0}" -gt 0 ]]; then
        tc qdisc add dev "$IFB_DEV" root netem limit "$IFB_NETEM_LIMIT" delay "${HANDSHAKE_DELAY_MS}ms" "${HANDSHAKE_JITTER_MS}ms"
    else
        tc qdisc add dev "$IFB_DEV" root netem limit "$IFB_NETEM_LIMIT" delay "${HANDSHAKE_DELAY_MS}ms"
    fi

    # 3. 加载独立 nftables 表（使用独立子链逐项匹配，规避 nftables 1.0.6 位域组合集合列表崩溃 bug）
    local bypass_elems
    bypass_elems="$(format_bypass_elements)"

    nft -f - <<NFTEOF
table inet $NFT_TABLE {
    set bypass_ipv4 {
        type ipv4_addr
        flags interval
        elements = { $bypass_elems }
    }
    chain mark_pure_ack {
        ip length > 80 return
        tcp doff 8 ip length 52 counter meta priority set 1:3 return
        tcp doff 5 ip length 40 counter meta priority set 1:3 return
        tcp doff 11 ip length 64 counter meta priority set 1:3 return
        tcp doff 13 ip length 72 counter meta priority set 1:3 return
        tcp doff 15 ip length 80 counter meta priority set 1:3 return
        tcp doff 10 ip length 60 counter meta priority set 1:3 return
        tcp doff 6 ip length 44 counter meta priority set 1:3 return
        tcp doff 7 ip length 48 counter meta priority set 1:3 return
        tcp doff 9 ip length 56 counter meta priority set 1:3 return
        tcp doff 12 ip length 68 counter meta priority set 1:3 return
        tcp doff 14 ip length 76 counter meta priority set 1:3 return
    }
    chain output {
        type filter hook output priority -5; policy accept;
        meta skuid "$SSFP_USER" oifname "$IFACE" ip saddr $EGRESS_IP ip daddr @bypass_ipv4 return
        meta skuid "$SSFP_USER" oifname "$IFACE" ip saddr $EGRESS_IP tcp flags & (fin|syn|rst|ack) == syn ct state new counter ct mark set $CT_MARK
        ct mark $CT_MARK oifname "$IFACE" ct original packets > $ACK_START_ORIG_PKTS tcp flags & (fin|syn|rst|ack) == ack ip hdrlength 5 jump mark_pure_ack
    }
}
NFTEOF

    # 4. 在出口网卡 ingress 挂接两级 flower 规则：仅入站 SYN-ACK 触发 ct 查询，带专属 ct_mark 才进 ifb
    tc filter add dev "$IFACE" ingress chain 1 protocol ip pref "$TC_PREF" handle 0x76 flower skip_hw \
        ct_state +trk ct_mark "$CT_MARK" \
        action mirred egress redirect dev "$IFB_DEV"

    tc filter add dev "$IFACE" ingress chain 0 protocol ip pref "$TC_PREF" handle 0x75 flower skip_hw \
        ip_proto tcp dst_ip "${EGRESS_IP}/32" tcp_flags 0x12/0x17 \
        action ct pipe \
        action goto chain 1

    # 校验核心规则就绪
    tc filter show dev "$IFACE" ingress chain 1 pref "$TC_PREF" | grep -Fq "${IFB_DEV})"
    if [[ "${ACK_DELAY_MS:-0}" -gt 0 ]]; then
        tc qdisc show dev "$IFACE" | grep -Fq "qdisc netem 13: parent 1:3"
    fi

    trap - EXIT
    echo "已启用 SSFP 双段时序整形（iface=${IFACE}，egress=${EGRESS_IP}，user=${SSFP_USER}）：握手 SYN-ACK=${HANDSHAKE_DELAY_MS}ms±${HANDSHAKE_JITTER_MS}ms，传输纯 ACK=${ACK_DELAY_MS}ms FIFO（跳过前 ${ACK_START_ORIG_PKTS} 包）"
}

show_status() {
    detect_egress || true
    echo "=== 配置文件 ($CONF_FILE) ==="
    cat "$CONF_FILE" 2>/dev/null || echo "（使用脚本内置默认参数）"
    echo "=== conntrack 包计数 ==="
    sysctl net.netfilter.nf_conntrack_acct
    echo "=== nftables 标记与纯 ACK 命中统计 ==="
    nft list table inet "$NFT_TABLE" 2>/dev/null || echo "表 inet $NFT_TABLE 未加载"
    echo "=== $IFACE root 队列（1:2 正常流量 / 1:3 纯 ACK 整形）==="
    tc -s qdisc show dev "$IFACE" | grep -A2 -E "qdisc prio|qdisc fq_codel 12:|qdisc netem 13:" || true
    echo "=== $IFACE ingress 握手整形过滤器 ==="
    tc -s filter show dev "$IFACE" ingress chain 0 pref "$TC_PREF" 2>/dev/null || true
    tc -s filter show dev "$IFACE" ingress chain 1 pref "$TC_PREF" 2>/dev/null || true
    echo "=== $IFB_DEV 握手延迟队列统计 ==="
    tc -s qdisc show dev "$IFB_DEV" 2>/dev/null || echo "网卡 $IFB_DEV 未启用"
}

case "${1:-}" in
    start) start_shaping ;;
    stop) stop_shaping ;;
    restart) stop_shaping; start_shaping ;;
    status) show_status ;;
    *) echo "用法：$0 {start|stop|restart|status}" >&2; exit 2 ;;
esac
