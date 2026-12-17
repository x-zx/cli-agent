# cli-agent

[English](README.md) | 中文

零安装命令行 Agent。

## 快速开始

### 从 URL 运行

Linux / macOS：

```bash
curl -fsSL https://raw.githubusercontent.com/x-zx/cli-agent/main/agent.sh | bash -s -- "检查网络情况"
```

Windows PowerShell：

```powershell
& ([scriptblock]::Create((irm https://raw.githubusercontent.com/x-zx/cli-agent/main/agent.ps1 -UseBasicParsing))) "检查网络情况"
```

交互式（运行后询问任务）：

```bash
curl -fsSL https://raw.githubusercontent.com/x-zx/cli-agent/main/agent.sh | bash
```

```powershell
irm https://raw.githubusercontent.com/x-zx/cli-agent/main/agent.ps1 -UseBasicParsing | iex
```

旧版 Windows PowerShell 5.1 报 TLS 错误时先执行一次：

```powershell
[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
```

### 本地运行

```bash
chmod +x agent.sh && ./agent.sh "总结这个项目"
```

```powershell
.\agent.ps1 "总结这个项目"
```

任务也可通过 `AGENT_PROMPT`、标准输入传入，或省略参数后交互输入。

## 配置

| 变量 | 默认值 | 说明 |
| --- | --- | --- |
| `OPENAI_API_KEY` | 未设置 | API Key 来自环境变量；未设置 Base URL 时使用 `https://api.openai.com/v1` |
| `OPENAI_BASE_URL` | 有 Key：OpenAI；无 Key：内置匿名端点 | 缺少 `/chat/completions` 时自动追加 |
| `OPENAI_MODEL` | 有 Key：`gpt-4o-mini`；无 Key：内置匿名模型 | 模型 ID |
| `AGENT_PROMPT` | 未设置 | 未通过参数传入任务时使用 |
| `AGENT_MAX_STEPS` | `50` | 最大模型轮次 |
| `AGENT_MAX_OUTPUT` | `30000` | 单个工具结果上限（Bash 按字节，PowerShell 按字符） |
| `AGENT_TIMEOUT` | `300` | HTTP 超时秒数；408、429、常见 5xx 与网络错误自动重试 2 次 |

未设置任何 `OPENAI_*` → 内置匿名 API，不带 `Authorization`；设置 Key → 使用 OpenAI，除非 `OPENAI_BASE_URL` 覆盖。启动横幅会打印实际端点与模型；匿名后备配置位于各脚本顶部的带注释常量中。

## 工具

`run_command`（Bash 或独立 PowerShell 进程）、`read_file`、`write_file`。

full 权限：无沙箱、无确认。命令在启动目录执行且 `stdin` 已关闭；`write_file` 写入 UTF-8 无 BOM。进度与错误写 stderr，最终回答写 stdout。

## 匿名模式与安全

- 匿名端点无需 Key，但有限流且由第三方运营；prompt 与输出可能被记录，端点或模型可能变化。正式使用请配置 `OPENAI_API_KEY`。
- `curl | bash` 与 `irm | iex` 会执行远程代码，请固定 URL 到 commit 或 tag 并在执行前审查脚本。

## 限制

每次运行只处理一个任务，非流式，仅文本文件；工具命令不设超时（Ctrl-C 可中断）。已在 macOS Bash 3.2（BWK awk、mawk）和 PowerShell 7.7.1 上验证；Windows PowerShell 5.1 未在 Windows 实机运行。
