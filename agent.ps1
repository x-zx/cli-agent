# cli-agent (agent.ps1) - a zero-install, full-permission command-line agent for PowerShell.
#
# OpenAI-compatible Chat Completions API. With no OPENAI_* variables it uses
# a built-in anonymous fallback (no API key).
#
# Usage:
#   .\agent.ps1 "your task"
#   irm <url> -UseBasicParsing | iex
#   $env:AGENT_PROMPT = "your task"; irm <url> -UseBasicParsing | iex
#
# Environment:
#   OPENAI_API_KEY    API key. With no OPENAI_BASE_URL this selects api.openai.com.
#   OPENAI_BASE_URL   OpenAI-compatible base URL (the /chat/completions suffix is added).
#   OPENAI_MODEL      Model id.
#   AGENT_PROMPT      Task text when no task is passed as an argument.
#   AGENT_MAX_STEPS   Maximum model turns (default 100).
#   AGENT_MAX_OUTPUT  Maximum characters of a tool result (default 30000).
#   AGENT_TIMEOUT     HTTP timeout in seconds (default 300).
#
# Compatible with Windows PowerShell 5.1 and PowerShell 7+. Requires no modules.

# Accept a task from PowerShell pipeline input ("task" | .\agent.ps1) without
# touching $input at script scope, which blocks -File runs when stdin is open.
[CmdletBinding(PositionalBinding=$false)]
param(
  [Parameter(ValueFromPipeline=$true)][AllowNull()][AllowEmptyString()][string]$InputObject,
  [Parameter(Position=0, ValueFromRemainingArguments=$true)][string[]]$PromptArgs
)

& {
  $ProgressPreference = 'SilentlyContinue'
  try { $PSNativeCommandUseErrorActionPreference = $false } catch {}
  try { [Console]::OutputEncoding = New-Object System.Text.UTF8Encoding($false) } catch {}
  try { $OutputEncoding = New-Object System.Text.UTF8Encoding($false) } catch {}
  try {
    [Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
  } catch {}

  $script:ErrRedirected = $false
  try { $script:ErrRedirected = [Console]::IsErrorRedirected } catch {}

  # Built-in anonymous fallback. Change these two values if the provider changes.
  $script:AnonBase = 'https://api.kilo.ai/api/gateway'
  $script:AnonModel = 'kilo-auto/free'

  # -------------------------------------------------------------------------
  # Output helpers (progress/errors -> stderr or host, final answer -> stdout)
  # -------------------------------------------------------------------------

  function Write-Dim([string]$Text) {
    if ($script:ErrRedirected) { [Console]::Error.WriteLine($Text) }
    else { Write-Host $Text -ForegroundColor DarkGray }
  }

  function Write-Banner([string]$Model) {
    $cwd = (Get-Location).Path
    $tail = "  model=$Model  cwd=$cwd"
    if ($script:ErrRedirected) { [Console]::Error.WriteLine("cli-agent$tail"); return }
    if ($PSVersionTable.PSVersion.Major -ge 7) {
      Write-Host ("`e[1mcli-agent`e[0m$tail")
    } else {
      Write-Host 'cli-agent' -NoNewline -ForegroundColor White
      Write-Host $tail
    }
  }

  function Write-ToolLine([string]$Text) {
    if ($script:ErrRedirected) { [Console]::Error.WriteLine($Text) }
    else { Write-Host $Text -ForegroundColor Cyan }
  }

  function Write-Err([string]$Text) {
    $line = 'cli-agent: ' + $Text
    if ($script:ErrRedirected) { [Console]::Error.WriteLine($line) }
    else { Write-Host $line -ForegroundColor Red }
  }

  function Show-Usage {
    $text = @'
cli-agent (agent.ps1) - zero-install command-line agent (full tool permission)

Usage:
  .\agent.ps1 "task"
  irm <url> -UseBasicParsing | iex                   # interactive multi-turn session
  $env:AGENT_PROMPT = "task"; irm <url> -UseBasicParsing | iex
  "task" | .\agent.ps1

Options:
  -h, --help    Show this help.

Environment:
  OPENAI_API_KEY    API key. With no OPENAI_BASE_URL this selects api.openai.com.
  OPENAI_BASE_URL   OpenAI-compatible base URL, e.g. https://api.openai.com/v1
  OPENAI_MODEL      Model id. Default: gpt-4o-mini with a key, the built-in anonymous model otherwise.
  AGENT_PROMPT      Task text when no task is passed as an argument.
  AGENT_MAX_STEPS   Maximum model turns (default 100).
  AGENT_MAX_OUTPUT  Maximum characters of a tool result (default 30000).
  AGENT_TIMEOUT     HTTP timeout in seconds (default 300).

Defaults without configuration:
  A built-in anonymous API is used when no OPENAI_* variables are set.
  No API key; rate-limited; prompts may be logged by upstreams.
  The active endpoint and model are shown in the startup banner.

Tools: run_command (PowerShell), read_file, write_file. All run without
confirmation in the current working directory. Progress goes to stderr; the
final answer goes to stdout. Interactive mode keeps conversation history across
turns; /clear resets it, /exit (or Ctrl-D) quits.
'@
    [Console]::Out.WriteLine($text)
  }

  # -------------------------------------------------------------------------
  # Small utilities
  # -------------------------------------------------------------------------

  function Get-IntEnv([string]$Name, [int]$Default) {
    $value = 0
    $raw = [Environment]::GetEnvironmentVariable($Name)
    if (-not [string]::IsNullOrWhiteSpace($raw)) {
      if ([int]::TryParse($raw.Trim(), [ref]$value) -and $value -gt 0) { return $value }
    }
    return $Default
  }

  function Short-Line([string]$Text, [int]$Max = 180) {
    if ($null -eq $Text) { return '' }
    $s = ($Text -replace '[\r\n\t]+', ' ').Trim()
    if ($s.Length -gt $Max) { return $s.Substring(0, $Max) + '...' }
    return $s
  }

  function Convert-FromJsonSafe([string]$Text) {
    if ([string]::IsNullOrWhiteSpace($Text)) { return $null }
    try { return ($Text | ConvertFrom-Json -ErrorAction Stop) } catch { return $null }
  }

  function Test-ArgExists($Obj, [string]$Name) {
    if ($null -eq $Obj) { return $false }
    return ($null -ne $Obj.PSObject.Properties[$Name])
  }

  function Get-ArgValue($Obj, [string]$Name) {
    if ($null -eq $Obj) { return $null }
    $prop = $Obj.PSObject.Properties[$Name]
    if ($null -eq $prop) { return $null }
    return $prop.Value
  }

  function Resolve-AgentPath([string]$Path) {
    if ($Path -eq '~') { return $HOME }
    if ($Path.StartsWith('~/') -or $Path.StartsWith('~\')) { return (Join-Path $HOME $Path.Substring(2)) }
    return $ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Path)
  }

  function Get-ErrorResponseBytes($Response) {
    if ($null -eq $Response) { return $null }
    try {
      if ($Response.PSObject.Properties['Content'] -and $null -ne $Response.Content) {
        $task = $Response.Content.ReadAsByteArrayAsync()
        if ($null -ne $task) { return ,($task.GetAwaiter().GetResult()) }
      }
    } catch {}
    try {
      $stream = $Response.GetResponseStream()
      if ($null -ne $stream) {
        $mem = New-Object System.IO.MemoryStream
        $stream.CopyTo($mem)
        return ,($mem.ToArray())
      }
    } catch {}
    return $null
  }

  function Get-ApiErrorText($Data, [string]$Raw) {
    $msg = ''
    if ($null -ne $Data) {
      if ($Data.PSObject.Properties['error'] -and $null -ne $Data.error) {
        if ($Data.error -is [string]) { $msg = $Data.error }
        elseif ($Data.error.PSObject.Properties['message'] -and $null -ne $Data.error.message) { $msg = [string]$Data.error.message }
        else { $msg = [string]$Data.error }
      }
      if ([string]::IsNullOrEmpty($msg) -and $Data.PSObject.Properties['message'] -and $null -ne $Data.message) { $msg = [string]$Data.message }
      if ([string]::IsNullOrEmpty($msg) -and $Data.PSObject.Properties['detail'] -and $null -ne $Data.detail) { $msg = [string]$Data.detail }
    }
    if ([string]::IsNullOrEmpty($msg)) { $msg = Short-Line $Raw 500 }
    return $msg
  }

  # -------------------------------------------------------------------------
  # HTTP
  # -------------------------------------------------------------------------

  function Send-Chat([string]$Json) {
    $headers = @{ Accept = 'application/json' }
    if (-not [string]::IsNullOrEmpty($script:ApiKey)) {
      $headers['Authorization'] = 'Bearer ' + $script:ApiKey
    }
    $body = [System.Text.Encoding]::UTF8.GetBytes($Json)
    $attempt = 0
    while ($true) {
      $status = 0
      $text = ''
      $transport = ''
      $outFile = Join-Path $script:Tmp ("response-{0}.bin" -f $attempt)
      try {
        $resp = Invoke-WebRequest -Uri $script:Url -Method Post -Headers $headers `
          -ContentType 'application/json' -Body $body -OutFile $outFile -PassThru `
          -UseBasicParsing -TimeoutSec $script:Timeout -ErrorAction Stop
        $status = [int]$resp.StatusCode
        $bytes = [System.IO.File]::ReadAllBytes($outFile)
        $text = [System.Text.Encoding]::UTF8.GetString($bytes)
        return [pscustomobject]@{ Ok = $true; Status = $status; Text = $text; Transport = '' }
      } catch {
        $record = $_
        $ex = $record.Exception
        $details = ''
        try {
          if ($null -ne $record.ErrorDetails -and -not [string]::IsNullOrEmpty($record.ErrorDetails.Message)) {
            $details = [string]$record.ErrorDetails.Message
          }
        } catch {}
        $respObj = $null
        try { $respObj = $ex.Response } catch {}
        if ($null -ne $respObj) {
          try { $status = [int]$respObj.StatusCode } catch {}
          $bytes = Get-ErrorResponseBytes $respObj
          if ($null -ne $bytes -and $bytes.Length -gt 0) {
            $text = [System.Text.Encoding]::UTF8.GetString($bytes)
          }
        }
        if ([string]::IsNullOrEmpty($text) -and -not [string]::IsNullOrEmpty($details)) { $text = $details.Trim() }
        if ([string]::IsNullOrEmpty($text)) { $transport = $ex.Message }
        $retryable = ($status -eq 0 -or $status -eq 408 -or $status -eq 429 -or $status -ge 500)
        if ($retryable -and $attempt -lt 2) {
          $attempt++
          $delay = [int][Math]::Pow(2, $attempt)
          Write-Dim ("[retry {0}/2: HTTP {1}, waiting {2}s]" -f $attempt, $status, $delay)
          Start-Sleep -Seconds $delay
          continue
        }
        return [pscustomobject]@{ Ok = $false; Status = $status; Text = $text; Transport = $transport }
      }
    }
  }

  # -------------------------------------------------------------------------
  # Tools
  # -------------------------------------------------------------------------

  function Invoke-ShellCommand([string]$Command) {
    $shell = $null
    try { $shell = (Get-Process -Id $PID).Path } catch {}
    if ([string]::IsNullOrEmpty($shell)) {
      if ($PSVersionTable.PSEdition -eq 'Core') { $shell = 'pwsh' } else { $shell = 'powershell.exe' }
    }
    $toolScript = Join-Path $script:Tmp 'command.ps1'
    $prelude = 'try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch {}' + "`n" +
               'try { $OutputEncoding = [System.Text.Encoding]::UTF8 } catch {}' + "`n"
    $exeArgs = @('-NoProfile', '-NonInteractive')
    if ($env:OS -eq 'Windows_NT') { $exeArgs += @('-ExecutionPolicy', 'Bypass') }
    $exeArgs += @('-File', $toolScript)

    $raw = ''
    $code = 1
    try {
      [System.IO.File]::WriteAllText($toolScript, $prelude + $Command, (New-Object System.Text.UTF8Encoding($true)))
      $raw = [string]($null | & $shell @exeArgs 2>&1 | Out-String)
      if ($null -ne $LASTEXITCODE) { $code = [int]$LASTEXITCODE } else { $code = 0 }
    } catch {
      $raw = 'Error: ' + $_.Exception.Message
      $code = 1
    }

    $raw = $raw.TrimEnd("`r", "`n")
    $total = $raw.Length
    $body = $raw
    if ($total -gt $script:MaxOutput) {
      $body = $raw.Substring(0, $script:MaxOutput) + "`n[truncated: showed $($script:MaxOutput) of $total chars]"
    }
    $text = $body
    if ($text.Length -gt 0) { $text += "`n" }
    $text += "[exit code: $code]"
    return [pscustomobject]@{ Text = $text; Summary = ("exit $code") }
  }

  function Invoke-Tool {
    param([string]$Name, $ArgObj, [string]$ArgError, [string]$ArgText)

    if (-not [string]::IsNullOrEmpty($ArgError)) {
      Write-ToolLine ("[{0}] {1}" -f $Name, (Short-Line $ArgText 180))
      Write-Dim '  -> error: invalid arguments'
      return ('Error: ' + $ArgError)
    }

    switch ($Name) {
      'run_command' {
        $cmd = Get-ArgValue $ArgObj 'command'
        if (-not ($cmd -is [string]) -or [string]::IsNullOrWhiteSpace($cmd)) {
          Write-ToolLine '[run_command]'
          Write-Dim '  -> error: missing command'
          return "Error: missing required argument 'command'"
        }
        Write-ToolLine ('[run_command] ' + (Short-Line $cmd 180))
        $r = Invoke-ShellCommand $cmd
        Write-Dim ('  -> ' + $r.Summary)
        return $r.Text
      }

      'read_file' {
        $path = Get-ArgValue $ArgObj 'path'
        if (-not ($path -is [string]) -or [string]::IsNullOrWhiteSpace($path)) {
          Write-ToolLine '[read_file]'
          Write-Dim '  -> error: missing path'
          return "Error: missing required argument 'path'"
        }
        Write-ToolLine ('[read_file] ' + (Short-Line $path 180))
        try { $full = Resolve-AgentPath $path } catch {
          Write-Dim '  -> error: invalid path'
          return ('Error: invalid path: ' + $path)
        }
        if ([System.IO.Directory]::Exists($full)) {
          Write-Dim '  -> error: is a directory'
          return ("Error: $path is a directory (use run_command to list it)")
        }
        if (-not [System.IO.File]::Exists($full)) {
          Write-Dim '  -> error: file not found'
          return ('Error: file not found: ' + $path)
        }
        try { $text = [System.IO.File]::ReadAllText($full) } catch {
          Write-Dim '  -> error: read failed'
          return ("Error: cannot read {0}: {1}" -f $path, $_.Exception.Message)
        }
        $size = 0
        try { $size = (New-Object System.IO.FileInfo($full)).Length } catch {}
        $total = $text.Length
        if ($total -gt $script:MaxOutput) {
          $text = $text.Substring(0, $script:MaxOutput) + "`n[truncated: showed $($script:MaxOutput) of $total chars]"
        }
        Write-Dim ("  -> {0} bytes" -f $size)
        return $text
      }

      'write_file' {
        $path = Get-ArgValue $ArgObj 'path'
        if (-not ($path -is [string]) -or [string]::IsNullOrWhiteSpace($path)) {
          Write-ToolLine '[write_file]'
          Write-Dim '  -> error: missing path'
          return "Error: missing required argument 'path'"
        }
        Write-ToolLine ('[write_file] ' + (Short-Line $path 180))
        $content = Get-ArgValue $ArgObj 'content'
        if (-not (Test-ArgExists $ArgObj 'content') -or $null -eq $content) {
          Write-Dim '  -> error: missing content'
          return "Error: missing required argument 'content'"
        }
        if ($content -is [string]) { $contentText = $content }
        else { $contentText = ($content | ConvertTo-Json -Depth 20 -Compress) }
        try { $full = Resolve-AgentPath $path } catch {
          Write-Dim '  -> error: invalid path'
          return ('Error: invalid path: ' + $path)
        }
        try {
          $dir = [System.IO.Path]::GetDirectoryName($full)
          if (-not [string]::IsNullOrEmpty($dir) -and -not [System.IO.Directory]::Exists($dir)) {
            [void][System.IO.Directory]::CreateDirectory($dir)
          }
          $enc = New-Object System.Text.UTF8Encoding($false)
          [System.IO.File]::WriteAllText($full, $contentText, $enc)
          $bytes = (New-Object System.IO.FileInfo($full)).Length
        } catch {
          Write-Dim '  -> error: write failed'
          return ("Error: cannot write {0}: {1}" -f $path, $_.Exception.Message)
        }
        Write-Dim ("  -> wrote {0} bytes" -f $bytes)
        return ("Wrote {0} bytes to {1}" -f $bytes, $path)
      }

      default {
        Write-ToolLine ("[{0}]" -f $Name)
        Write-Dim '  -> error: unknown tool'
        return ("Error: unknown tool: {0}" -f $Name)
      }
    }
  }

  # -------------------------------------------------------------------------
  # Agent loop
  # -------------------------------------------------------------------------

  function Invoke-Agent {
    param([string[]]$PromptArgs = @(), $PipelineInput = $null)

    $first = ''
    if ($PromptArgs -and $PromptArgs.Count -gt 0) { $first = [string]$PromptArgs[0] }
    if ($first -eq '-h' -or $first -eq '--help' -or $first -eq '/?' -or $first -eq '-?') {
      Show-Usage
      return
    }

    $interactive = $false
    $prompt = ''
    if ($PromptArgs -and $PromptArgs.Count -gt 0) {
      $prompt = ($PromptArgs -join ' ')
    } elseif (-not [string]::IsNullOrEmpty($env:AGENT_PROMPT)) {
      $prompt = [string]$env:AGENT_PROMPT
    } elseif (-not [string]::IsNullOrEmpty($PipelineInput)) {
      $prompt = [string]$PipelineInput
    } elseif ([Console]::IsInputRedirected) {
      $prompt = [Console]::In.ReadToEnd()
    } else {
      # No task supplied and a console is available: run a multi-turn session.
      $interactive = $true
    }
    if (-not $interactive -and [string]::IsNullOrWhiteSpace($prompt)) {
      Write-Err 'empty task (usage: .\agent.ps1 "your task")'
      return
    }

    $key = ([string]$env:OPENAI_API_KEY).Trim()
    $base = ([string]$env:OPENAI_BASE_URL).Trim()
    $model = ([string]$env:OPENAI_MODEL).Trim()
    if ([string]::IsNullOrEmpty($base)) {
      if (-not [string]::IsNullOrEmpty($key)) { $base = 'https://api.openai.com/v1' } else { $base = $script:AnonBase }
    }
    $base = $base.TrimEnd('/')
    if ([string]::IsNullOrEmpty($model)) {
      if ($base -eq $script:AnonBase) { $model = $script:AnonModel } else { $model = 'gpt-4o-mini' }
    }
    $url = $base
    if (-not $url.EndsWith('/chat/completions')) { $url = "$url/chat/completions" }

    $script:ApiKey = $key
    $script:Url = $url
    $script:Model = $model
    $script:Timeout = Get-IntEnv 'AGENT_TIMEOUT' 300
    $script:MaxOutput = Get-IntEnv 'AGENT_MAX_OUTPUT' 30000
    $script:MaxSteps = Get-IntEnv 'AGENT_MAX_STEPS' 100

    $osDesc = "$($PSVersionTable.PSEdition) $($PSVersionTable.PSVersion) on $([Environment]::OSVersion.VersionString)"
    $sys = @"
You are a capable command-line coding agent running in PowerShell ($osDesc). Working directory: $((Get-Location).Path)

You have full permission to run commands and read or write files. Use the tools to complete the user's task end to end:
- Act, do not just describe. Inspect the workspace, make the changes, and verify the result.
- run_command executes PowerShell, not Bash. Use PowerShell syntax, cmdlets, and operators (for example Get-ChildItem, Get-Content, Select-String, New-Item).
- Prefer run_command for exploration, builds, tests, git, and shell work; use read_file and write_file for file contents.
- Paths are relative to the working directory unless absolute.
- run_command is non-interactive. Avoid commands that wait for input; pass flags that make them non-interactive.
- If something fails, read the error and adapt. Never claim success without checking.
- Avoid destructive or irreversible actions unless the user asked for them.
- When done, reply with a concise summary of what you did and how you verified it. Reply in the user's language.
"@

    $script:Tools = @(
      [ordered]@{
        type = 'function'
        function = [ordered]@{
          name = 'run_command'
          description = 'Run a PowerShell command in the current working directory. Returns combined stdout and stderr plus the exit code. Non-interactive.'
          parameters = [ordered]@{
            type = 'object'
            properties = [ordered]@{
              command = [ordered]@{ type = 'string'; description = 'The PowerShell command to execute.' }
            }
            required = @('command')
          }
        }
      },
      [ordered]@{
        type = 'function'
        function = [ordered]@{
          name = 'read_file'
          description = 'Read a text file and return its contents. Large files are truncated.'
          parameters = [ordered]@{
            type = 'object'
            properties = [ordered]@{
              path = [ordered]@{ type = 'string'; description = 'File path, relative to the working directory or absolute.' }
            }
            required = @('path')
          }
        }
      },
      [ordered]@{
        type = 'function'
        function = [ordered]@{
          name = 'write_file'
          description = 'Create or overwrite a file with the given content, creating parent directories if needed.'
          parameters = [ordered]@{
            type = 'object'
            properties = [ordered]@{
              path = [ordered]@{ type = 'string'; description = 'File path, relative to the working directory or absolute.' }
              content = [ordered]@{ type = 'string'; description = 'Complete file content to write.' }
            }
            required = @('path', 'content')
          }
        }
      }
    )

    $script:SystemPrompt = $sys
    $script:Messages = New-Object System.Collections.ArrayList
    [void]$script:Messages.Add([ordered]@{ role = 'system'; content = $script:SystemPrompt })

    function Invoke-Turn {
      param([string]$TurnPrompt)

      [void]$script:Messages.Add([ordered]@{ role = 'user'; content = $TurnPrompt })

      $step = 0
      while ($step -lt $script:MaxSteps) {
        $step++

        $request = [ordered]@{
          model = $script:Model
          messages = $script:Messages
          tools = $script:Tools
          tool_choice = 'auto'
        }
        $json = $request | ConvertTo-Json -Depth 20 -Compress

        $res = Send-Chat $json
        $status = [int]$res.Status
        if (-not $res.Ok) {
          if ($status -eq 0) {
            Write-Err ('request failed: ' + $res.Transport)
          } else {
            $errData = Convert-FromJsonSafe ([string]$res.Text)
            Write-Err ("API error (HTTP {0}): {1}" -f $status, (Get-ApiErrorText $errData ([string]$res.Text)))
          }
          return $false
        }

        $data = Convert-FromJsonSafe ([string]$res.Text)
        if ($null -eq $data) {
          Write-Err ("API returned invalid JSON (HTTP {0}): {1}" -f $status, (Short-Line ([string]$res.Text) 300))
          return $false
        }
        $choice = $null
        if ($data.PSObject.Properties['choices'] -and $null -ne $data.choices) {
          $choices = @($data.choices)
          if ($choices.Count -gt 0) { $choice = $choices[0] }
        }
        if ($null -eq $choice -or $null -eq $choice.message) {
          Write-Err ("API error (HTTP {0}): {1}" -f $status, (Get-ApiErrorText $data ([string]$res.Text)))
          return $false
        }

        $msgObj = $choice.message
        $content = ''
        if ($msgObj.PSObject.Properties['content'] -and $null -ne $msgObj.content) { $content = [string]$msgObj.content }
        $toolCalls = @()
        if ($msgObj.PSObject.Properties['tool_calls'] -and $null -ne $msgObj.tool_calls) { $toolCalls = @($msgObj.tool_calls) }

        if ($toolCalls.Count -eq 0) {
          if ([string]::IsNullOrEmpty($content)) {
            $finish = ''
            if ($choice.PSObject.Properties['finish_reason'] -and $null -ne $choice.finish_reason) { $finish = [string]$choice.finish_reason }
            $suffix = ''
            if (-not [string]::IsNullOrEmpty($finish)) { $suffix = " (finish_reason: $finish)" }
            Write-Err ("model returned no content and no tool calls" + $suffix)
            return $false
          }
          # Keep the final answer in the transcript for the next interactive turn.
          [void]$script:Messages.Add([ordered]@{ role = 'assistant'; content = $content })
          [Console]::Out.Write($content)
          if (-not $content.EndsWith("`n")) { [Console]::Out.Write("`n") }
          return $true
        }

        if (-not [string]::IsNullOrEmpty($content)) { Write-Dim $content }

        $assistantCalls = @()
        $parsedCalls = @()
        $idx = 0
        foreach ($tc in $toolCalls) {
          $id = ''
          if ($null -ne $tc -and $tc.PSObject.Properties['id'] -and $null -ne $tc.id) { $id = [string]$tc.id }
          if ([string]::IsNullOrEmpty($id)) { $id = "call_${step}_$idx" }
          $name = ''
          $argText = '{}'
          $fn = $null
          if ($null -ne $tc -and $tc.PSObject.Properties['function'] -and $null -ne $tc.function) { $fn = $tc.function }
          if ($null -ne $fn) {
            if ($fn.PSObject.Properties['name'] -and $null -ne $fn.name) { $name = [string]$fn.name }
            if ($fn.PSObject.Properties['arguments'] -and $null -ne $fn.arguments) {
              if ($fn.arguments -is [string]) { $argText = $fn.arguments }
              else { $argText = ($fn.arguments | ConvertTo-Json -Depth 20 -Compress) }
            }
          }
          if ([string]::IsNullOrEmpty($argText)) { $argText = '{}' }
          $assistantCalls += [ordered]@{
            id = $id
            type = 'function'
            function = [ordered]@{ name = $name; arguments = $argText }
          }
          $parsedCalls += [pscustomobject]@{ Id = $id; Name = $name; Args = $argText }
          $idx++
        }

        $assistantMsg = [ordered]@{ role = 'assistant'; content = $null; tool_calls = $assistantCalls }
        if (-not [string]::IsNullOrEmpty($content)) { $assistantMsg['content'] = $content }
        [void]$script:Messages.Add($assistantMsg)

        foreach ($call in $parsedCalls) {
          $argObj = $null
          $argError = ''
          try {
            $argObj = $call.Args | ConvertFrom-Json -ErrorAction Stop
            if ($null -eq $argObj -or $argObj -isnot [System.Management.Automation.PSCustomObject]) {
              $argError = 'arguments must be a JSON object'
            }
          } catch {
            $argError = 'tool arguments are not valid JSON: ' + $call.Args
          }
          $result = [string](Invoke-Tool -Name $call.Name -ArgObj $argObj -ArgError $argError -ArgText $call.Args)
          [void]$script:Messages.Add([ordered]@{ role = 'tool'; tool_call_id = $call.Id; content = $result })
        }
      }

      Write-Err "step limit reached ($($script:MaxSteps)) without a final answer"
      return $false
    }

    $script:Tmp = Join-Path ([System.IO.Path]::GetTempPath()) ('agent-' + [Guid]::NewGuid().ToString('N'))
    try {
      [void](New-Item -ItemType Directory -Path $script:Tmp -Force)

      Write-Banner $script:Model

      if ($interactive) {
        Write-Dim 'Interactive mode: /clear resets history, /exit or Ctrl-D quits.'
        while ($true) {
          try { [Console]::Error.Write('> ') } catch {}
          $line = $null
          $readFailed = $false
          try { $line = [Console]::ReadLine() } catch { $readFailed = $true }
          if ($readFailed) {
            try { $line = [string](Read-Host '>') } catch { break }
          }
          if ($null -eq $line) { break }
          $trimmed = $line.Trim()
          if ([string]::IsNullOrEmpty($trimmed)) { continue }
          if ($trimmed -eq 'exit' -or $trimmed -eq 'quit' -or $trimmed -eq '/exit' -or $trimmed -eq '/quit' -or $trimmed -eq ':q' -or $trimmed -eq '/q') { break }
          if ($trimmed -eq '/clear' -or $trimmed -eq '/new' -or $trimmed -eq '/reset') {
            $script:Messages.Clear()
            [void]$script:Messages.Add([ordered]@{ role = 'system'; content = $script:SystemPrompt })
            Write-Dim '[history cleared]'
            continue
          }
          [void](Invoke-Turn -TurnPrompt $line)
        }
      } else {
        [void](Invoke-Turn -TurnPrompt $prompt)
      }
    } finally {
      if (-not [string]::IsNullOrEmpty($script:Tmp) -and [System.IO.Directory]::Exists($script:Tmp)) {
        Remove-Item -LiteralPath $script:Tmp -Recurse -Force -ErrorAction SilentlyContinue
      }
    }
  }

  Invoke-Agent -PromptArgs $PromptArgs -PipelineInput $InputObject
}
