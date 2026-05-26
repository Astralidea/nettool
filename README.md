# nettool

> 一键网络故障诊断脚本，专为"我突然连不上网了"的场景设计。

单文件 Bash 脚本，零依赖（只用系统自带工具），按 OSI 层级逐项检测网络状态，并自动给出"最可能的原因 + 下一步建议"。支持收集所有诊断信息到一个文件，方便发给他人协助分析。

## 特性

- **零依赖**：只用系统自带工具（ping / dig / curl / traceroute / nc / ifconfig 等），没装也会优雅降级跳过对应步骤
- **单文件**：`nettool.sh` 一个文件，`scp` / `curl` / 复制粘贴到任何机器直接跑
- **跨平台**：macOS、Ubuntu/Debian、CentOS/RHEL/Rocky、Alpine、Arch 都支持
- **自动诊断**：跑完不是丢一堆日志给你，而是按层级（物理层 → 网关 → 公网 → DNS → HTTPS）定位最可能的故障原因，并给出具体可执行的建议命令
- **目标专项**：可以针对单个域名/IP/URL 做专门检查，含 DNS / Ping / Traceroute / 端口 / HTTPS 状态码 / TLS 证书
- **收集模式**：一键导出完整诊断信息到一个 txt 文件，方便发给同事 / AI 协助看
- **彩色输出**：✓/✗/⚠/— 一眼看清楚，重定向到管道或文件自动关闭颜色

## 快速开始

```bash
# 下载脚本
curl -O https://raw.githubusercontent.com/Astralidea/nettool/main/nettool.sh
chmod +x nettool.sh

# 直接跑
./nettool.sh
```

或者 git clone 之后直接用：

```bash
git clone git@github.com:Astralidea/nettool.git
cd nettool
./nettool.sh
```

## 用法

```
./nettool.sh [target] [选项]
```

### 参数

| 参数 | 说明 |
|------|------|
| `target` | 可选。域名、IP 或 URL，做专项诊断。例：`api.example.com`、`10.0.0.1`、`https://example.com/health` |

### 选项

| 选项 | 说明 |
|------|------|
| `-v`, `--verbose` | 显示原始命令的执行结果（便于深度排查） |
| `-c`, `--collect` | **收集模式**：把所有诊断信息 + 附加原始命令输出写入一个文件，便于离线协助分析 |
| `-o <file>` | 收集模式下指定输出文件路径（默认自动命名 `nettool-collect-<时间>-<主机>.txt`） |
| `--install-deps` | 检测系统并打印安装依赖工具的命令（默认 dry-run） |
| `-y` | 与 `--install-deps` 配合，真正执行安装命令 |
| `-h`, `--help` | 显示帮助 |

### 示例

```bash
# 全面体检
./nettool.sh

# 详细模式（输出每条原始命令的结果）
./nettool.sh -v

# 针对 github.com 专项检测
./nettool.sh github.com

# 含 HTTP 状态码 / TLS 证书检查
./nettool.sh https://api.example.com/v1

# 收集模式：生成一个诊断信息文件
./nettool.sh -c

# 收集模式 + 指定文件名
./nettool.sh -c -o ~/Desktop/diag.txt

# 收集模式 + 含目标专项
./nettool.sh -c github.com

# 看会装哪些依赖
./nettool.sh --install-deps

# 真的装依赖
./nettool.sh --install-deps -y
```

## 检测项

按 OSI 自下而上 9 项基础体检 + 可选目标专项：

| # | 检测项 | 说明 |
|---|--------|------|
| 1 | 网络接口 | 是否拿到有效 IPv4 地址（排除 127.x 和 169.254.x 自分配地址） |
| 2 | 默认网关 | 路由表里是否有 default 路由 |
| 3 | 网关可达 | `ping` 网关 |
| 4 | 公网连通 | `ping 8.8.8.8 / 1.1.1.1 / 223.5.5.5`（走 IP，绕开 DNS） |
| 5 | DNS 配置 | 当前用的是哪些 DNS 服务器 |
| 6 | DNS 解析 | 解析多个域名，并与公共 DNS 对比（用 `example.com` 探测劫持，避开 CDN 干扰） |
| 7 | HTTPS 请求 | curl 测试 HTTPS 端点状态码 |
| 8 | 代理变量 | 检查 `HTTP_PROXY` / `HTTPS_PROXY` 等环境变量（常见的"莫名其妙连不上"原因） |
| 9 | Wi-Fi 状态 | macOS 下显示 SSID、接口开关状态 |

目标专项（带 `target` 时附加）：

| 步骤 | 命令 | 用途 |
|------|------|------|
| T1 | `dig` | 目标域名能否解析 |
| T2 | `ping` | 目标 IP 是否可达 |
| T3 | `traceroute` | 卡在哪一跳 |
| T4 | `nc -zv` | 目标端口是否可连（URL 模式 80/443） |
| T5 | `curl` | HTTP 状态码、TLS 证书信息（失败或 verbose 时） |

## 诊断结论示例

跑完后的智能结论（按最底层失败定位主因）：

### 公网不通

```
═══ 诊断结论 ═══
  主因: 出口 / ISP 问题
  依据: 网关 3/3 包通过，但 8.8.8.8 与 1.1.1.1 均 0/2
  建议:
    1. 换个网络验证（手机热点 / 4G）排除本机问题
    2. 检查光猫 / 调制解调器指示灯，必要时重启
    3. 拨号上网的话检查拨号状态
    4. 联系 ISP 运营商
```

### DNS 故障

```
═══ 诊断结论 ═══
  主因: DNS 故障
  依据: 公网可达（8.8.8.8 通），但所有测试域名解析失败
  建议:
    1. 临时换 DNS：
       macOS:  sudo networksetup -setdnsservers Wi-Fi 1.1.1.1 8.8.8.8
       Linux:  编辑 /etc/resolv.conf 加 nameserver 1.1.1.1
    2. 刷新 DNS 缓存：
       macOS:  sudo dscacheutil -flushcache && sudo killall -HUP mDNSResponder
    3. 检查 /etc/hosts 是否被异常修改
```

### 仅目标不通

```
═══ 诊断结论 ═══
  基础网络正常，仅目标 api.example.com 有问题

  关于目标 api.example.com:
    • 主机通但端口不通 — 服务未启动或被防火墙拦截
```

## 收集模式 (`-c`) 详解

当你网络有问题但**还需要别人远程帮看**时，用收集模式：

```bash
./nettool.sh -c
# 已生成收集文件: nettool-collect-20260526-170542-mylaptop.txt
# 大小: 61017 字节
# 把这个文件发出来即可协助诊断。
```

这个文件包含的内容：

- **9 项基础检测**的完整输出（含每条命令的原始结果）
- **目标专项**结果（如果指定了 target）
- **诊断结论**
- **附加原始信息**：
  - 系统信息（`uname -a`、`sw_vers` / `/etc/os-release`、`hostname`、`uptime`）
  - 完整网络接口（`ifconfig -a` / `ip addr` + `ip link`）
  - 完整路由表（`netstat -rn` / `ip route`）
  - DNS 配置（`scutil --dns` / `/etc/resolv.conf` / `/etc/hosts`、`scutil --proxy`）
  - 多域名 `dig` 对比（本地 vs `@8.8.8.8`）
  - ARP 邻居表
  - 活动 TCP 连接（前 50 条）
  - 本机监听端口
  - Wi-Fi 详情（macOS）
  - 代理相关环境变量
  - IPv6 简单测试
  - 公网出口 IP（如果 HTTPS 通）
  - 到网关的 MTU 探测（1472/1452/1400/1200）

> **隐私提示**：收集文件包含本机 IP、网关、内部主机名、活动连接等信息。分享前可以快速扫一眼，必要时打码内网相关字段。

## 安装依赖

绝大多数情况下不需要 —— macOS 自带，主流 Linux 发行版也自带或预装。但如果是最小化容器/服务器：

```bash
./nettool.sh --install-deps     # 看会装什么
./nettool.sh --install-deps -y  # 真的装
```

支持的发行版：

| 系统 | 包管理 | 装的包 |
|------|--------|--------|
| macOS | brew (一般不需要) | `bind curl iputils traceroute netcat` |
| Ubuntu/Debian | apt | `dnsutils traceroute curl iputils-ping netcat-openbsd` |
| CentOS/RHEL/Rocky/Fedora | dnf/yum | `bind-utils traceroute curl iputils nmap-ncat` |
| Alpine | apk | `bind-tools traceroute curl iputils netcat-openbsd` |
| Arch/Manjaro | pacman | `bind traceroute curl iputils gnu-netcat` |

> ⚠️ `--install-deps` **需要联网**。如果你正是因为没网才在用本工具，那就用脚本本身（缺工具的步骤会自动跳过），等连上网后再来补依赖。

## 退出码

| 退出码 | 含义 |
|--------|------|
| 0 | 全部检测通过 |
| 1 | 真实故障（NO_IP / NO_GATEWAY / GATEWAY_DOWN / INTERNET_DOWN / DNS_FAIL / HTTPS_FAIL / 目标失败） |
| 2 | 仅警告（如检测到代理变量、DNS 部分域名解析失败、疑似劫持） |

可以在 CI / 巡检脚本里用：

```bash
./nettool.sh github.com || alert "网络异常"
```

## 兼容性

- **macOS**：10.15+（含 Apple Silicon），bash 3.2 默认 shell 即可，无需升级
- **Linux**：bash 4+ 任意发行版
- **WSL**：理论可用（按 WSL 内部的 Linux 发行版处理）

## 常见问题

**Q: 为什么 `1.1.1.1` 不通但 `8.8.8.8` 通？**
A: 部分网络/运营商屏蔽了 Cloudflare 的 1.1.1.1。脚本会用多个公网 IP 试探，任一通就算公网通。

**Q: Wi-Fi SSID 显示不出来？**
A: macOS Sonoma+ 出于隐私限制不再让 `networksetup` 返回 SSID。脚本会回退用 `ipconfig getsummary`，仍拿不到就只说"接口已开启"。

**Q: 跑出来"疑似 DNS 劫持"是真的吗？**
A: 脚本用 `example.com`（单一稳定 IP）做探测以避开 CDN 干扰。如果触发了这条警告，建议手动 `dig @1.1.1.1 example.com` 对比一下确认。

**Q: 收集文件里的输出有 ANSI 颜色码吗？**
A: 没有。收集模式会强制关闭颜色，文件是纯文本。

## License

MIT
