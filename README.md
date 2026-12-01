# AJ SOCKS5

在使用 systemd 的 Debian 或 Ubuntu IPv4 服务器上安装 Xray SOCKS5，使用用户名和随机密码认证。安装完成后，输入 `aj` 打开中文菜单。

## 一键安装

在服务器终端运行下面这一行。需要 Bash、curl、可用的软件源和访问 GitHub 的网络。普通用户需要 sudo 权限，root 可直接运行。

```sh
(f=$(mktemp) || exit 1; trap 'rm -f "$f"' EXIT; curl -fsSL --retry 2 https://raw.githubusercontent.com/iiidcc/aj-socks5/main/AJ.sh -o "$f" && bash "$f" --auto)
```

首次运行会创建一个随机端口的节点，并显示连接链接和二维码。重复运行会检查已有 AJ 节点，保留原端口和密码。若要在首次安装时进入菜单、选择地区和节点数，去掉命令末尾的 `--auto`。

脚本会将菜单保存为 `/usr/local/lib/aj-socks5/AJ.sh`。临时下载文件在命令结束时删除，之后可在任何目录操作。

## 管理节点

| 操作 | 命令或菜单 |
| --- | --- |
| 打开中文菜单 | `aj` 或 `AJ` |
| 安装或检查已有节点 | 菜单 1，或 `aj --auto` |
| 重装并生成新端口和密码 | 菜单 2，随后使用新链接 |
| 查看现有连接链接和二维码 | 菜单 3，直接回车退出 |
| 删除单个节点 | 菜单 3 → 1「删除节点」→ 输入端口 → 输入 `y` 确认 |
| 卸载 | 菜单 4，或 `aj --uninstall` |

快捷命令位于 `/usr/local/bin`。若机器上已有同名的其他命令，安装器会保留它，并提示菜单的完整路径。连接链接和二维码包含代理密码。

删除单个节点时，运行中的 Xray 会短暂重启，其余节点继续使用原来的端口和密码。删除最后一个节点会停止 Xray 并关闭其开机自启，保留 `aj` 菜单；以后运行 `aj --auto` 即可创建新节点。

## 服务与网络

- 新建节点默认使用 IPv4 的 20000–65000 范围内的空闲端口。创建后会在服务器本机检查每个端口是否返回 SOCKS5 密码认证响应。若本机检查通过但外网连不上，请核对云服务商的入站规则与节点端口。
- 安装器沿用 systemd 为 Xray 指定的运行账号，自动配置 `/usr/local/etc/xray/access.log` 和 `error.log` 的权限。排查启动错误可运行 `journalctl -u xray.service -n 30 --no-pager`。
- 默认保留机器的 IPv6、拥塞控制和时区。需要沿用旧版的系统调优时，可显式添加 `--tune-system`。UFW 不会被重置，卸载时仅清理带有本工具标记的规则。
- 卸载清理 AJ 管理的节点、日志和快捷命令；其他程序使用的系统软件包，以及旧版未标记归属的防火墙规则会保留。

## 发布到自己的 GitHub 仓库

如需发布自己的版本，将 `AJ.sh`、`README.md` 和 `.gitattributes` 放在仓库根目录。把上方安装命令中的 `iiidcc/aj-socks5` 和 `main` 换成自己仓库的所有者、名称和分支。

本项目基于 [TikTok-AJ/socket5-out-xray](https://github.com/TikTok-AJ/socket5-out-xray) 修改。首次安装 Xray 核心时，脚本会下载并核对固定版本的 [XTLS 官方安装器](https://github.com/XTLS/Xray-install/blob/9d3ad49a3294d4c1d042f1fb6a16360b4d1befd1/install-release.sh)。
