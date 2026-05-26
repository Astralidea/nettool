#!/usr/bin/env bash
# nettool — 网络故障诊断脚本
# 用法: ./nettool.sh [target] [-v] [--install-deps [-y]] [-h]

LC_ALL=C
export LC_ALL

# ─── 配置 ──────────────────────────────────────────────────────────────
PING_TARGETS=("8.8.8.8" "1.1.1.1" "223.5.5.5")
DNS_TEST_DOMAINS=("www.baidu.com" "www.google.com" "github.com")
DNS_COMPARE_SERVERS=("8.8.8.8" "1.1.1.1" "223.5.5.5")
HTTP_TEST_URLS=("https://www.baidu.com" "https://www.google.com" "https://github.com")
PING_TIMEOUT=2
DIG_TIMEOUT=3
CURL_TIMEOUT=8
TRACEROUTE_MAX_HOPS=15

# ─── 全局状态 ──────────────────────────────────────────────────────────
VERBOSE=0
INSTALL_DEPS=0
INSTALL_APPLY=0
COLLECT=0
COLLECT_FILE=""
TARGET=""
OS=""
FAILED_LAYERS=()
EXTRA_NOTES=()

# ─── 颜色 ──────────────────────────────────────────────────────────────
if [[ -t 1 ]] && [[ "${NO_COLOR:-}" == "" ]]; then
    C_RED=$'\033[31m'
    C_GREEN=$'\033[32m'
    C_YELLOW=$'\033[33m'
    C_BLUE=$'\033[34m'
    C_GRAY=$'\033[90m'
    C_BOLD=$'\033[1m'
    C_RESET=$'\033[0m'
else
    C_RED='' C_GREEN='' C_YELLOW='' C_BLUE='' C_GRAY='' C_BOLD='' C_RESET=''
fi

# ─── 输出辅助 ──────────────────────────────────────────────────────────
ok()    { printf "  ${C_GREEN}✓${C_RESET}  %s\n" "$*"; }
fail()  { printf "  ${C_RED}✗${C_RESET}  %s\n" "$*"; }
warn()  { printf "  ${C_YELLOW}⚠${C_RESET}  %s\n" "$*"; }
skip()  { printf "  ${C_GRAY}—${C_RESET}  %s\n" "$*"; }
info()  { printf "     %s\n" "$*"; }
hdr()   { printf "${C_BOLD}%s${C_RESET}\n" "$*"; }
step()  {
    # 中文宽字符无法用 printf %-Ns 对齐，按标签手工补空格至 ≈12 列
    local idx="$1" label="$2" pad
    case "$label" in
        "网络接口"|"默认网关"|"网关可达"|"公网连通"|"DNS 配置"|"DNS 解析"|"代理变量") pad="    " ;;
        "HTTPS  请求"|"Wi-Fi 状态") pad="  " ;;
        *) pad="    " ;;
    esac
    printf "${C_BOLD}[%s] %s${C_RESET}%s" "$idx" "$label" "$pad"
}
# 在 verbose 模式下把命令和输出缓存到 _VLOG_BUF，由 flushv() 在 ok/fail/skip 之后打印
_VLOG_BUF=""
vlog()  {
    if [[ $VERBOSE -eq 1 ]]; then
        _VLOG_BUF="${_VLOG_BUF}    ${C_GRAY}\$ $1${C_RESET}"$'\n'
        if [[ -n "${2:-}" ]]; then
            _VLOG_BUF="${_VLOG_BUF}$(printf '%s\n' "$2" | sed 's/^/      /')"$'\n'
        fi
    fi
}
flushv() {
    if [[ -n "$_VLOG_BUF" ]]; then
        printf "%s" "$_VLOG_BUF"
        _VLOG_BUF=""
    fi
}
# 重新定义 ok/fail/warn/skip 以在末尾自动 flushv（覆盖上面的占位定义）
ok()   { printf "  ${C_GREEN}✓${C_RESET}  %s\n" "$*"; flushv; }
fail() { printf "  ${C_RED}✗${C_RESET}  %s\n" "$*"; flushv; }
warn() { printf "  ${C_YELLOW}⚠${C_RESET}  %s\n" "$*"; flushv; }
skip() { printf "  ${C_GRAY}—${C_RESET}  %s\n" "$*"; flushv; }

# ─── 工具探测 ──────────────────────────────────────────────────────────
detect_os() {
    case "$(uname -s)" in
        Darwin) OS="macos" ;;
        Linux)
            if [[ -r /etc/os-release ]]; then
                # shellcheck disable=SC1091
                . /etc/os-release
                OS="linux:${ID:-unknown}"
            else
                OS="linux:unknown"
            fi
            ;;
        *) OS="other:$(uname -s)" ;;
    esac
}

detect_tools() {
    :  # 兼容老调用点，工具按需通过 have() 检查
}

have() { command -v "$1" >/dev/null 2>&1; }

# ─── 检测函数 ──────────────────────────────────────────────────────────

# 1. 网络接口与 IP
check_interface() {
    step "1/9" "网络接口"
    local ip_addr="" iface=""
    if have ifconfig; then
        # macOS / BSD 风格
        local out
        out=$(ifconfig 2>/dev/null)
        vlog "ifconfig" "$out"
        # 找第一个非 lo 且 status: active 或 inet 非 127 的接口
        while IFS= read -r line; do
            if [[ "$line" =~ ^([a-zA-Z0-9]+):.*flags= ]]; then
                iface="${BASH_REMATCH[1]}"
            elif [[ "$line" =~ inet[[:space:]]+([0-9]+\.[0-9]+\.[0-9]+\.[0-9]+) ]] && [[ "$iface" != "lo0" ]] && [[ "$iface" != "lo" ]]; then
                local candidate="${BASH_REMATCH[1]}"
                if [[ "$candidate" != "127."* ]] && [[ "$candidate" != "169.254."* ]]; then
                    ip_addr="$candidate"
                    break
                fi
            fi
        done <<< "$out"
    elif have ip; then
        local out
        out=$(ip -4 addr show 2>/dev/null)
        vlog "ip -4 addr show" "$out"
        while IFS= read -r line; do
            if [[ "$line" =~ ^[0-9]+:[[:space:]]+([^:]+): ]]; then
                iface="${BASH_REMATCH[1]}"
            elif [[ "$line" =~ inet[[:space:]]+([0-9]+\.[0-9]+\.[0-9]+\.[0-9]+) ]] && [[ "$iface" != "lo" ]]; then
                local candidate="${BASH_REMATCH[1]}"
                if [[ "$candidate" != "127."* ]] && [[ "$candidate" != "169.254."* ]]; then
                    ip_addr="$candidate"
                    break
                fi
            fi
        done <<< "$out"
    else
        skip "缺 ifconfig / ip，跳过"
        return 0
    fi

    if [[ -n "$ip_addr" ]]; then
        ok "$iface  $ip_addr"
        return 0
    fi
    fail "未取得有效 IP（可能 DHCP 失败 / 未连接）"
    FAILED_LAYERS+=("NO_IP")
    return 1
}

# 2. 默认网关
GATEWAY=""
check_gateway() {
    step "2/9" "默认网关"
    local gw=""
    if [[ "$OS" == "macos" ]] && have netstat; then
        local out
        out=$(netstat -rn -f inet 2>/dev/null)
        vlog "netstat -rn -f inet" "$out"
        gw=$(printf '%s\n' "$out" | awk '$1 == "default" {print $2; exit}')
    elif have ip; then
        local out
        out=$(ip route show default 2>/dev/null)
        vlog "ip route show default" "$out"
        gw=$(printf '%s\n' "$out" | awk '/^default/ {print $3; exit}')
    elif have route; then
        local out
        out=$(route -n 2>/dev/null)
        vlog "route -n" "$out"
        gw=$(printf '%s\n' "$out" | awk '$1 == "0.0.0.0" {print $2; exit}')
    elif have netstat; then
        local out
        out=$(netstat -rn 2>/dev/null)
        vlog "netstat -rn" "$out"
        gw=$(printf '%s\n' "$out" | awk '$1 == "0.0.0.0" || $1 == "default" {print $2; exit}')
    fi

    if [[ -n "$gw" ]] && [[ "$gw" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
        GATEWAY="$gw"
        ok "$gw"
        return 0
    fi
    fail "找不到默认路由"
    FAILED_LAYERS+=("NO_GATEWAY")
    return 1
}

# 3. 网关 ping
check_gateway_reachable() {
    step "3/9" "网关可达"
    if [[ -z "$GATEWAY" ]]; then
        skip "无网关，跳过"
        return 0
    fi
    if ! have ping; then
        skip "缺 ping，跳过"
        return 0
    fi
    local out rc
    out=$(ping -c 3 -W "$PING_TIMEOUT" "$GATEWAY" 2>&1) || true
    # macOS 用 -t 不是 -W；尝试两种
    if printf '%s' "$out" | grep -qi "invalid"; then
        out=$(ping -c 3 -t "$((PING_TIMEOUT * 3))" "$GATEWAY" 2>&1) || true
    fi
    vlog "ping -c 3 $GATEWAY" "$out"
    local stats
    stats=$(printf '%s\n' "$out" | grep -E "packets transmitted" || true)
    local loss
    loss=$(printf '%s' "$stats" | grep -oE "[0-9.]+% packet loss" | grep -oE "[0-9.]+" || echo "100")
    if [[ -z "$loss" ]]; then loss=100; fi
    # 取整比较
    local loss_int=${loss%.*}
    if [[ "$loss_int" -lt 100 ]]; then
        local rtt
        rtt=$(printf '%s\n' "$out" | grep -E "min/avg|round-trip" | awk -F'=' '{print $2}' | awk -F'/' '{print $2"ms"}' | head -1)
        ok "丢包 ${loss}%${rtt:+, avg $rtt}"
        return 0
    fi
    fail "网关 ping 不通 (丢包 100%)"
    FAILED_LAYERS+=("GATEWAY_DOWN")
    return 1
}

# 4. 公网 IP 连通
check_internet() {
    step "4/9" "公网连通"
    if ! have ping; then
        skip "缺 ping，跳过"
        return 0
    fi
    local any_ok=0 results=""
    for target in "${PING_TARGETS[@]}"; do
        local out
        out=$(ping -c 2 -W "$PING_TIMEOUT" "$target" 2>&1) || true
        if printf '%s' "$out" | grep -qi "invalid"; then
            out=$(ping -c 2 -t "$((PING_TIMEOUT * 2))" "$target" 2>&1) || true
        fi
        vlog "ping -c 2 $target" "$out"
        local loss
        loss=$(printf '%s\n' "$out" | grep -oE "[0-9.]+% packet loss" | grep -oE "[0-9.]+" | head -1)
        if [[ -z "$loss" ]]; then loss=100; fi
        local loss_int=${loss%.*}
        if [[ "$loss_int" -lt 100 ]]; then
            any_ok=1
            results="${results}${target}=${loss}%丢包 "
        else
            results="${results}${target}=不通 "
        fi
    done

    if [[ $any_ok -eq 1 ]]; then
        ok "$results"
        return 0
    fi
    fail "所有公网 IP 均不可达: $results"
    FAILED_LAYERS+=("INTERNET_DOWN")
    return 1
}

# 5. DNS 服务器配置
DNS_SERVERS=()
check_dns_servers() {
    step "5/9" "DNS 配置"
    DNS_SERVERS=()
    if [[ "$OS" == "macos" ]] && have scutil; then
        local out
        out=$(scutil --dns 2>/dev/null)
        vlog "scutil --dns | head -50" "$(printf '%s' "$out" | head -50)"
        while IFS= read -r srv; do
            [[ -n "$srv" ]] && DNS_SERVERS+=("$srv")
        done < <(printf '%s\n' "$out" | awk '/nameserver\[[0-9]+\]/ {print $3}' | sort -u)
    elif [[ -r /etc/resolv.conf ]]; then
        vlog "cat /etc/resolv.conf" "$(cat /etc/resolv.conf 2>/dev/null)"
        while IFS= read -r srv; do
            [[ -n "$srv" ]] && DNS_SERVERS+=("$srv")
        done < <(awk '/^nameserver/ {print $2}' /etc/resolv.conf 2>/dev/null)
    fi

    if [[ ${#DNS_SERVERS[@]} -gt 0 ]]; then
        ok "$(IFS=', '; echo "${DNS_SERVERS[*]}")"
        return 0
    fi
    fail "未配置 DNS 服务器"
    FAILED_LAYERS+=("NO_DNS_SERVER")
    return 1
}

# 6. DNS 解析（含与公共 DNS 对比）
check_dns_resolution() {
    step "6/9" "DNS 解析"
    # 如果公网不通，跳过
    if [[ " ${FAILED_LAYERS[*]} " =~ " INTERNET_DOWN " ]]; then
        skip "跳过（公网不通）"
        return 0
    fi
    if ! have dig && ! have nslookup && ! have host; then
        skip "缺 dig / nslookup / host，跳过"
        return 0
    fi

    local local_fail=0 local_total=0 local_results=""
    local resolver_cmd
    if have dig; then
        resolver_cmd="dig +short +time=$DIG_TIMEOUT +tries=1"
    elif have host; then
        resolver_cmd="host -W $DIG_TIMEOUT"
    else
        resolver_cmd="nslookup"
    fi

    for d in "${DNS_TEST_DOMAINS[@]}"; do
        local_total=$((local_total + 1))
        local out
        out=$($resolver_cmd "$d" 2>&1) || true
        vlog "$resolver_cmd $d" "$out"
        if printf '%s\n' "$out" | grep -qE "([0-9]+\.[0-9]+\.[0-9]+\.[0-9]+|has address)"; then
            local_results="${local_results}${d}=✓ "
        else
            local_fail=$((local_fail + 1))
            local_results="${local_results}${d}=✗ "
        fi
    done

    if [[ $local_fail -eq $local_total ]]; then
        fail "所有域名解析失败: $local_results"
        FAILED_LAYERS+=("DNS_FAIL")
        return 1
    fi

    # 对比公共 DNS 探测劫持 —— 用 example.com（无 CDN，稳定单 IP），避免误报
    local hijack_suspect=0
    if have dig; then
        local probe="example.com"
        local local_ips pub_ips_all=""
        local_ips=$(dig +short +time=$DIG_TIMEOUT +tries=1 "$probe" 2>/dev/null | grep -E '^[0-9]+\.' | sort -u | tr '\n' ',' || true)
        for pubsrv in "${DNS_COMPARE_SERVERS[@]}"; do
            local pub_ips
            pub_ips=$(dig +short +time=$DIG_TIMEOUT +tries=1 "@$pubsrv" "$probe" 2>/dev/null | grep -E '^[0-9]+\.' | sort -u | tr '\n' ',' || true)
            pub_ips_all="${pub_ips_all}${pub_ips}"
            vlog "dig @$pubsrv $probe" "$pub_ips"
        done
        # 本地有解析结果，但与所有公共 DNS 完全无交集 → 怀疑劫持
        if [[ -n "$local_ips" ]] && [[ -n "$pub_ips_all" ]]; then
            local matched=0
            IFS=',' read -ra local_arr <<< "$local_ips"
            for lip in "${local_arr[@]}"; do
                [[ -z "$lip" ]] && continue
                if printf '%s' "$pub_ips_all" | grep -q "$lip"; then
                    matched=1
                    break
                fi
            done
            if [[ $matched -eq 0 ]]; then
                hijack_suspect=1
            fi
        fi
    fi

    if [[ $local_fail -gt 0 ]]; then
        warn "部分失败: $local_results"
        FAILED_LAYERS+=("DNS_PARTIAL")
    elif [[ $hijack_suspect -eq 1 ]]; then
        warn "example.com 本地解析与公共 DNS 完全不一致，疑似劫持"
        FAILED_LAYERS+=("DNS_HIJACK_SUSPECT")
    else
        ok "${DNS_TEST_DOMAINS[*]} 全部解析正常"
    fi
    return 0
}

# 7. HTTPS 可达
check_https() {
    step "7/9" "HTTPS  请求"
    if [[ " ${FAILED_LAYERS[*]} " =~ " INTERNET_DOWN " ]] || [[ " ${FAILED_LAYERS[*]} " =~ " DNS_FAIL " ]]; then
        skip "跳过（公网或 DNS 不通）"
        return 0
    fi
    if ! have curl; then
        skip "缺 curl，跳过"
        return 0
    fi
    local any_ok=0 fail_msgs=""
    for url in "${HTTP_TEST_URLS[@]}"; do
        local out code time_total
        out=$(curl -sS -o /dev/null --max-time "$CURL_TIMEOUT" -w '%{http_code} %{time_total}' "$url" 2>&1) || true
        vlog "curl --max-time $CURL_TIMEOUT $url" "$out"
        code=$(printf '%s' "$out" | awk '{print $1}')
        time_total=$(printf '%s' "$out" | awk '{print $2}')
        if [[ "$code" =~ ^[23] ]]; then
            any_ok=1
            EXTRA_NOTES+=("$url → $code (${time_total}s)")
        else
            fail_msgs="${fail_msgs}${url}=${out} ; "
        fi
    done
    if [[ $any_ok -eq 1 ]]; then
        ok "至少一个 HTTPS 端点返回 2xx/3xx"
        return 0
    fi
    fail "所有 HTTPS 测试失败: $fail_msgs"
    FAILED_LAYERS+=("HTTPS_FAIL")
    return 1
}

# 8. 代理变量
check_proxy_env() {
    step "8/9" "代理变量"
    local found=""
    for var in HTTP_PROXY HTTPS_PROXY ALL_PROXY NO_PROXY http_proxy https_proxy all_proxy no_proxy; do
        local val="${!var:-}"
        if [[ -n "$val" ]]; then
            found="${found}${var}=${val}  "
        fi
    done
    if [[ -n "$found" ]]; then
        warn "检测到代理: $found"
        FAILED_LAYERS+=("PROXY_SET")
        EXTRA_NOTES+=("代理变量: $found")
    else
        ok "无"
    fi
    return 0
}

# 9. Wi-Fi (macOS only) — 仅在拿不到 IP 时作为提示，不算独立失败
check_wifi() {
    step "9/9" "Wi-Fi 状态"
    if [[ "$OS" != "macos" ]]; then
        skip "非 macOS，跳过"
        return 0
    fi
    # 尝试多种方式拿 SSID（新版 macOS 出于隐私限制，多数命令拿不到）
    local ssid=""
    if have ipconfig; then
        ssid=$(ipconfig getsummary en0 2>/dev/null | awk -F ' SSID : ' '/ SSID :/{print $2; exit}')
    fi
    if [[ -z "$ssid" ]] && have networksetup; then
        local out
        out=$(networksetup -getairportnetwork en0 2>/dev/null) || true
        vlog "networksetup -getairportnetwork en0" "$out"
        if printf '%s' "$out" | grep -qi "Current Wi-Fi Network:"; then
            ssid=$(printf '%s' "$out" | sed 's/.*: //')
        fi
    fi

    # 接口是否启用 / 关联状态
    local power="" assoc=""
    if have networksetup; then
        power=$(networksetup -getairportpower en0 2>/dev/null | awk -F': ' '{print $2}')
    fi

    if [[ "$power" == "Off" ]]; then
        fail "Wi-Fi 已关闭"
        FAILED_LAYERS+=("WIFI_DOWN")
        return 1
    fi

    if [[ -n "$ssid" ]]; then
        ok "SSID=$ssid"
    else
        # 拿不到 SSID 不代表没连，只是 macOS 隐私限制
        skip "无法获取 SSID（macOS 隐私限制），但接口已开启"
    fi
    return 0
}

# 目标专项检测
check_target() {
    local target="$1"
    printf "\n${C_BOLD}═══ 目标专项: %s ═══${C_RESET}\n" "$target"

    # 解析 URL / host / port
    local proto="" host="" port="" path=""
    if [[ "$target" =~ ^(https?)://([^/:]+)(:([0-9]+))?(/.*)?$ ]]; then
        proto="${BASH_REMATCH[1]}"
        host="${BASH_REMATCH[2]}"
        port="${BASH_REMATCH[4]}"
        path="${BASH_REMATCH[5]}"
        [[ -z "$port" ]] && { [[ "$proto" == "https" ]] && port=443 || port=80; }
    elif [[ "$target" =~ ^([^:]+):([0-9]+)$ ]]; then
        host="${BASH_REMATCH[1]}"
        port="${BASH_REMATCH[2]}"
    else
        host="$target"
    fi
    info "解析: proto=${proto:-—} host=$host port=${port:-—}"

    local is_ip=0
    [[ "$host" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]] && is_ip=1

    # 1. DNS
    if [[ $is_ip -eq 0 ]]; then
        printf "${C_BOLD}[T1] DNS 解析${C_RESET}      "
        if have dig; then
            local r
            r=$(dig +short +time=$DIG_TIMEOUT +tries=1 "$host" 2>&1 | grep -E '^[0-9]+\.' | head -3 || true)
            vlog "dig +short $host" "$r"
            if [[ -n "$r" ]]; then
                ok "$(printf '%s' "$r" | tr '\n' ' ')"
            else
                fail "解析失败"
                FAILED_LAYERS+=("TARGET_DNS")
            fi
        else
            skip "缺 dig"
        fi
    fi

    # 2. ping
    printf "${C_BOLD}[T2] Ping${C_RESET}            "
    if have ping; then
        local out
        out=$(ping -c 3 -W "$PING_TIMEOUT" "$host" 2>&1) || true
        if printf '%s' "$out" | grep -qi "invalid"; then
            out=$(ping -c 3 -t "$((PING_TIMEOUT * 3))" "$host" 2>&1) || true
        fi
        vlog "ping -c 3 $host" "$out"
        local loss
        loss=$(printf '%s\n' "$out" | grep -oE "[0-9.]+% packet loss" | grep -oE "[0-9.]+" | head -1)
        if [[ -z "$loss" ]]; then loss=100; fi
        local loss_int=${loss%.*}
        if [[ "$loss_int" -lt 100 ]]; then
            local rtt
            rtt=$(printf '%s\n' "$out" | grep -E "min/avg|round-trip" | awk -F'=' '{print $2}' | awk -F'/' '{print $2"ms"}' | head -1)
            ok "丢包 ${loss}%${rtt:+, avg $rtt}"
        else
            fail "ping 不通"
            FAILED_LAYERS+=("TARGET_PING")
        fi
    else
        skip "缺 ping"
    fi

    # 3. traceroute
    printf "${C_BOLD}[T3] Traceroute${C_RESET}      "
    if have traceroute; then
        local out
        out=$(traceroute -m "$TRACEROUTE_MAX_HOPS" -w 2 "$host" 2>&1) || true
        vlog "traceroute -m $TRACEROUTE_MAX_HOPS $host" "$out"
        local last_line
        last_line=$(printf '%s\n' "$out" | tail -1)
        local hops
        hops=$(printf '%s\n' "$out" | grep -cE '^[[:space:]]*[0-9]+ ' || true)
        info "共 $hops 跳，末跳: $(printf '%s' "$last_line" | awk '{$1=$1; print}')"
    else
        skip "缺 traceroute"
    fi

    # 4. 端口
    if [[ -n "$port" ]]; then
        printf "${C_BOLD}[T4] 端口 ${port}${C_RESET}        "
        if have nc; then
            local out
            out=$(nc -zv -w 3 "$host" "$port" 2>&1) || true
            vlog "nc -zv -w 3 $host $port" "$out"
            if printf '%s' "$out" | grep -qiE "succeed|open"; then
                ok "可达"
            else
                fail "端口不通"
                FAILED_LAYERS+=("TARGET_PORT")
            fi
        else
            skip "缺 nc"
        fi
    fi

    # 5. HTTPS / HTTP
    if [[ -n "$proto" ]]; then
        printf "${C_BOLD}[T5] HTTP${C_RESET}            "
        if have curl; then
            local out code time_total
            out=$(curl -sS -o /dev/null --max-time "$CURL_TIMEOUT" -w '%{http_code} %{time_total} %{ssl_verify_result}' "$target" 2>&1) || true
            vlog "curl --max-time $CURL_TIMEOUT $target" "$out"
            code=$(printf '%s' "$out" | awk '{print $1}')
            time_total=$(printf '%s' "$out" | awk '{print $2}')
            if [[ "$code" =~ ^[23] ]]; then
                ok "HTTP $code (${time_total}s)"
            elif [[ "$code" =~ ^[45] ]]; then
                warn "HTTP $code (${time_total}s) - 服务端返回错误"
                FAILED_LAYERS+=("TARGET_HTTP_ERR")
            else
                fail "请求失败: $out"
                FAILED_LAYERS+=("TARGET_HTTP_FAIL")
            fi

            # 详细 TLS 信息（仅 verbose 或失败时）
            if [[ $VERBOSE -eq 1 ]] || [[ ! "$code" =~ ^[23] ]]; then
                if [[ "$proto" == "https" ]]; then
                    info "TLS 详情:"
                    curl -sSv -o /dev/null --max-time "$CURL_TIMEOUT" "$target" 2>&1 \
                        | grep -E "^\*.*(SSL|TLS|certificate|subject|issuer|expire)" \
                        | sed 's/^/      /' || true
                fi
            fi
        else
            skip "缺 curl"
        fi
    fi
}

# ─── 诊断 ──────────────────────────────────────────────────────────────
diagnose() {
    printf "\n${C_BOLD}═══ 诊断结论 ═══${C_RESET}\n"

    local layers=" ${FAILED_LAYERS[*]} "
    local main_cause="" details="" suggestions=()

    # 按层级优先级，最底层故障决定主因
    if [[ "$layers" =~ " NO_IP " ]]; then
        main_cause="没拿到 IP — DHCP 失败或物理连接异常"
        details="网卡未获得有效 IPv4 地址（排除 127.x 与 169.254.x 自分配地址）"
        suggestions=(
            "检查网线是否插紧 / Wi-Fi 是否连上"
            "重新插拔网线或重连 Wi-Fi"
            "重启网络接口：sudo ifconfig en0 down && sudo ifconfig en0 up (mac) 或 sudo dhclient -r && sudo dhclient (linux)"
            "重启路由器排除 DHCP 池耗尽"
        )
    elif [[ "$layers" =~ " NO_GATEWAY " ]]; then
        main_cause="无默认路由"
        details="拿到了 IP，但路由表里没有 default 路由"
        suggestions=(
            "DHCP 续约：sudo ipconfig set en0 BOOTP && sudo ipconfig set en0 DHCP (mac)"
            "手动加默认路由：sudo route add default <gateway-ip>"
            "检查是否被 VPN / 公司软件清掉了默认路由"
        )
    elif [[ "$layers" =~ " GATEWAY_DOWN " ]]; then
        main_cause="本地网络问题（网关不可达）"
        details="有 IP 有路由，但 ping 网关丢包 100%"
        suggestions=(
            "重启路由器 / 交换机"
            "确认是否在正确的网段（IP 与网关是否同子网）"
            "检查防火墙是否拦截了 ICMP"
            "Wi-Fi 信号是否太弱"
        )
    elif [[ "$layers" =~ " INTERNET_DOWN " ]]; then
        main_cause="出口 / ISP 问题"
        details="网关通，但 ${PING_TARGETS[*]} 均 ping 不通（绕过 DNS 走 IP）"
        suggestions=(
            "换个网络验证（手机热点 / 4G）排除本机问题"
            "检查光猫 / 调制解调器指示灯，必要时重启"
            "拨号上网的话检查拨号状态"
            "联系 ISP 运营商"
        )
    elif [[ "$layers" =~ " DNS_FAIL " ]]; then
        main_cause="DNS 故障"
        details="公网可达（${PING_TARGETS[0]} 通），但所有测试域名解析失败"
        suggestions=(
            "临时换 DNS："
            "  macOS:  sudo networksetup -setdnsservers Wi-Fi 1.1.1.1 8.8.8.8"
            "  Linux:  编辑 /etc/resolv.conf 加 nameserver 1.1.1.1"
            "刷新 DNS 缓存："
            "  macOS:  sudo dscacheutil -flushcache && sudo killall -HUP mDNSResponder"
            "  Linux:  sudo systemctl restart systemd-resolved 或 sudo resolvectl flush-caches"
            "检查 /etc/hosts 是否被异常修改"
        )
    elif [[ "$layers" =~ " DNS_HIJACK_SUSPECT " ]]; then
        main_cause="疑似 DNS 劫持或本地解析异常"
        details="example.com 本地解析与公共 DNS (${DNS_COMPARE_SERVERS[*]}) 完全不一致（已规避 CDN 干扰）"
        suggestions=(
            "用 dig 对比一下：dig @1.1.1.1 example.com  vs  dig example.com"
            "检查 /etc/hosts 是否有人为修改"
            "换公共 DNS（见上一条 DNS_FAIL 的换 DNS 命令）"
            "确认路由器 DNS 设置是否被劫持"
        )
    elif [[ "$layers" =~ " HTTPS_FAIL " ]]; then
        main_cause="应用层 / TLS / 代理问题"
        details="ping 通、DNS 也通，但 HTTPS 请求全部失败"
        suggestions=(
            "检查是否设置了代理：env | grep -i proxy"
            "检查系统时间是否正确（证书校验需要时间正确）：date"
            "试试 curl -v 看 TLS 握手在哪步失败"
            "是否被防火墙基于 SNI 阻断（公司网络常见）"
            "尝试关闭 VPN / 安全软件后重试"
        )
    elif [[ "$layers" =~ " DNS_PARTIAL " ]]; then
        main_cause="DNS 部分域名解析失败"
        details="部分测试域名能解析，部分不能"
        suggestions=(
            "查看具体失败的域名是否在国内可访问（如 google 在某些网络下被阻断）"
            "尝试换 DNS（见 DNS_FAIL 段建议）"
        )
    elif [[ ${#FAILED_LAYERS[@]} -eq 0 ]]; then
        printf "  ${C_GREEN}基础网络一切正常${C_RESET}\n"
        if [[ -n "$TARGET" ]]; then
            printf "\n  目标专项检测见上方 [T*] 段。\n"
        fi
        return 0
    elif [[ -n "$TARGET" ]] && [[ ! "$layers" =~ \ (NO_IP|NO_GATEWAY|GATEWAY_DOWN|INTERNET_DOWN|DNS_FAIL|HTTPS_FAIL)\  ]]; then
        # 基础全通，仅目标失败 — 主因结论在下方"关于目标"段细化
        printf "  ${C_GREEN}基础网络正常，仅目标 %s 有问题${C_RESET}\n" "$TARGET"
        # 跳过通用建议，直接走到下面的 target 段
    else
        main_cause="未匹配的故障组合"
        details="失败标记:${FAILED_LAYERS[*]}"
        suggestions=("启用 -v 模式重跑获取详细信息")
    fi

    if [[ -n "$main_cause" ]]; then
        printf "  ${C_BOLD}主因:${C_RESET} ${C_RED}%s${C_RESET}\n" "$main_cause"
        printf "  ${C_BOLD}依据:${C_RESET} %s\n" "$details"
        printf "  ${C_BOLD}建议:${C_RESET}\n"
        local i=1
        for s in "${suggestions[@]}"; do
            printf "    %d. %s\n" "$i" "$s"
            i=$((i + 1))
        done
    fi

    # 附加提示
    if [[ "$layers" =~ " PROXY_SET " ]]; then
        printf "\n  ${C_YELLOW}附加:${C_RESET} 检测到 HTTP/HTTPS 代理环境变量，如果不是预期的，先 unset 后重试\n"
    fi

    # 目标专项的二次结论
    if [[ -n "$TARGET" ]]; then
        printf "\n  ${C_BOLD}关于目标 %s:${C_RESET}\n" "$TARGET"
        if [[ "$layers" =~ " TARGET_DNS " ]]; then
            printf "    • 目标域名 DNS 解析失败 — 域名是否拼错？是否仅内网可解析？\n"
        elif [[ "$layers" =~ " TARGET_PING " ]] && [[ ! "$layers" =~ " INTERNET_DOWN " ]]; then
            printf "    • 域名能解析但 ping 不通 — 目标可能禁 ICMP，或路由黑洞；看 [T3] traceroute 卡在哪跳\n"
        elif [[ "$layers" =~ " TARGET_PORT " ]] && [[ ! "$layers" =~ " TARGET_PING " ]]; then
            printf "    • 主机通但端口不通 — 服务未启动或被防火墙拦截\n"
        elif [[ "$layers" =~ " TARGET_HTTP_FAIL " ]]; then
            printf "    • 网络层通但 HTTP 失败 — 检查 TLS / 证书 / 是否需要鉴权头\n"
        elif [[ "$layers" =~ " TARGET_HTTP_ERR " ]]; then
            printf "    • HTTP 4xx/5xx — 服务端返回错误，不是网络问题\n"
        else
            if [[ ! "$layers" =~ " TARGET_" ]]; then
                printf "    • 目标可达，所有检查通过\n"
            fi
        fi
    fi
}

# ─── collect 额外收集 ──────────────────────────────────────────────────
# 把诊断时不会展开打印的"更全/更原始"的网络信息也 dump 出来，便于离线诊断
collect_extra() {
    printf "\n═══ 附加原始信息（供离线诊断） ═══\n"

    _dump() {
        local title="$1"; shift
        printf "\n── %s ──\n" "$title"
        printf "$ %s\n" "$*"
        "$@" 2>&1 || true
    }
    _dump_cmd() {
        local title="$1" cmd="$2"
        printf "\n── %s ──\n" "$title"
        printf "$ %s\n" "$cmd"
        eval "$cmd" 2>&1 || true
    }
    _dump_file() {
        local title="$1" file="$2"
        printf "\n── %s (%s) ──\n" "$title" "$file"
        if [[ -r "$file" ]]; then
            cat "$file" 2>&1 || true
        else
            printf "(文件不存在或不可读)\n"
        fi
    }

    # 系统信息
    printf "\n# 系统\n"
    _dump "uname" uname -a
    if [[ "$OS" == "macos" ]] && have sw_vers; then
        _dump "sw_vers" sw_vers
    elif [[ -r /etc/os-release ]]; then
        _dump_file "os-release" /etc/os-release
    fi
    _dump_cmd "hostname" "hostname; hostname -f 2>/dev/null"
    _dump_cmd "date" "date; date -u"
    _dump_cmd "uptime" "uptime"

    # 网络接口
    printf "\n# 网络接口（完整）\n"
    if have ifconfig; then
        _dump "ifconfig -a" ifconfig -a
    fi
    if have ip; then
        _dump_cmd "ip addr" "ip -4 addr; echo; ip -6 addr"
        _dump "ip link" ip link
    fi
    if [[ "$OS" == "macos" ]] && have networksetup; then
        _dump_cmd "networksetup -listallhardwareports" "networksetup -listallhardwareports"
    fi

    # 路由
    printf "\n# 路由表\n"
    if [[ "$OS" == "macos" ]] && have netstat; then
        _dump "netstat -rn" netstat -rn
    elif have ip; then
        _dump "ip route" ip route
        _dump "ip -6 route" ip -6 route
    fi

    # DNS
    printf "\n# DNS\n"
    if [[ "$OS" == "macos" ]] && have scutil; then
        _dump "scutil --dns" scutil --dns
        _dump "scutil --proxy" scutil --proxy
    fi
    _dump_file "resolv.conf" /etc/resolv.conf
    _dump_file "hosts (前 50 行)" /etc/hosts
    # 同时 dig 几个域名，含 +trace 但限 5 跳，避免过长
    if have dig; then
        for d in example.com www.google.com github.com www.baidu.com; do
            _dump_cmd "dig $d" "dig +time=3 +tries=1 $d"
            _dump_cmd "dig @8.8.8.8 $d" "dig +time=3 +tries=1 @8.8.8.8 $d"
        done
    fi

    # ARP
    printf "\n# ARP 邻居表\n"
    if have arp; then
        _dump "arp -an" arp -an
    elif have ip; then
        _dump "ip neigh" ip neigh
    fi

    # 活动连接（限制行数）
    printf "\n# 活动 TCP 连接（前 50 条）\n"
    if have netstat; then
        if [[ "$OS" == "macos" ]]; then
            _dump_cmd "netstat -anp tcp | head -50" "netstat -anp tcp | head -50"
        else
            _dump_cmd "netstat -ant | head -50" "netstat -ant | head -50"
        fi
    elif have ss; then
        _dump_cmd "ss -tan | head -50" "ss -tan | head -50"
    fi

    # 监听端口
    printf "\n# 本机监听端口\n"
    if have netstat; then
        if [[ "$OS" == "macos" ]]; then
            _dump_cmd "netstat -an -p tcp | grep LISTEN" "netstat -an -p tcp | grep LISTEN"
        else
            _dump_cmd "netstat -tlnp 2>/dev/null || netstat -tln" "netstat -tlnp 2>/dev/null || netstat -tln"
        fi
    elif have ss; then
        _dump "ss -tln" ss -tln
    fi

    # Wi-Fi 详情（mac）
    if [[ "$OS" == "macos" ]]; then
        printf "\n# Wi-Fi 详情\n"
        if have system_profiler; then
            _dump_cmd "system_profiler SPAirPortDataType (limited)" \
                "system_profiler SPAirPortDataType 2>/dev/null | head -80"
        fi
        if have networksetup; then
            _dump "networksetup -getairportpower en0" networksetup -getairportpower en0
        fi
        if have ipconfig; then
            _dump_cmd "ipconfig getsummary en0 | head -40" "ipconfig getsummary en0 | head -40"
        fi
    fi

    # 代理 / 环境变量
    printf "\n# 代理相关环境变量\n"
    _dump_cmd "env | grep -i proxy" "env | grep -iE 'proxy|no_proxy' || echo '(无)'"

    # IPv6 简单测试
    printf "\n# IPv6 简单测试\n"
    if have ping6; then
        _dump_cmd "ping6 -c 2 2001:4860:4860::8888" "ping6 -c 2 -W 2 2001:4860:4860::8888 2>&1 | head -10"
    elif have ping; then
        _dump_cmd "ping -6 / ping6 不可用，跳过" "echo skip"
    fi

    # 公网出口 IP (curl)
    if have curl; then
        printf "\n# 公网出口 IP（仅当 HTTPS 通时有效）\n"
        _dump_cmd "curl ifconfig.me" "curl -sS --max-time 5 https://ifconfig.me 2>&1 || echo '(获取失败)'"
    fi

    # MTU 测试到网关（不阻塞）
    if [[ -n "$GATEWAY" ]] && have ping; then
        printf "\n# MTU 探测到网关 %s\n" "$GATEWAY"
        # 几个常见 MTU 边界值
        for size in 1472 1452 1400 1200; do
            _dump_cmd "ping -c 1 -W 2 -D -s $size $GATEWAY (don't-fragment)" \
                "ping -c 1 -W 2 -D -s $size $GATEWAY 2>&1 | head -3 || ping -c 1 -t 2 -D -s $size $GATEWAY 2>&1 | head -3"
        done
    fi

    printf "\n═══ 收集完成 ═══\n"
}

# ─── install-deps ──────────────────────────────────────────────────────
install_deps() {
    detect_os
    detect_tools

    local needed=(ping dig curl traceroute nc)
    local missing=()
    for t in "${needed[@]}"; do
        if ! have "$t"; then
            missing+=("$t")
        fi
    done

    printf "${C_BOLD}平台:${C_RESET} %s\n" "$OS"
    if [[ ${#missing[@]} -eq 0 ]]; then
        printf "${C_GREEN}所有核心工具已就绪，无需安装。${C_RESET}\n"
        return 0
    fi
    printf "${C_YELLOW}缺失:${C_RESET} %s\n\n" "${missing[*]}"

    local cmds=()
    case "$OS" in
        macos)
            printf "macOS 默认自带这些工具，理论上不该缺。如确实缺，可用 Homebrew：\n"
            cmds=("brew install bind curl iputils traceroute netcat")
            ;;
        linux:ubuntu*|linux:debian*|linux:raspbian*)
            cmds=(
                "sudo apt update"
                "sudo apt install -y dnsutils traceroute curl iputils-ping netcat-openbsd"
            )
            ;;
        linux:rhel*|linux:centos*|linux:fedora*|linux:rocky*|linux:almalinux*)
            local pm
            pm=$(command -v dnf >/dev/null 2>&1 && echo dnf || echo yum)
            cmds=("sudo $pm install -y bind-utils traceroute curl iputils nmap-ncat")
            ;;
        linux:alpine*)
            cmds=("sudo apk add bind-tools traceroute curl iputils netcat-openbsd")
            ;;
        linux:arch*|linux:manjaro*)
            cmds=("sudo pacman -S --noconfirm bind traceroute curl iputils gnu-netcat")
            ;;
        *)
            printf "${C_RED}无法识别发行版，请手动安装：dig, traceroute, curl, ping, nc${C_RESET}\n"
            return 1
            ;;
    esac

    printf "${C_BOLD}将要执行的命令:${C_RESET}\n"
    for c in "${cmds[@]}"; do
        printf "  ${C_BLUE}\$${C_RESET} %s\n" "$c"
    done

    if [[ $INSTALL_APPLY -eq 1 ]]; then
        printf "\n${C_YELLOW}开始执行...${C_RESET}\n"
        for c in "${cmds[@]}"; do
            printf "${C_BLUE}\$ %s${C_RESET}\n" "$c"
            eval "$c" || { printf "${C_RED}失败，中止${C_RESET}\n"; return 1; }
        done
        printf "${C_GREEN}安装完成。${C_RESET}\n"
    else
        printf "\n${C_GRAY}(dry-run，加 -y 真正执行)${C_RESET}\n"
    fi
}

# ─── 用法 ──────────────────────────────────────────────────────────────
usage() {
    cat <<EOF
用法: $0 [target] [选项]

参数:
  target              可选。域名 / IP / URL，做专项诊断
                      例: api.example.com  /  10.0.0.1  /  https://example.com/health

选项:
  -v, --verbose       显示原始命令输出
  -c, --collect       收集模式：把所有诊断信息 + 附加原始命令输出
                      写到一个文件，便于离线发给别人协助分析
  -o <file>           收集模式下指定输出文件（默认自动命名）
  --install-deps      检测并安装依赖工具（默认 dry-run）
  -y                  与 --install-deps 配合，真正执行安装命令
  -h, --help          显示本帮助

示例:
  $0                              # 全面体检
  $0 -v                           # 详细模式
  $0 github.com                   # 针对 github.com 专项
  $0 https://api.example.com/v1   # 含 HTTP 状态码 / TLS 检查
  $0 -c                           # 收集模式，生成 nettool-<时间>-<主机>.txt
  $0 -c -o ~/nettool.txt          # 收集到指定文件
  $0 -c github.com                # 收集 + 含目标专项
  $0 --install-deps               # 看会装什么
  $0 --install-deps -y            # 真的装
EOF
}

# ─── 参数解析 ──────────────────────────────────────────────────────────
parse_args() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            -h|--help) usage; exit 0 ;;
            -v|--verbose) VERBOSE=1; shift ;;
            -c|--collect) COLLECT=1; shift ;;
            -o)
                if [[ -z "${2:-}" ]]; then
                    printf "${C_RED}-o 需要一个文件路径${C_RESET}\n" >&2; exit 2
                fi
                COLLECT_FILE="$2"; shift 2 ;;
            --install-deps) INSTALL_DEPS=1; shift ;;
            -y) INSTALL_APPLY=1; shift ;;
            -*) printf "${C_RED}未知选项: %s${C_RESET}\n" "$1" >&2; usage; exit 2 ;;
            *)
                if [[ -z "$TARGET" ]]; then
                    TARGET="$1"
                else
                    printf "${C_RED}只支持一个 target，多余的: %s${C_RESET}\n" "$1" >&2; exit 2
                fi
                shift
                ;;
        esac
    done
}

# ─── 主入口 ────────────────────────────────────────────────────────────
main() {
    parse_args "$@"

    if [[ $INSTALL_DEPS -eq 1 ]]; then
        install_deps
        exit $?
    fi

    # 收集模式：重定向 stdout 到文件，强制 verbose，关闭颜色
    if [[ $COLLECT -eq 1 ]]; then
        if [[ -z "$COLLECT_FILE" ]]; then
            local host
            host=$(hostname -s 2>/dev/null || hostname 2>/dev/null || echo unknown)
            COLLECT_FILE="nettool-collect-$(date +%Y%m%d-%H%M%S)-${host}.txt"
        fi
        # 关闭颜色
        C_RED='' C_GREEN='' C_YELLOW='' C_BLUE='' C_GRAY='' C_BOLD='' C_RESET=''
        # 强制 verbose
        VERBOSE=1
        # 保存原始 stdout 到 fd 3，stdout 改写文件
        exec 3>&1
        exec >"$COLLECT_FILE" 2>&1
        printf "[nettool collect] 开始时间: %s\n" "$(date '+%Y-%m-%d %H:%M:%S %z')"
        printf "[nettool collect] 命令行: %s %s\n\n" "$0" "$*"
    fi

    detect_os
    detect_tools

    local now
    now=$(date '+%Y-%m-%d %H:%M:%S')
    printf "${C_BOLD}═══ 网络诊断 (%s) ═══${C_RESET}\n" "$now"
    printf "平台: ${C_BLUE}%s${C_RESET}\n" "$OS"
    local have_list=""
    for t in ping dig curl traceroute nc ifconfig ip scutil networksetup; do
        if have "$t"; then have_list="${have_list}${t} "; fi
    done
    printf "可用工具: ${C_GRAY}%s${C_RESET}\n\n" "${have_list% }"

    check_interface
    check_gateway
    check_gateway_reachable
    check_internet
    check_dns_servers
    check_dns_resolution
    check_https
    check_proxy_env
    check_wifi

    if [[ -n "$TARGET" ]]; then
        check_target "$TARGET"
    fi

    diagnose

    # 收集模式：附加更全原始信息，然后恢复 stdout、提示文件路径
    if [[ $COLLECT -eq 1 ]]; then
        collect_extra
        printf "\n[nettool collect] 结束时间: %s\n" "$(date '+%Y-%m-%d %H:%M:%S %z')"
        # 恢复 stdout，提示用户
        exec >&3 3>&-
        printf "已生成收集文件: %s\n" "$COLLECT_FILE"
        printf "大小: %s\n" "$(wc -c < "$COLLECT_FILE" | tr -d ' ') 字节"
        printf "把这个文件发出来即可协助诊断。\n"
    fi

    # exit code: 0 = 全通, 1 = 有失败, 2 = 仅警告（PROXY / partial 之类）
    if [[ ${#FAILED_LAYERS[@]} -eq 0 ]]; then
        exit 0
    fi
    local layers=" ${FAILED_LAYERS[*]} "
    if [[ "$layers" =~ " NO_IP "|" NO_GATEWAY "|" GATEWAY_DOWN "|" INTERNET_DOWN "|" DNS_FAIL "|" HTTPS_FAIL "|" TARGET_" ]]; then
        exit 1
    fi
    exit 2
}

main "$@"
