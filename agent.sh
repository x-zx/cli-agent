#!/usr/bin/env bash
# cli-agent (agent.sh) - a zero-install, full-permission command-line agent.
#
# OpenAI-compatible Chat Completions API. With no OPENAI_* variables it uses
# a built-in anonymous fallback (no API key).
#
# Usage:
#   bash agent.sh "your task"
#   curl -fsSL <url> | bash -s -- "your task"
#
# Environment:
#   OPENAI_API_KEY    API key. With no OPENAI_BASE_URL this selects api.openai.com.
#   OPENAI_BASE_URL   OpenAI-compatible base URL (the /chat/completions suffix is added).
#   OPENAI_MODEL      Model id.
#   AGENT_PROMPT      Task text when no task is passed as an argument.
#   AGENT_MAX_STEPS   Maximum model turns (default 100).
#   AGENT_MAX_OUTPUT  Maximum bytes of a tool result (default 30000).
#   AGENT_TIMEOUT     HTTP timeout in seconds (default 300).
#
# Requires only bash (3.2+), curl, awk and core utilities. No install step.

set -u

# ---------------------------------------------------------------------------
# Small helpers
# ---------------------------------------------------------------------------

if [ -t 2 ]; then
  BOLD=$'\033[1m'; DIM=$'\033[2m'; CYAN=$'\033[36m'; RED=$'\033[31m'; RESET=$'\033[0m'
else
  BOLD=''; DIM=''; CYAN=''; RED=''; RESET=''
fi

err() { printf '%s%s%s\n' "$RED" "cli-agent: $*" "$RESET" >&2; }
die() { err "$*"; exit 1; }

usage() {
  cat <<'EOF'
cli-agent (agent.sh) - zero-install command-line agent (full tool permission)

Usage:
  bash agent.sh [options] "task"
  curl -fsSL <url> | bash -s -- "task"
  printf 'task' | bash agent.sh
  bash agent.sh                       # interactive multi-turn session

Options:
  -h, --help    Show this help.

Environment:
  OPENAI_API_KEY    API key. With no OPENAI_BASE_URL this selects api.openai.com.
  OPENAI_BASE_URL   OpenAI-compatible base URL, e.g. https://api.openai.com/v1
  OPENAI_MODEL      Model id. Default: gpt-4o-mini with a key, the built-in anonymous model otherwise.
  AGENT_PROMPT      Task text when no task is passed as an argument.
  AGENT_MAX_STEPS   Maximum model turns (default 100).
  AGENT_MAX_OUTPUT  Maximum bytes of a tool result (default 30000).
  AGENT_TIMEOUT     HTTP timeout in seconds (default 300).

Defaults without configuration:
  A built-in anonymous API is used when no OPENAI_* variables are set.
  No API key; rate-limited; prompts may be logged by upstreams.
  The active endpoint and model are shown in the startup banner.

Tools: run_command, read_file, write_file. All run without confirmation in the
current working directory. Progress goes to stderr; the final answer to stdout.
Interactive mode keeps conversation history across turns; /clear resets it,
/exit (or Ctrl-D) quits.
EOF
}

if [ "${1:-}" = "-h" ] || [ "${1:-}" = "--help" ]; then
  usage
  exit 0
fi

command -v curl >/dev/null 2>&1 || die "curl is required"
command -v awk  >/dev/null 2>&1 || die "awk is required"

TMP=$(mktemp -d "${TMPDIR:-/tmp}/agent.XXXXXX") || die "cannot create a temporary directory"
trap 'rm -rf "$TMP"' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# ---------------------------------------------------------------------------
# Embedded JSON engine (pure POSIX awk)
#
#   MODE=quote  stdin text -> one JSON string (newlines separated, final
#               newline not preserved, which is irrelevant for prompts/args)
#   MODE=parse  stdin JSON -> lines "path<TAB>type<TAB>raw-or-count"
#   MODE=get    stdin dump, JP=path -> decoded scalar on stdout
#
# Strings keep their exact JSON literal in the dump, so arbitrary content
# (quotes, backslashes, control characters, any Unicode) stays intact.
# ---------------------------------------------------------------------------

cat > "$TMP/json.awk" <<'AWK'
function utf8(cp) {
  if (cp == 0) return ""
  if (cp < 0) cp = 65533
  if (cp < 128) return sprintf("%c", cp)
  if (cp < 2048) return sprintf("%c%c", 192 + int(cp / 64), 128 + cp % 64)
  if (cp < 65536) return sprintf("%c%c%c", 224 + int(cp / 4096), 128 + int(cp / 64) % 64, 128 + cp % 64)
  if (cp > 1114111) cp = 65533
  return sprintf("%c%c%c%c", 240 + int(cp / 262144), 128 + int(cp / 4096) % 64, 128 + int(cp / 64) % 64, 128 + cp % 64)
}

function hex4(h,   i, c, v) {
  v = 0
  if (length(h) != 4) return -1
  for (i = 1; i <= 4; i++) {
    c = tolower(substr(h, i, 1))
    if (c >= "0" && c <= "9") v = v * 16 + (index("0123456789", c) - 1)
    else if (c >= "a" && c <= "f") v = v * 16 + (index("abcdef", c) - 1 + 10)
    else return -1
  }
  return v
}

function esc(s,   i, c, n, o, out) {
  out = ""
  n = length(s)
  for (i = 1; i <= n; i++) {
    c = substr(s, i, 1)
    if (c == "\"") out = out "\\\""
    else if (c == "\\") out = out "\\\\"
    else if (c == "\t") out = out "\\t"
    else if (c == "\r") out = out "\\r"
    else if (c == "\n") out = out "\\n"
    else {
      o = ORD[c]
      if (o != "" && o < 32) out = out sprintf("\\u%04x", o)
      else out = out c
    }
  }
  return out
}

function skip(   c) {
  while (P <= L) {
    c = substr(S, P, 1)
    if (c == " " || c == "\t" || c == "\n" || c == "\r") P++
    else break
  }
}

function parse_string(   out, c, e, cp, lo) {
  P++
  out = ""
  while (P <= L) {
    c = substr(S, P, 1)
    if (c == "\"") { P++; return out }
    if (c != "\\") { out = out c; P++; continue }
    P++
    e = substr(S, P, 1)
    if (e == "\"") { out = out "\""; P++ }
    else if (e == "\\") { out = out "\\"; P++ }
    else if (e == "/") { out = out "/"; P++ }
    else if (e == "b") { out = out sprintf("%c", 8); P++ }
    else if (e == "f") { out = out sprintf("%c", 12); P++ }
    else if (e == "n") { out = out "\n"; P++ }
    else if (e == "r") { out = out "\r"; P++ }
    else if (e == "t") { out = out "\t"; P++ }
    else if (e == "u") {
      cp = hex4(substr(S, P + 1, 4))
      P += 5
      if (cp >= 55296 && cp <= 56319 && substr(S, P, 2) == "\\u") {
        lo = hex4(substr(S, P + 2, 4))
        if (lo >= 56320 && lo <= 57343) {
          cp = 65536 + (cp - 55296) * 1024 + (lo - 56320)
          P += 6
        }
      }
      if (cp < 0 || (cp >= 55296 && cp <= 57343)) cp = 65533
      out = out utf8(cp)
    }
    else { ERR = "bad escape at " P; P++; return out }
  }
  ERR = "unterminated string"
  return out
}

function parse_number(path,   rest, n) {
  rest = substr(S, P)
  if (match(rest, /^-?[0-9]+(\.[0-9]+)?([eE][+-]?[0-9]+)?/)) {
    n = RLENGTH
    T[path] = "n"
    RAW[path] = substr(S, P, n)
    P += n
  } else { ERR = "bad number at " P; P++ }
}

function parse_value(path,   c, start) {
  skip()
  c = substr(S, P, 1)
  if (c == "{") parse_object(path)
  else if (c == "[") parse_array(path)
  else if (c == "\"") {
    start = P
    parse_string()
    T[path] = "s"
    RAW[path] = substr(S, start, P - start)
  }
  else if (substr(S, P, 4) == "true")  { T[path] = "b"; RAW[path] = "true";  P += 4 }
  else if (substr(S, P, 5) == "false") { T[path] = "b"; RAW[path] = "false"; P += 5 }
  else if (substr(S, P, 4) == "null")  { T[path] = "z"; RAW[path] = "null";  P += 4 }
  else if (c == "-" || (c >= "0" && c <= "9")) parse_number(path)
  else { ERR = "unexpected character at " P }
}

function parse_object(path,   key, c) {
  P++
  T[path] = "o"
  skip()
  if (substr(S, P, 1) == "}") { P++; N[path] = 0; RAW[path] = 0; return }
  while (P <= L) {
    skip()
    if (substr(S, P, 1) != "\"") { ERR = "expected key at " P; return }
    key = parse_string()
    skip()
    if (substr(S, P, 1) != ":") { ERR = "expected colon at " P; return }
    P++
    parse_value(path "." key)
    if (ERR != "") return
    N[path]++
    skip()
    c = substr(S, P, 1)
    if (c == ",") { P++; continue }
    if (c == "}") { P++; RAW[path] = N[path]; return }
    ERR = "expected , or } at " P
    return
  }
  ERR = "unterminated object"
}

function parse_array(path,   i, c) {
  P++
  T[path] = "a"
  i = 0
  skip()
  if (substr(S, P, 1) == "]") { P++; N[path] = 0; RAW[path] = 0; return }
  while (P <= L) {
    parse_value(path "." i)
    i++
    if (ERR != "") return
    skip()
    c = substr(S, P, 1)
    if (c == ",") { P++; continue }
    if (c == "]") { P++; N[path] = i; RAW[path] = i; return }
    ERR = "expected , or ] at " P
    return
  }
  ERR = "unterminated array"
}

BEGIN {
  for (i = 1; i < 32; i++) ORD[sprintf("%c", i)] = i
  MODE = ENVIRON["MODE"]
  if (MODE == "") MODE = "parse"
  if (MODE == "quote") printf "\""
}

MODE == "quote" {
  if (NR > 1) printf "\\n"
  printf "%s", esc($0)
  next
}

MODE == "parse" {
  S = S $0 "\n"
  next
}

MODE == "get" {
  JP = ENVIRON["JP"]
  if (!FOUND && index($0, JP "\t") == 1) {
    rest = substr($0, length(JP) + 2)
    t = index(rest, "\t")
    if (t > 0) {
      GTYPE = substr(rest, 1, t - 1)
      GRAW = substr(rest, t + 1)
      FOUND = 1
    }
  }
  next
}

END {
  if (MODE == "quote") {
    printf "\""
    exit 0
  }
  if (MODE == "parse") {
    P = 1
    L = length(S)
    ERR = ""
    parse_value("$")
    if (ERR != "") exit 2
    for (p in T) print p "\t" T[p] "\t" RAW[p]
    exit 0
  }
  if (MODE == "get") {
    if (!FOUND || GTYPE == "z" || GTYPE == "o" || GTYPE == "a") exit 1
    if (GTYPE == "s") {
      S = GRAW
      P = 1
      L = length(S)
      ERR = ""
      v = parse_string()
      if (ERR != "") exit 1
      printf "%s", v
    } else {
      printf "%s", GRAW
    }
    exit 0
  }
}
AWK

json_quote() { printf '%s' "$1" | MODE=quote LC_ALL=C awk -f "$TMP/json.awk"; }
json_quote_file() { MODE=quote LC_ALL=C awk -f "$TMP/json.awk" < "$1"; }

run_parse() { MODE=parse LC_ALL=C awk -f "$TMP/json.awk" < "$1" > "$2" 2>/dev/null; }
get_field() { JP="$2" LC_ALL=C MODE=get awk -f "$TMP/json.awk" < "$1" > "$3" 2>/dev/null; }

# Print a file exactly, keeping trailing newlines (command substitution strips them).
slurp() { local s; s=$(cat "$1" 2>/dev/null; printf x); printf '%s' "${s%x}"; }

fullpath() {
  case "$1" in
    "~")   printf '%s' "$HOME" ;;
    "~/"*) printf '%s/%s' "$HOME" "${1#"~/"}" ;;
    /*)    printf '%s' "$1" ;;
    *)     printf './%s' "$1" ;;
  esac
}

short() {
  local s
  s=$(printf '%s' "$1" | tr '\n\r\t' '   ')
  if [ "${#s}" -gt 180 ]; then s="${s:0:180}..."; fi
  printf '%s' "$s"
}

# ---------------------------------------------------------------------------
# Configuration
# ---------------------------------------------------------------------------

KEY="${OPENAI_API_KEY:-}"
BASE="${OPENAI_BASE_URL:-}"
MODEL="${OPENAI_MODEL:-}"
# Built-in anonymous fallback. Change these two values if the provider changes.
ANON_BASE="https://api.kilo.ai/api/gateway"
ANON_MODEL="kilo-auto/free"

if [ -z "$BASE" ]; then
  if [ -n "$KEY" ]; then BASE="https://api.openai.com/v1"; else BASE="$ANON_BASE"; fi
fi
while [ "${BASE%/}" != "$BASE" ]; do BASE="${BASE%/}"; done
if [ -z "$MODEL" ]; then
  if [ "$BASE" = "$ANON_BASE" ]; then MODEL="$ANON_MODEL"; else MODEL="gpt-4o-mini"; fi
fi
case "$BASE" in
  */chat/completions) URL="$BASE" ;;
  *)                  URL="$BASE/chat/completions" ;;
esac

MAX_STEPS="${AGENT_MAX_STEPS:-100}"
case "$MAX_STEPS" in ''|*[!0-9]*|0) MAX_STEPS=100 ;; esac
MAX_OUTPUT="${AGENT_MAX_OUTPUT:-30000}"
case "$MAX_OUTPUT" in ''|*[!0-9]*|0) MAX_OUTPUT=30000 ;; esac
TIMEOUT="${AGENT_TIMEOUT:-300}"
case "$TIMEOUT" in ''|*[!0-9]*|0) TIMEOUT=300 ;; esac

# Task: argument(s) > AGENT_PROMPT > stdin > terminal prompt (incl. /dev/tty).
# With no task supplied and a terminal available, run an interactive multi-turn
# session; the transcript in $MSGS accumulates across turns.
prompt=""
interactive=0
input_kind=""
src="${BASH_SOURCE[0]:-}"
if [ $# -gt 0 ]; then
  prompt="$*"
elif [ -n "${AGENT_PROMPT:-}" ]; then
  prompt="$AGENT_PROMPT"
elif [ -t 0 ]; then
  interactive=1
  input_kind="stdin"
elif [ -n "$src" ]; then
  prompt=$(cat)
elif (exec </dev/tty) 2>/dev/null; then
  interactive=1
  input_kind="tty"
else
  die "no task given (pass it as an argument or set AGENT_PROMPT)"
fi

if [ "$interactive" -eq 0 ]; then
  case "$prompt" in
    *[![:space:]]*) ;;
    *) die "empty task (usage: bash agent.sh \"your task\")" ;;
  esac
fi

# Read one line for interactive mode (prompt into $prompt). Non-zero on EOF.
read_interactive() {
  if [ "$input_kind" = "tty" ]; then
    IFS= read -r prompt < /dev/tty
  else
    IFS= read -r prompt
  fi
}

# ---------------------------------------------------------------------------
# Session files
# ---------------------------------------------------------------------------

MSGS="$TMP/messages.jsonl"
SYSMSG="$TMP/system.jsonl"
TOOLS="$TMP/tools.json"
REQ="$TMP/request.json"
RESP="$TMP/response.json"
DUMP="$TMP/dump.tsv"
AUTH="$TMP/curl.auth"
RESULT="$TMP/result"
: > "$MSGS"

cat > "$TOOLS" <<'JSON'
[{"type":"function","function":{"name":"run_command","description":"Run a Bash command in the current working directory. Returns combined stdout and stderr plus the exit code. Non-interactive: stdin is /dev/null.","parameters":{"type":"object","properties":{"command":{"type":"string","description":"The Bash command to execute."}},"required":["command"]}}},{"type":"function","function":{"name":"read_file","description":"Read a text file and return its contents. Large files are truncated.","parameters":{"type":"object","properties":{"path":{"type":"string","description":"File path, relative to the working directory or absolute."}},"required":["path"]}}},{"type":"function","function":{"name":"write_file","description":"Create or overwrite a file with the given content, creating parent directories if needed.","parameters":{"type":"object","properties":{"path":{"type":"string","description":"File path, relative to the working directory or absolute."},"content":{"type":"string","description":"Complete file content to write."}},"required":["path","content"]}}}]
JSON

# Keep the API key out of the process list.
: > "$AUTH"
chmod 600 "$AUTH" 2>/dev/null || true
if [ -n "$KEY" ]; then
  k=${KEY//\\/\\\\}
  k=${k//\"/\\\"}
  printf 'header = "Authorization: Bearer %s"\n' "$k" > "$AUTH"
fi

OS_DESC=$(uname -srm 2>/dev/null || printf 'Unix')
SYS="You are a capable command-line coding agent running in a Bash shell on ${OS_DESC}. Working directory: ${PWD}.

You have full permission to run commands and read or write files. Use the tools to complete the user's task end to end:
- Act, do not just describe. Inspect the workspace, make the changes, and verify the result.
- Prefer run_command for exploration, builds, tests, git, and shell work; use read_file and write_file for file contents.
- Paths are relative to the working directory unless absolute.
- run_command is non-interactive (stdin is /dev/null). Avoid commands that wait for input; pass flags that make them non-interactive.
- If something fails, read the error and adapt. Never claim success without checking.
- Avoid destructive or irreversible actions unless the user asked for them.
- When done, reply with a concise summary of what you did and how you verified it. Reply in the user's language."

{
  printf '{"role":"system","content":'
  json_quote "$SYS"
  printf '}\n'
} > "$SYSMSG"
cat "$SYSMSG" > "$MSGS"

printf '%scli-agent%s  model=%s  cwd=%s\n' "$BOLD" "$RESET" "$MODEL" "$PWD" >&2
if [ "$interactive" -eq 1 ]; then
  printf '%sInteractive mode: /clear resets history, /exit or Ctrl-D quits.%s\n' "$DIM" "$RESET" >&2
fi

# ---------------------------------------------------------------------------
# Tools
# ---------------------------------------------------------------------------

# Copy src to dst, capped at MAX_OUTPUT bytes. Prints the original byte size.
cap_file() {
  local size
  size=$(wc -c < "$1" | tr -d '[:space:]')
  if [ "${size:-0}" -gt "$MAX_OUTPUT" ]; then
    head -c "$MAX_OUTPUT" "$1" > "$2"
    if [ -s "$2" ] && [ "$(tail -c 1 "$2" | wc -l | tr -d '[:space:]')" -eq 0 ]; then
      printf '\n' >> "$2"
    fi
    printf '[truncated: showed %s of %s bytes]\n' "$MAX_OUTPUT" "$size" >> "$2"
  else
    cat "$1" > "$2"
  fi
  printf '%s' "${size:-0}"
}

tool_run_command() { # command outfile -> summary
  local command=$1 out=$2 raw="$TMP/raw" code
  bash -c "$command" </dev/null >"$raw" 2>&1
  code=$?
  cap_file "$raw" "$out" >/dev/null
  if [ -s "$out" ] && [ "$(tail -c 1 "$out" | wc -l | tr -d '[:space:]')" -eq 0 ]; then
    printf '\n' >> "$out"
  fi
  printf '[exit code: %s]\n' "$code" >> "$out"
  printf 'exit %s' "$code"
}

tool_read_file() { # path outfile -> summary
  local path=$1 out=$2 fp size
  fp=$(fullpath "$path")
  if [ ! -e "$fp" ]; then
    printf 'Error: file not found: %s' "$path" > "$out"
    printf 'error: file not found'
    return 0
  fi
  if [ -d "$fp" ]; then
    printf 'Error: %s is a directory (use run_command to list it)' "$path" > "$out"
    printf 'error: is a directory'
    return 0
  fi
  if [ ! -r "$fp" ]; then
    printf 'Error: permission denied: %s' "$path" > "$out"
    printf 'error: permission denied'
    return 0
  fi
  size=$(cap_file "$fp" "$out")
  printf '%s bytes' "$size"
}

tool_write_file() { # path content_file outfile -> summary
  local path=$1 src=$2 out=$3 fp dir bytes
  fp=$(fullpath "$path")
  dir=$(dirname "$fp")
  if ! mkdir -p "$dir" 2>"$TMP/tool.err"; then
    printf 'Error: cannot create directory %s: %s' "$dir" "$(slurp "$TMP/tool.err")" > "$out"
    printf 'error: mkdir failed'
    return 0
  fi
  if cat "$src" > "$fp" 2>"$TMP/tool.err"; then
    bytes=$(wc -c < "$fp" | tr -d '[:space:]')
    printf 'Wrote %s bytes to %s' "$bytes" "$path" > "$out"
    printf 'wrote %s bytes' "$bytes"
  else
    printf 'Error: cannot write %s: %s' "$path" "$(slurp "$TMP/tool.err")" > "$out"
    printf 'error: write failed'
  fi
}

arg_get() { JP="$1" LC_ALL=C MODE=get awk -f "$TMP/json.awk" < "$TMP/args.dump" > "$2" 2>/dev/null; }

execute_tool() { # name args_file outfile
  local name=$1 args=$2 out=$3 cmd path summary

  if ! run_parse "$args" "$TMP/args.dump"; then
    printf '[%s] %s\n' "$name" "$(short "$(slurp "$args")")" >&2
    printf 'Error: tool arguments are not valid JSON: %s' "$(slurp "$args")" > "$out"
    printf '  -> %serror: invalid arguments%s\n' "$DIM" "$RESET" >&2
    return 0
  fi

  case "$name" in
    run_command)
      if ! arg_get '$.command' "$TMP/a.command"; then
        printf '[%s]\n' "$name" >&2
        printf "Error: missing required argument 'command'" > "$out"
        printf '  -> %serror: missing command%s\n' "$DIM" "$RESET" >&2
        return 0
      fi
      cmd=$(slurp "$TMP/a.command")
      printf '%s[%s]%s %s\n' "$CYAN" "$name" "$RESET" "$(short "$cmd")" >&2
      summary=$(tool_run_command "$cmd" "$out")
      printf '  -> %s%s%s\n' "$DIM" "$summary" "$RESET" >&2
      ;;
    read_file)
      if ! arg_get '$.path' "$TMP/a.path"; then
        printf '[%s]\n' "$name" >&2
        printf "Error: missing required argument 'path'" > "$out"
        printf '  -> %serror: missing path%s\n' "$DIM" "$RESET" >&2
        return 0
      fi
      path=$(slurp "$TMP/a.path")
      printf '%s[%s]%s %s\n' "$CYAN" "$name" "$RESET" "$(short "$path")" >&2
      summary=$(tool_read_file "$path" "$out")
      printf '  -> %s%s%s\n' "$DIM" "$summary" "$RESET" >&2
      ;;
    write_file)
      if ! arg_get '$.path' "$TMP/a.path"; then
        printf '[%s]\n' "$name" >&2
        printf "Error: missing required argument 'path'" > "$out"
        printf '  -> %serror: missing path%s\n' "$DIM" "$RESET" >&2
        return 0
      fi
      path=$(slurp "$TMP/a.path")
      printf '%s[%s]%s %s\n' "$CYAN" "$name" "$RESET" "$(short "$path")" >&2
      if ! arg_get '$.content' "$TMP/a.content"; then
        printf "Error: missing required argument 'content'" > "$out"
        printf '  -> %serror: missing content%s\n' "$DIM" "$RESET" >&2
        return 0
      fi
      summary=$(tool_write_file "$path" "$TMP/a.content" "$out")
      printf '  -> %s%s%s\n' "$DIM" "$summary" "$RESET" >&2
      ;;
    *)
      printf '%s[%s]%s\n' "$CYAN" "${name:-?}" "$RESET" >&2
      printf 'Error: unknown tool: %s' "$name" > "$out"
      printf '  -> %serror: unknown tool%s\n' "$DIM" "$RESET" >&2
      ;;
  esac
}

# ---------------------------------------------------------------------------
# API
# ---------------------------------------------------------------------------

build_request() {
  {
    printf '{"model":'
    json_quote "$MODEL"
    printf ',"messages":['
    awk 'NR > 1 { printf "," } { printf "%s", $0 }' "$MSGS"
    printf '],"tools":'
    cat "$TOOLS"
    printf ',"tool_choice":"auto"}'
  } > "$REQ"
}

do_request() {
  local attempt=0 rc http retry
  while :; do
    http=$(curl -sS --connect-timeout 20 --max-time "$TIMEOUT" \
      -K "$AUTH" \
      -H 'Content-Type: application/json' -H 'Accept: application/json' \
      -o "$RESP" -w '%{http_code}' \
      -X POST --data-binary "@$REQ" "$URL" 2>"$TMP/curl.err")
    rc=$?
    retry=0
    [ "$rc" -ne 0 ] && retry=1
    case "${http:-000}" in 408|429|500|502|503|504) retry=1 ;; esac
    if [ "$retry" -eq 1 ] && [ "$attempt" -lt 2 ]; then
      attempt=$((attempt + 1))
      printf '%s[retry %s/2: HTTP %s, curl exit %s, waiting %ss]%s\n' \
        "$DIM" "$attempt" "${http:-000}" "$rc" "$((1 << attempt))" "$RESET" >&2
      sleep "$((1 << attempt))"
      continue
    fi
    break
  done
  if [ "$rc" -ne 0 ]; then
    err "request failed (curl exit $rc): $(slurp "$TMP/curl.err")"
    return 1
  fi
  HTTP=${http:-000}
}

show_api_error() { # http dump
  local msg=""
  if [ -s "$2" ]; then
    get_field "$2" '$.error.message' "$TMP/api.err" 2>/dev/null || true
    msg=$(slurp "$TMP/api.err")
    if [ -z "$msg" ]; then
      get_field "$2" '$.error' "$TMP/api.err" 2>/dev/null || true
      msg=$(slurp "$TMP/api.err")
    fi
    if [ -z "$msg" ]; then
      get_field "$2" '$.message' "$TMP/api.err" 2>/dev/null || true
      msg=$(slurp "$TMP/api.err")
    fi
    if [ -z "$msg" ]; then
      get_field "$2" '$.detail' "$TMP/api.err" 2>/dev/null || true
      msg=$(slurp "$TMP/api.err")
    fi
  fi
  if [ -z "$msg" ]; then
    msg=$(head -c 500 "$RESP" 2>/dev/null | tr '\n\r' '  ')
  fi
  err "API error (HTTP $1): $msg"
}

# ---------------------------------------------------------------------------
# Agent loop
# ---------------------------------------------------------------------------

run_turn() { # user prompt -> 0 on final answer, 1 on failure
  local step=0 i id name base tc_count finish

  {
    printf '{"role":"user","content":'
    json_quote "$1"
    printf '}\n'
  } >> "$MSGS"

  while [ "$step" -lt "$MAX_STEPS" ]; do
    step=$((step + 1))
    build_request
    if ! do_request; then
      return 1
    fi

    if [ "$HTTP" -lt 200 ] || [ "$HTTP" -ge 300 ]; then
      if run_parse "$RESP" "$DUMP"; then show_api_error "$HTTP" "$DUMP"; else show_api_error "$HTTP" ""; fi
      return 1
    fi
    if ! run_parse "$RESP" "$DUMP"; then
      err "API returned invalid JSON (HTTP $HTTP): $(head -c 500 "$RESP" | tr '\n\r' '  ')"
      return 1
    fi
    if ! awk -F '\t' '$1 == "$.choices.0.message" { f = 1 } END { exit !f }' "$DUMP"; then
      show_api_error "$HTTP" "$DUMP"
      return 1
    fi

    get_field "$DUMP" '$.choices.0.message.content' "$TMP/content" 2>/dev/null || true
    tc_count=$(awk -F '\t' '$1 == "$.choices.0.message.tool_calls" && $2 == "a" { print $3 }' "$DUMP")
    case "$tc_count" in ''|*[!0-9]*) tc_count=0 ;; esac

    if [ "$tc_count" -eq 0 ]; then
      if [ -s "$TMP/content" ]; then
        # Keep the final answer in the transcript for the next interactive turn.
        {
          printf '{"role":"assistant","content":'
          json_quote_file "$TMP/content"
          printf '}\n'
        } >> "$MSGS"
        cat "$TMP/content"
        if [ "$(tail -c 1 "$TMP/content" | wc -l | tr -d '[:space:]')" -eq 0 ]; then printf '\n'; fi
        return 0
      fi
      finish=""
      if get_field "$DUMP" '$.choices.0.finish_reason' "$TMP/finish" 2>/dev/null; then
        finish=$(slurp "$TMP/finish")
      fi
      err "model returned no content and no tool calls${finish:+ (finish_reason: $finish)}"
      return 1
    fi

    if [ -s "$TMP/content" ]; then
      printf '%s%s%s\n' "$DIM" "$(slurp "$TMP/content")" "$RESET" >&2
    fi

    # Collect every tool call of this assistant turn.
    rm -rf "$TMP/tc"
    mkdir -p "$TMP/tc"
    i=0
    while [ "$i" -lt "$tc_count" ]; do
      base="$.choices.0.message.tool_calls.$i"
      get_field "$DUMP" "$base.id" "$TMP/tc/$i.id" 2>/dev/null || true
      get_field "$DUMP" "$base.function.name" "$TMP/tc/$i.name" 2>/dev/null || true
      get_field "$DUMP" "$base.function.arguments" "$TMP/tc/$i.args" 2>/dev/null || true
      [ -s "$TMP/tc/$i.args" ] || printf '{}' > "$TMP/tc/$i.args"
      [ -s "$TMP/tc/$i.id" ] || printf 'call_%s_%s' "$step" "$i" > "$TMP/tc/$i.id"
      i=$((i + 1))
    done

    # Echo the assistant turn back into the transcript.
    {
      printf '{"role":"assistant","content":'
      if [ -s "$TMP/content" ]; then json_quote_file "$TMP/content"; else printf 'null'; fi
      printf ',"tool_calls":['
      i=0
      while [ "$i" -lt "$tc_count" ]; do
        [ "$i" -gt 0 ] && printf ','
        printf '{"id":'
        json_quote_file "$TMP/tc/$i.id"
        printf ',"type":"function","function":{"name":'
        json_quote_file "$TMP/tc/$i.name"
        printf ',"arguments":'
        json_quote_file "$TMP/tc/$i.args"
        printf '}}'
        i=$((i + 1))
      done
      printf ']}\n'
    } >> "$MSGS"

    # Execute the tools in order and return each result to the model.
    i=0
    while [ "$i" -lt "$tc_count" ]; do
      id=$(slurp "$TMP/tc/$i.id")
      name=$(slurp "$TMP/tc/$i.name")
      execute_tool "$name" "$TMP/tc/$i.args" "$RESULT"
      {
        printf '{"role":"tool","tool_call_id":'
        json_quote "$id"
        printf ',"content":'
        json_quote_file "$RESULT"
        printf '}\n'
      } >> "$MSGS"
      i=$((i + 1))
    done
  done

  err "step limit reached ($MAX_STEPS) without a final answer"
  return 1
}

if [ "$interactive" -eq 1 ]; then
  while :; do
    printf '> ' >&2
    if ! read_interactive; then
      printf '\n' >&2
      break
    fi
    case "$prompt" in
      *[![:space:]]*) ;;
      *) continue ;;
    esac
    case "$prompt" in
      exit|quit|/exit|/quit|:q|/q)
        break
        ;;
      /clear|/new|/reset)
        cat "$SYSMSG" > "$MSGS"
        printf '%s[history cleared]%s\n' "$DIM" "$RESET" >&2
        continue
        ;;
    esac
    run_turn "$prompt" || true
  done
  exit 0
fi

run_turn "$prompt" || exit 1
