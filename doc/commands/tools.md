# tools

**`tools`** is a pipeline wrapper used to resolve native LLM tool calls (function calling). It transforms an LLM's request to execute a function into actual command execution, appending the results back into the conversation history as `tool` role messages so the model can continue its reasoning in subsequent turns.

`tools` is a thin shell wrapper: it parses its arguments and delegates all tool-call work to the external `toolex` engine (`$TOOLEX_SH`).

## Synopsis

```bash
<conversation-json> | tools [options] <module>[:<capability>[=<pattern>]] [<module>...]
```

The non-flag arguments specify which modules are available to the LLM and what restrictions apply. Each one is forwarded to the underlying engine as a `--tools <spec>` flag; at least one module spec is required. You can mix multiple modules with different levels of permission (e.g., `file:read=*.txt git:all bash:run=*`).

Arguments beginning with `-` are treated as engine options and forwarded verbatim to `toolex` (for example `--log-level DEBUG` or `--workspace-dir DIR`); every other argument is treated as a module or capability spec and wrapped as `--tools <spec>`. A `-` option consumes the following argument as its value when that argument does not start with `-`, so `--workspace-dir DIR` stays with the engine instead of being read as a module spec; the known trade-off is that a boolean engine flag placed immediately before a module spec will consume the spec instead (separate them with `--`, or interpose another option that takes a value).

## Options

| Flag | Description |
|------|-------------|
| `-h`, `--help`, `help` | Print usage to `stderr` and exit 2. Recognized only as a whole argument, and only before any `--`. |
| `--` | End of options. Every argument after it is treated as a module, even if it starts with `-`. |
| `--log-level V` / `--log-level=V` | Set the engine log level; forwarded to `toolex`. The space-separated form requires a value — a bare `--log-level` is a usage error (exit 2). If neither form is given and `DEBUG` is set, the engine is invoked with `--log-level DEBUG`. |

## Description

When using models that support **Function Calling**, an LLM may return a request to execute a specific function rather than returning plain text. 

The `tools` command acts as the bridge for these requests within an Answer pipeline:
1.  **Intercepts:** It reads the conversation JSON history from `stdin`.
2.  **Identifies:** It scans the latest message in the array for pending `tool_calls`.
3.  **Executes:** For each call, it uses a specified module to run the requested function on your local system while enforcing **Runtime Path/Resource Restriction**.
4.  **Updates State:** It appends results back into the conversation as messages with the role of `tool`, preserving context for downstream components.

### Input requirement

`tools` requires piped input. If `stdin` is a TTY, it exits with status 2 (usage error) and the message `stdin is a TTY; expected conversation JSON on stdin`. Invoked with no arguments, no module specified, or with `--help`/`-h`/`help` as a whole argument before any `--`, it prints usage to `stderr` and exits with status 2.

## Permission & Restriction Syntax

To maximize security, you can restrict tools not just by *module*, but also by specific *capabilities* and resource *patterns* (using shell-style globs). The engine enforces these restrictions during execution; if a tool attempts to access a file or resource that does not match the provided pattern, it will return an "Access Denied" error to the LLM.

| Syntax | Meaning | Example | Effect |
| :--- | :--- | :--- | :--- |
| `module` | **Full Access** | `git` | Grants all capabilities (e.g., read/write) within that module. |
| `mod:cap` | **Capability Scoping** | `file:read` | Allows the `read` capability for any resource in the file module, but denies `write`. |
| `mod:cap=pat` | **Resource Restriction** | `'file:read=*.py'` | The LLM can only use `file:read` on files ending in `.py`. Accessing `README.md` will fail. |
| `mod:cap=p1,p2` | **Multiple Patterns** | `'file:read=docs/*.md,log/*.txt'` | Allows reading any markdown file in `/docs/` or text files in `/logs/`. |

Note that you may need to use quoting on the module argument if it contains bash wildcard characters.

## Input & Output

| Component | Format | Description |
| :--- | :--- | :--- |
| **Input (`stdin`)** | JSON Conversation Array | Must be formatted as an Answer pipeline history (prefixed with the `PIPELINE_MAGIC_HEADER`). |
| **Output (`stdout`)** | Updated JSON Conversation Array | The original conversation, augmented with new messages containing tool execution results. When `stdout` is a TTY, it is automatically piped through `answer`. |

## Logging

The wrapper does **not** add a `--log-level` argument on its own:

* If you supply `--log-level V` or `--log-level=V`, it is forwarded to the engine unchanged. A bare `--log-level` with no value is a usage error (exit 2).
* Otherwise, no `--log-level` is passed — except that when `DEBUG` is set and no `--log-level` was given, the engine is invoked with `--log-level DEBUG`.

## Environment Variables

| Variable | Default | Description |
|----------|---------|-------------|
| `TOOLEX_SH` | `$HOME/wip/toolex/toolex.sh`, then `toolex.sh` on `PATH` | Path to the `toolex.sh` execution engine. If set, it must be an executable file (exit 1 otherwise). If unset, the default path is tried first, then `toolex.sh` is looked up on `PATH`. |
| `TOOLS_FLAGS` | `--drop-tool-reasoning` | Additional flags passed to `toolex.sh`, appended after the engine options and `--tools` specs. Split on whitespace and forwarded as separate arguments. An explicitly empty value (`TOOLS_FLAGS=''`) forwards no extra flags. |
| `TRACE` | _(empty)_ | When set and `stdout` is a TTY: a `Calling: <command>` trace line is logged showing the engine invocation exactly as assembled, and both the incoming conversation JSON (`stdin`) and the raw engine output (`stdout`) are teed to `stderr`. |
| `DEBUG` | _(empty)_ | When set, the engine is invoked with `--log-level DEBUG` unless `--log-level` was given explicitly. |

## Exit Codes

| Code | Meaning |
| :--- | :--- |
| **0** | Success. |
| **1** | Runtime failure: `TOOLEX_SH` is set but is not an executable file, or the engine is not found on the default path or `PATH`. |
| **2** | Usage error: no arguments, help requested, no module specified, `--log-level` without a value, or `stdin` is a TTY. |

A non-zero exit status from the engine or from the `answer` stage is propagated unchanged, so the observed code may differ from the ones listed above.

## Visual Feedback (`stderr`)

When running in an interactive terminal:
* 🤖 **Confirmation Prompt:** Indicates an execution request requiring user permission (if configured).
* ✨ / 🎯 / 🧠 : Status icons indicating inference progress, cache hits, or reasoning content. These originate from the `answer` stage (which receives the engine output when `stdout` is a TTY) or from the underlying engine, not from the `tools` wrapper itself.
* 📜 **`TRACE`:** with the `TRACE` environment variable set, a `Calling: <command>` trace line is logged, and both the incoming conversation JSON and the engine's raw JSON output are echoed to `stderr`. The `answer` stage still receives the engine output on its own stdin, so the rendered reply is unaffected.

## Examples

### 1. Basic Git Integration
Allow the LLM to inspect your repository state with full access:
```bash
$ ask "What branches are not merged into main?" | tools git
```

### 2. Granular File Access (Secure)
Restrict the LLM so it can only read documentation files and cannot write anything, even if a `write` tool is present in the module:
```bash
# Only allows reading .md or .txt files; no access to source code/binaries.
$ ask "Summarize README.md" | tools 'file:read=*.md,*.txt'
```

### 3. Complex Multi-Module Restrictions
Mix a highly restricted module with a broadly permitted one:
```bash
# Can run any bash command, can read any git status, but can only read .py files via the 'file' tool.
$ ask "Check git log and find all python imports in main.py" | tools bash:run=* git system_info 'file:read=*.py'
```

### 4. Options alongside tool specs
Options are consumed by the engine; a following non-flag word is taken as that option's value:
```bash
$ ask "Summarize the python sources" | tools --log-level DEBUG 'file:read=*.py'
```

### 5. Pipeline Extraction
As with other `answer` pipeline commands, in a pipeline where stdout is not a terminal, you must pipe the result to `answer` if you want plain text output instead of JSON history:
```bash
$ ask "Read config.json and comment on it." | tools 'file:read=config.json' > comments.json
$ cat comments.json | answer 
# [Plain text summary from the LLM]
```

### 6. Debugging with `TRACE`
With `stdout` on a TTY, `TRACE` shows the exact engine invocation plus the JSON flowing in and out:
```bash
$ ask "Summarize README.md" | TRACE=1 tools 'file:read=*.md'
# stderr: Calling: /home/you/wip/toolex/toolex.sh --tools file:read=*.md --drop-tool-reasoning
# stderr: {"messages":[ ... incoming conversation ... ]}
# stderr: {"messages":[ ... conversation with tool results appended ... ]}
```
The `Calling:` line mirrors the assembled command: `TOOLEX_SH`, forwarded options (including `--log-level DEBUG` when `DEBUG` is set), the `--tools` specs, and `TOOLS_FLAGS`.
