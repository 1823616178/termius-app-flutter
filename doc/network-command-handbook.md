# 网络运维命令手册

桌面从左侧导航栏的书本图标进入「命令手册」，窄屏从左侧抽屉底部的同名入口进入。先按用途浏览命令列表，再点进一条命令查看用法。手册随应用打包，可以在连接主机前离线查阅。正文采用中文，示例以 Linux 主机为背景。

## 页面与内容

列表每行显示命令名和一句话用途。详情顶部显示返回列表按钮、命令名及适用环境，下方依次展示基本语法、每个参数的详细说明与用法示例、以及按场景组织的完整示例。每个参数条目都附一行 `$` 前缀的用法示例，可单独复制。

搜索框为全局搜索：输入关键词后按「匹配命令 / 匹配参数 / 匹配示例」分组展示结果，命令名、摘要、参数说明、参数示例、场景示例的标题与解释都参与匹配。点击参数或示例结果会直接打开对应命令的详情，并自动滚动到该条目、短暂高亮；分类筛选与搜索可以叠加使用。从详情返回时保留列表的滚动位置。

| 分类 | 内置命令 | 详情应回答的问题 |
| --- | --- | --- |
| 连接与端口 | `ss`、`netstat`、`nc`、`ssh` | 本机有哪些监听端口？怎样测试端口连通、转发内网服务？ |
| 网络诊断 | `ping`、`traceroute`、`mtr`、`dig`、`curl` | 链路哪里不通？DNS 解析和 HTTP 服务是否正常？ |
| 网络配置 | `netplan`、`ip`、`ufw` | 怎样查看当前配置？怎样验证修改？哪些操作会影响当前 SSH 连接？ |
| 进程排查 | `ps`、`lsof`、`top`、`pkill` | 已知服务 PID 时，怎样查看启动用户和完整命令行？端口被谁占用？ |
| 系统服务 | `systemctl`、`journalctl` | 服务为什么没起来？怎样平滑重载配置并查看日志？ |
| 文件与磁盘 | `df`、`du`、`rsync`、`tar` | 磁盘或 inode 为什么满？怎样在本地和服务器之间同步、打包目录？ |
| SSH 密钥 | `ssh-keygen`、`ssh-copy-id` | 怎样生成密钥对并安装到远端账户，启用免密登录？ |

## 条目格式

在 `app/assets/command_manuals/` 下直接保存 UTF-8 JSON 文件，每条命令一个文件，文件名与命令名一致，例如 `ss.json`。该目录已在 `app/pubspec.yaml` 中声明。应用通过 Flutter 资源清单发现条目，先按分类、再按命令名排序。列表摘要和详情取自同一个文件。

```json
{
  "command": "ss",
  "summary": "查看套接字、网络连接和监听端口。",
  "category": "连接与端口",
  "platform": "安装了 iproute2 的 Linux 主机",
  "syntax": "ss [选项] [过滤条件]",
  "options": [
    {
      "flag": "-l",
      "description": "只列出处于监听状态的套接字，排查服务是否在监听时首选。",
      "example": "ss -ltn"
    }
  ],
  "examples": [
    {
      "title": "查看正在监听的 TCP 端口",
      "code": "ss -lnt",
      "explanation": "在 Local Address:Port 列查看监听地址和端口号。"
    }
  ]
}
```

上例列出所有必填字段。参数条目要求：

- `flag` 写清选项及占位参数，如 `-p 端口`；子命令直接写子命令名。
- `description` 说明行为、默认值、权限要求与副作用，一到两句话。
- `example` 必填，给出可独立复制运行的完整命令，并覆盖该参数的典型用法。
- 场景示例的 `note` 可选，用于说明权限、执行前提或配置变更的影响。例如，涉及 Netplan 应用配置的操作，应就近说明对远程连接的影响。

同一文件内，所有参数示例与场景示例的 `code` 字符串必须互不相同（含 `syntax`），测试按精确文本定位条目与示例。后续新增命令时，复制示例文件，按目标命令改名并填写内容，重新构建后在列表、搜索结果和详情中各检查一次。分类优先复用已有名称。

## 验证新增条目

在 `app/` 目录运行以下命令。测试会打开侧栏入口，逐一核对资源目录中的条目能进入详情、示例能显示、返回后保留列表位置，以及切回终端后仍使用原会话。

```sh
flutter test test/widget_test.dart --plain-name "Command handbook opens bundled manuals and returns to the active terminal"
```

## 条目的核对资料

- 连接与端口的选项及过滤语法见 [ss(8)](https://man7.org/linux/man-pages/man8/ss.8.html) 和 [netstat(8)](https://man7.org/linux/man-pages/man8/netstat.8.html)；`nc` 与 `ssh` 见 [nc(1)](https://man.openbsd.org/nc.1)、[ssh(1)](https://man.openbsd.org/ssh.1)。
- 网络诊断的探测方式与输出字段见 [ping(8)](https://man7.org/linux/man-pages/man8/ping.8.html)、[traceroute(8)](https://man7.org/linux/man-pages/man8/traceroute.8.html)、[mtr(8)](https://man7.org/linux/man-pages/man8/mtr.8.html)、[dig(1)](https://bind9.readthedocs.io/en/latest/manpages.html#dig-1) 和 [curl 手册](https://curl.se/docs/manpage.html)。
- Netplan 的配置生成、试用超时和回滚限制见 [netplan generate](https://netplan.readthedocs.io/en/stable/netplan-generate/) 和 [netplan try](https://netplan.readthedocs.io/en/stable/netplan-try/)；`ip` 见 [ip(8)](https://man7.org/linux/man-pages/man8/ip.8.html)，`ufw` 见 [ufw(8)](https://manpages.ubuntu.com/manpages/noble/man8/ufw.8.html)。
- 进程选择及输出字段见 [ps(1)](https://man7.org/linux/man-pages/man1/ps.1.html)；`lsof`、`top` 与 `pkill` 见 [lsof(8)](https://man7.org/linux/man-pages/man8/lsof.8.html)、[top(1)](https://man7.org/linux/man-pages/man1/top.1.html)、[pgrep(1)](https://man7.org/linux/man-pages/man1/pgrep.1.html)。
- 系统服务与日志的用法见 [systemctl](https://www.freedesktop.org/software/systemd/man/latest/systemctl.html) 和 [journalctl](https://www.freedesktop.org/software/systemd/man/latest/journalctl.html)。
- 磁盘与传输命令见 [df(1)](https://man7.org/linux/man-pages/man1/df.1.html)、[du(1)](https://man7.org/linux/man-pages/man1/du.1.html)、[tar(1)](https://man7.org/linux/man-pages/man1/tar.1.html) 和 [rsync 手册](https://download.samba.org/pub/rsync/rsync.1)。
- SSH 密钥见 [ssh-keygen(1)](https://man.openbsd.org/ssh-keygen.1) 和 [ssh-copy-id(1)](https://man.openbsd.org/ssh-copy-id.1)。
