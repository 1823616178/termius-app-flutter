# 网络运维命令手册

桌面从左侧导航栏的书本图标进入「命令手册」，窄屏从左侧抽屉底部的同名入口进入。先按用途浏览命令列表，再点进一条命令查看用法。手册随应用打包，可以在连接主机前离线查阅。正文采用中文，示例以 Linux 主机为背景。

## 页面与内容

列表每行显示命令名和一句话用途。详情顶部显示返回列表按钮、命令名及适用环境，下方依次展示基本语法、常用参数和按场景组织的示例。从详情返回时保留列表的滚动位置。

| 分类 | 首批命令 | 详情应回答的问题 |
| --- | --- | --- |
| 连接与端口 | `ss`、`netstat` | 本机有哪些监听端口？输出中的本地地址和端口怎么读？ |
| 网络配置 | `netplan` | 怎样查看当前配置？怎样验证修改？哪些操作会影响当前 SSH 连接？ |
| 进程排查 | `ps` | 已知服务 PID 时，怎样查看进程的启动用户和完整命令行？ |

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
    { "flag": "-l", "description": "仅显示监听套接字。" }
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

上例列出所有必填字段。每条至少提供一个可以独立理解的场景示例。`options` 可为空数组。示例可增加 `note` 字段，用于说明权限、执行前提或配置变更的影响。例如，涉及 Netplan 应用配置的操作，应就近说明对远程连接的影响。详情按需显示该提示。

后续新增命令时，复制示例文件，按目标命令改名并填写内容，重新构建后在列表和详情中各检查一次。分类优先复用已有名称。

## 验证新增条目

在 `app/` 目录运行以下命令。测试会打开侧栏入口，逐一核对资源目录中的条目能进入详情、示例能显示、返回后保留列表位置，以及切回终端后仍使用原会话。

```sh
flutter test test/widget_test.dart --plain-name "Command handbook opens bundled manuals and returns to the active terminal"
```

## 首批条目的核对资料

- 连接与端口的选项及过滤语法见 [ss(8)](https://man7.org/linux/man-pages/man8/ss.8.html) 和 [netstat(8)](https://man7.org/linux/man-pages/man8/netstat.8.html)。
- Netplan 的配置生成、试用超时和回滚限制见 [netplan generate](https://netplan.readthedocs.io/en/stable/netplan-generate/) 和 [netplan try](https://netplan.readthedocs.io/en/stable/netplan-try/)。
- 进程选择及输出字段见 [ps(1)](https://man7.org/linux/man-pages/man1/ps.1.html)。
