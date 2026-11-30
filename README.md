# BBR3-Pro-Max 🚀

[![License](https://img.shields.io/github/license/DaBoWin/bbr3-pro-max?color=blue)](LICENSE)
[![Platform](https://img.shields.io/badge/platform-Debian%20%7C%20Ubuntu-orange)](https://github.com/DaBoWin/bbr3-pro-max)

**BBR3-Pro-Max** 是一个极简且智能的 Linux TCP 加速工具。它能自动分析当前系统网络瓶颈，并一键升级至支持 **BBRv3** 的 XanMod 内核，旨在为你的服务器提供更低的延迟和更高的吞吐量。

---

## ✨ 功能亮点

- **📊 状态洞察**：启动即显示当前内核、TCP 算法、BBR 版本及队列调度算法（Qdisc）。
- **🧠 智能适配**：自动识别 CPU 指令集（x86-64-v1/v2/v3），安装最适合硬件的内核版本。
- **🛡️ 安全守护**：自动检测 OpenVZ/LXC 虚拟化环境，避免在不支持更换内核的环境下盲目安装。
- **🚀 性能调优**：预设 `fq_pie` 与 `ECN` 等优化参数，配合 BBRv3 压榨网络性能。
- **🧹 优雅配置**：采用独立配置文件管理，支持一键卸载或手动还原。

---

## 🚀 快速安装

在终端输入以下命令（需要 **root** 权限）：

```bash
wget -qO bbr3.sh https://raw.githubusercontent.com/DaBoWin/bbr3-pro-max/main/main.sh && chmod +x bbr3.sh && ./bbr3.sh
```

重启之后，如果你想确认 BBR3 是否真的跑起来了，可以输入：

```bash
modinfo tcp_bbr | grep version
```
如果输出 version: 3，那么恭喜你，你的 BBR3-Pro-Max 已经正式起飞了！🚀

---

## Mihomo 多协议节点安装器

`install-mihomo-vless.sh` 提供 VLESS Reality、TUIC 和 Snell v5 节点，支持交互菜单和命令行管理。以下兼容范围仅适用于这个节点安装脚本，BBR 内核安装脚本的支持范围不变。

| 系统 | 服务管理 | CPU 架构 | Snell v5 实现 |
| --- | --- | --- | --- |
| Debian / Ubuntu | systemd | x86_64、ARM64、ARMv7（armhf） | 官方独立 snell-server |
| Alpine Linux | OpenRC | x86_64、aarch64、armv7 | mihomo 原生 Snell 入站 |

Alpine 使用同一个 mihomo 进程提供三种协议，无需安装 glibc 兼容层或独立 Snell 服务。Alpine 的 `armhf` 属于 ARMv6，不在本脚本支持范围内。系统需要正常运行相应服务管理器，最小化 Docker 镜像不等同于完整的 systemd / OpenRC 系统。

### 运行

已拉取仓库时，用 root 执行：

```bash
bash install-mihomo-vless.sh
```

Alpine 最小系统通常没有 Bash，需要先安装：

```sh
apk add --no-cache bash curl
bash install-mihomo-vless.sh
```

不带参数进入菜单；直接安装或查看节点链接：

```bash
bash install-mihomo-vless.sh install
bash install-mihomo-vless.sh info
```

自定义端口、SNI 和回落目标：

```bash
PORT=23456 TUIC_PORT=23457 SNELL_PORT=23458 \
SNI=www.apple.com DEST=www.apple.com:443 \
bash install-mihomo-vless.sh install
```

未指定的端口会自动选择。需要放行 VLESS 的 TCP 端口、TUIC 的 UDP 端口和 Snell 的 TCP 端口；Snell 的 UDP 转发通过 TCP 隧道传输。

### 输出与管理

- 安装按六个步骤显示进度，收起软件包和服务管理器的正常输出，失败时展示错误原因。
- 安装完成直接输出 **VLESS URI、TUIC URI、Snell Surge 配置行**；检测到公网 IPv6 时同时输出 VLESS IPv6 URI。
- `info` 查看完整节点链接；`status` 只显示服务和监听端口；`diagnose` 查看配置、证书、监听和近期异常日志。
- 交互终端自动使用颜色，重定向输出时不含 ANSI 颜色码；设置 `NO_COLOR=1` 可禁用颜色。
- TUIC 使用自签证书，生成的客户端配置已开启跳过证书验证。

```bash
bash install-mihomo-vless.sh status
bash install-mihomo-vless.sh diagnose
bash install-mihomo-vless.sh restart
bash install-mihomo-vless.sh add-user alice
bash install-mihomo-vless.sh del-user alice
bash install-mihomo-vless.sh list-user
bash install-mihomo-vless.sh uninstall
```

节点信息保存在 `/etc/mihomo/node-info`，客户端配置保存在 `/etc/mihomo/clients/`。Alpine 的服务日志为 `/var/log/mihomo/mihomo.log`，Debian / Ubuntu 可用 `journalctl -u mihomo` 查看日志。

本地回归检查（模拟平台和系统命令，不安装服务）：

```bash
bash -n install-mihomo-vless.sh
python3 -m unittest discover -s tests -p 'test_*.py' -v
```
