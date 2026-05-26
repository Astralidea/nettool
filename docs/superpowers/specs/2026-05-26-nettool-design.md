# nettool — 网络故障诊断脚本

**日期**: 2026-05-26
**作者**: felix.li
**状态**: 设计已批准，待实现

## 目标

提供一个开箱即用的网络体检脚本，在用户"连不上网"时一键运行，自动按层定位最可能的故障原因并给出可执行的下一步建议。

## 非目标

- 不做持续监控 / 后台守护
- 不做流量分析 / 抓包
- 不主动安装系统包（仅 `--install-deps` 子命令在用户显式同意后才执行）
- 不依赖 Python / Node / Go 等额外运行时

## 关键约束

- **零外部依赖**：仅使用 macOS / 主流 Linux 自带工具。缺失的工具降级为跳过 + 提示，绝不阻塞主流程。
- **离线可用**：脚本本身不联网下载任何东西，因为它的使用场景就是网络不通。
- **单文件**：`nettool.sh` 一个文件，复制到任何机器直接 `./nettool.sh` 即可。

## 用户接口

```
./nettool.sh                       # 默认体检
./nettool.sh <target>              # target 可为域名 / IP / URL，专项检测
./nettool.sh -v                    # verbose，输出原始命令结果
./nettool.sh --install-deps        # 打印将要执行的安装命令（dry-run）
./nettool.sh --install-deps -y     # 实际执行安装
./nettool.sh -h | --help           # 用法
```

target 自动识别：
- 纯 IP → 不做 DNS 解析，直接 ping + 端口探测
- 域名 → DNS 解析 + ping + traceroute
- `http(s)://...` URL → 上面所有 + curl HTTP 状态码 / TLS 证书

## 架构

单文件 bash 脚本，结构如下（自顶向下）：

1. **配置常量段** — 颜色码、超时时间、要 ping 的公网 IP 列表、要解析的测试域名、要对比的公共 DNS 列表
2. **工具探测段** — `command -v` 检查每个工具是否存在，结果存入关联数组 `HAVE[tool]=1`
3. **辅助函数段** — `info() warn() ok() fail() run_v()`（v 模式下额外输出命令本身和结果）
4. **检测函数段** — 每个检测一个函数 `check_xxx`，返回 0/非 0；非 0 时把失败标识 push 到全局数组 `FAILED_LAYERS`
5. **诊断函数段** — `diagnose()` 读 `FAILED_LAYERS`，按层级匹配输出"可能原因 + 建议"
6. **install_deps 函数** — 检测发行版，打印或执行对应安装命令
7. **入口** — 参数解析 → 工具探测 → 跑检测 → 诊断

## 检测项

| 编号 | 名称 | 实现 | 失败 → 加入层级标签 |
|---|---|---|---|
| 1 | 网卡 / IP | `ifconfig`（mac）或 `ip -4 addr` | `NO_IP` |
| 2 | 默认网关 | `netstat -rn -f inet` 或 `ip route` 取 default | `NO_GATEWAY` |
| 3 | 网关可达 | `ping -c 3 -W 2 <gw>` | `GATEWAY_DOWN` |
| 4 | 公网连通 (IP) | `ping -c 2 -W 2` 对 `8.8.8.8` 和 `1.1.1.1`，任一通即 ok | `INTERNET_DOWN` |
| 5 | DNS 配置 | mac: `scutil --dns` 抓 nameserver / Linux: `cat /etc/resolv.conf` | `NO_DNS_SERVER` |
| 6 | DNS 解析 | `dig +short +time=3 +tries=1` 解析 `www.baidu.com` `www.google.com` `github.com`；同时分别通过 `@8.8.8.8` `@1.1.1.1` 解析对比 | `DNS_FAIL` / `DNS_HIJACK_SUSPECT`（结果差异大时） |
| 7 | HTTP/HTTPS | `curl -sS -o /dev/null -w '%{http_code} %{time_total}'` 命中 `https://www.baidu.com` / `https://www.google.com` / `https://github.com` | `HTTPS_FAIL` |
| 8 | 代理环境变量 | 检查 `HTTP_PROXY` `HTTPS_PROXY` `ALL_PROXY` `NO_PROXY`（大小写均查） | `PROXY_SET`（仅警告，不算失败，但纳入诊断） |
| 9 | Wi-Fi 状态 (mac) | `wdutil info`（sudo 时可用，否则 `networksetup -getairportnetwork en0`） | `WIFI_DOWN` |
| 10 | 目标专项（带 target 时） | 见下表 | 多种 |

目标专项检测：

| 步骤 | 命令 | 关键判定 |
|---|---|---|
| 解析 | `dig +short <target>` | 拿到 A 记录 |
| ping | `ping -c 3 <target>` | 包丢失率、RTT |
| traceroute | `traceroute -m 15 -w 2 <target>` | 在哪跳卡住 |
| 端口 | `nc -zv -w 3 <host> <port>`（URL 时取 80/443，否则跳过） | 端口可达 |
| HTTPS | `curl -sSv -o /dev/null --max-time 10 <url> 2>&1` | TLS 证书、HTTP 状态 |

## 诊断决策树

按 `FAILED_LAYERS` 的最低层判定主结论：

```
NO_IP            → "没拿到 IP — DHCP 失败或物理连接异常"
                   建议：检查网线/Wi-Fi、重新插拔、重启网络接口

NO_GATEWAY       → "没有默认路由"
                   建议：sudo route add default <gw> / DHCP 续约

GATEWAY_DOWN     → "本地网络问题，路由器不可达"
                   建议：重启路由器、检查 Wi-Fi 信号

INTERNET_DOWN    → "出口 / ISP 问题（网关通但公网 IP 不通）"
                   建议：换个网络验证（手机热点）、联系运营商

DNS_FAIL         → "DNS 故障（公网通但域名解析挂了）"
                   建议：临时换 1.1.1.1 / 8.8.8.8、刷新 DNS 缓存
                        mac: sudo dscacheutil -flushcache; sudo killall -HUP mDNSResponder
                        linux: sudo systemctl restart systemd-resolved / nscd

DNS_HIJACK_SUSPECT → "本地 DNS 与公共 DNS 解析结果差异大，疑被劫持"
                     建议：抓 dig 对比输出、换 DNS、检查 hosts 文件

HTTPS_FAIL & 其它都通 → "应用层 / TLS / 代理问题"
                       建议：检查 HTTP_PROXY、系统时间（证书校验）、是否被防火墙 SNI 阻断

PROXY_SET        → 始终在诊断结尾提一句"检测到代理变量 XX=...，确认是预期的"

目标专项失败但基础全通 → 按目标的失败步骤给针对性建议
                       (如：dig 不出 → 域名问题；ping 不通但 dig 出 → 路由黑洞；
                        端口不通但 ping 通 → 服务挂了/防火墙；HTTPS 报证书 → 时间/证书链)
```

诊断输出格式：

```
═══ 诊断结论 ═══
  主因 (最可能): <一句话>
  原因细节: <为什么这么判断，依据哪几项检测>
  建议:
    1. <命令或动作>
    2. ...
  附加提示: <比如 PROXY_SET 这类>
```

## 输出样式

```
═══ 网络诊断 (2026-05-26 14:32:01) ═══
平台: macOS 14.5    工具: ifconfig dig curl ping nc traceroute scutil ✓

[1/9] 网络接口      ✓  en0  192.168.1.42/24
[2/9] 默认网关      ✓  192.168.1.1
[3/9] 网关可达      ✓  3/3 包, 平均 2.1ms
[4/9] 公网连通      ✗  8.8.8.8 0/2, 1.1.1.1 0/2
[5/9] DNS 服务器    ✓  192.168.1.1
[6/9] DNS 解析      —  跳过（公网不通）
[7/9] HTTPS         —  跳过
[8/9] 代理变量      ✓  无
[9/9] Wi-Fi         ✓  SSID=Office-5G, RSSI=-58dBm

═══ 诊断结论 ═══
  主因: 出口 / ISP 问题
  依据: 网关 3/3 包通过，但 8.8.8.8 与 1.1.1.1 均 0/2
  建议:
    1. 换个网络验证（手机热点）排除本机问题
    2. 检查光猫指示灯 / 拨号状态
    3. 联系运营商
```

颜色：✓ 绿、✗ 红、⚠ 黄、— 灰、标题加粗。非 TTY 时（`! -t 1`）自动关闭颜色码。

verbose 模式：每个 `[n/N]` 后追加打印实际执行的命令和原始 stdout（缩进 4 格）。

## install-deps 子命令

```bash
检测系统：先看 /etc/os-release，再 fallback uname

  macOS                    → 全部工具系统自带，提示无需安装
  Debian/Ubuntu (apt)      → sudo apt update; sudo apt install -y dnsutils traceroute curl iputils-ping netcat-openbsd
  RHEL/CentOS/Fedora (dnf/yum) → sudo dnf install -y bind-utils traceroute curl iputils nmap-ncat
  Alpine (apk)             → sudo apk add bind-tools traceroute curl iputils netcat-openbsd
  Arch (pacman)            → sudo pacman -S --noconfirm bind traceroute curl iputils gnu-netcat
  其它                      → 打印"无法识别发行版，请手动安装：dig, traceroute, curl, ping, nc"
```

默认 dry-run，仅打印命令；加 `-y` 才 `eval` 执行。

## 错误处理

- 任何检测命令失败不退出脚本，仅记入 `FAILED_LAYERS`
- 所有外部命令都加超时（`ping -W`、`dig +time +tries`、`curl --max-time`、`traceroute -w`）防止挂死
- `set -u` 开启避免拼写错误，**不开** `set -e`（因为我们要继续跑下去）
- 收到 SIGINT (Ctrl+C) 时直接退出，不留临时文件（其实也没临时文件）

## 测试策略

由于是 bash 脚本且严重依赖系统状态，做轻量 smoke 测试：

1. `./nettool.sh` 正常网络下跑完 → 所有项 ✓，诊断结论"网络正常"
2. `./nettool.sh nonexistent.example.invalid` → DNS 解析失败专项检测
3. `./nettool.sh https://www.baidu.com` → HTTP 状态码 200
4. `./nettool.sh --install-deps` → dry-run 输出符合当前平台
5. `./nettool.sh -h` → 帮助文本
6. `./nettool.sh -v` → 看到原始命令输出
7. **断网模拟**：关闭 Wi-Fi 跑 → 期望"NO_IP" 或 "GATEWAY_DOWN" 路径
8. **DNS 故障模拟**：`sudo networksetup -setdnsservers Wi-Fi 192.0.2.1`（无效 DNS）跑 → 期望 `DNS_FAIL`

测试 1-6 在实现完成后人工跑一遍。7、8 可选（需要破坏本机网络，谨慎）。

## 实现顺序

1. 骨架：参数解析、help、颜色函数、tool 探测
2. 检测函数 1-5（接口 / 网关 / 网关 ping / 公网 ping / DNS 服务器）
3. 检测函数 6-9（DNS 解析 / HTTPS / 代理 / Wi-Fi）
4. 目标专项
5. 诊断决策
6. install-deps
7. 跑 smoke 测试
