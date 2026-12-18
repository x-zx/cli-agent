# cli-agent

English | [中文](README.zh-CN.md)

A zero-install command-line agent.

## Quick start

### Run from URL

Linux / macOS:

```bash
curl -fsSL https://raw.githubusercontent.com/x-zx/cli-agent/main/agent.sh | bash -s -- "Check network status"
```

Windows PowerShell:

```powershell
& ([scriptblock]::Create((irm https://raw.githubusercontent.com/x-zx/cli-agent/main/agent.ps1 -UseBasicParsing))) "Check network status"
```

Interactive (multi-turn conversation; `/clear` resets history, `/exit` or Ctrl-D quits):

```bash
curl -fsSL https://raw.githubusercontent.com/x-zx/cli-agent/main/agent.sh | bash
```

```powershell
irm https://raw.githubusercontent.com/x-zx/cli-agent/main/agent.ps1 -UseBasicParsing | iex
```

Windows PowerShell 5.1 TLS error workaround, run once:

```powershell
[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
```

### Local

```bash
chmod +x agent.sh && ./agent.sh "Summarize this project"
```

```powershell
.\agent.ps1 "Summarize this project"
```

The task can also come from `AGENT_PROMPT`, stdin, or an interactive multi-turn prompt that keeps conversation history between turns (`/clear` resets it, `/exit` quits).

## Configuration

| Variable | Default | Notes |
| --- | --- | --- |
| `OPENAI_API_KEY` | unset | API key from the environment; selects `https://api.openai.com/v1` if no base URL |
| `OPENAI_BASE_URL` | OpenAI with key; built-in anonymous endpoint without key | `/chat/completions` is appended if missing |
| `OPENAI_MODEL` | `gpt-4o-mini` with key; built-in anonymous model without key | Model id |
| `AGENT_PROMPT` | unset | Task text when not passed as an argument |
| `AGENT_MAX_STEPS` | `100` | Maximum model turns |
| `AGENT_MAX_OUTPUT` | `30000` | Tool result limit (bytes in Bash, characters in PowerShell) |
| `AGENT_TIMEOUT` | `300` | HTTP timeout in seconds; retries twice on 408, 429, common 5xx and network errors |

No `OPENAI_*` set → built-in anonymous API, no `Authorization`. Key set → OpenAI unless `OPENAI_BASE_URL` overrides. The active endpoint and model are shown in the startup banner; the anonymous fallback is set by labeled constants at the top of each script.

## Tools

`run_command` (Bash or a separate PowerShell process), `read_file`, `write_file`.

Full permission: no sandbox, no confirmation. Commands run in the launch directory with `stdin` closed; `write_file` writes UTF-8 without BOM. Progress and errors go to stderr, the final answer to stdout.

## Anonymous mode and safety

- The anonymous endpoint needs no key but is rate-limited and third-party; prompts and outputs may be logged, and the endpoint or model may change. Set `OPENAI_API_KEY` for real work.
- `curl | bash` and `irm | iex` run remote code. Pin the URL to a commit or tag and review the script first.

