# bx

**`bx`** is a command-execution bridge that executes shell commands and wraps their stdout within Markdown code fences. It is designed as an "injection" utility, transforming raw terminal output into structured, LLM-ready context that can be seamlessly consumed by the Answer toolchain.

## Synopsis

```bash
bx [-p|--plain] [-n|--number] <command> [args...]
```

The `-p`/`--plain` flag is only recognized as the **first** argument, and `-n`/`--number` is recognized either as the **first** argument or as the argument immediately following `-p` — so `bx -n cmd` and `bx -p -n cmd` are valid, while `bx -n -p cmd` is not (the `-p` after `-n` is treated as the command). The long forms `--plain` and `--number` are equivalent to `-p` and `-n` respectively and occupy the same positions. Anything else is treated as the command to run. The command and its arguments are executed as a child process (`"$@"`) of `bx`, inheriting your current environment but unable to modify it (e.g. `cd` or variable assignments inside the wrapped command do not persist).

| Flag | Long form | Description |
|------|-----------|-------------|
| `-p` | `--plain` | Suppress the Markdown code fences (```bash / ```). The command echo (`$ ...`) is still printed. Useful when the output does not need fence delimiters. |
| `-n` | `--number`| Output line numbers, passing the command output through `cat -n`. The echoed command shows the appended `\| cat -n` so it matches what actually runs. |

## Description

When a command is executed via `bx`, it creates a self-contained Markdown block containing the command that was run and its output. This ensures that when this output is fed into an LLM, the model can distinguish between the instruction given to the system (the command) and the data returned by it.

`bx` sources `bin/env.sh` and `bin/logging.sh` for icon and logging definitions.

### Execution Sequence
1.  **Flag Parsing:** `-p`/`--plain` is consumed first if present, then `-n`/`--number` from the next argument, if present; `-n`/`--number` is also accepted directly as the first argument.
2.  **Fence Opening:** A Markdown code fence starting with ` ```bash ` is printed to `stdout` (omitted when `--plain` is set).
3.  **Command Echo:** The exact command and arguments passed to `bx` are printed on a new line, prefixed with a shell prompt (`$ `). Arguments are joined with `${*}` — so the echo shows the command only, never the `bx` flags. With `-n`/`--number`, the echo additionally ends with ` | cat -n`, mirroring the pipeline that is actually executed; that suffix is added by `bx` and is not part of the executed argument list.
4.  **Execution:** One of two paths is taken:
    *   **Default (no `-n`):** The specified command is executed as `"$@"` in a child process. A spare descriptor (fd 3) is opened on the original `stdout` so the command's **stdout bypasses the prefixing filter and is written straight into the open fence**, while its **stderr is merged into the filter stream**, where `awk` prefixes every line with the `⚠️` icon before it is also written into the fence on `stdout`. Because the two streams take different paths, interleaving between a command's stdout and stderr lines is not guaranteed.
    *   **`-n` / `--number`:** The command runs as `"$@" 2>&1 | cat -n`. Numbering requires a filter on the command's stdout, so the fd 3 bypass is dropped: **stdout and stderr are merged into a single stream**, each line is numbered with `cat -n` instead of being icon-prefixed, and the command **no longer sees a tty** (no color, no progress bars).
5.  **Fence Closing:** The Markdown code fence is closed with ` ``` ` printed to `stdout` (omitted when `--plain` is set).
6.  **Status:** A `🐚` emoji is emitted to `stderr` after the fence is closed, as an OSC 8 tooltip whose text is the wrapped command and its arguments (the `bx` flags are not included, and neither is the appended `| cat -n`). Terminals with `TERM=emacs`, `dumb`, or `glass` receive the bare icon.

## Pipeline Role: Context Injection

In a pipeline, `bx` acts as a **Context Provider**. While commands like `ask` or `help` manage conversational state and user prompts, `bx` provides the "ground-truth" system state from your terminal.

**The standard automation pattern is:**
```bash
# 1. Execute command to get context -> 2. Inject into LLM prompt -> 3. Extract/Execute result
bx <system_command> | ask "Analyze this output for errors." | unfence python | python
```

The `hx again` helper in `bin/functions.sh` reuses `bx` to re-run your previous command line (with a leading `bx ` stripped) so the result can be fed back into a query.

## Input Modes

| Condition | Behavior | Resulting Message Format |
|-----------|----------|------------------------|
| **Positional Arguments** | The provided arguments are treated as a single shell command to be executed and wrapped. | ` ```bash\n$ <cmd>\n<stdout>\n``` ` |
| **`-p` / `--plain`** | Same execution, but without the Markdown code fences. | `$ <cmd>\n<stdout>\n` |
| **`-n` / `--number`** | Same fences, but output is piped through `cat -n`; stdout and stderr are merged and numbered, with no `⚠️` prefixes. The echo ends with ` | cat -n`. | ` ```bash\n$ <cmd> \| cat -n\n     1  <line>\n``` ` |
| **`-p -n`** | Numbered output without code fences. | `$ <cmd> \| cat -n\n     1  <line>\n` |

## Output Modes

`bx` is primarily intended for use in pipelines, but its behavior changes based on your terminal environment:

| Mode | Context | stdout (Data stream) | stderr |
|------|---------|-------------------|--------|
| **Standard** | Used as a command in an interactive shell. | A formatted Markdown block containing the prompt (`$ `), the command's stdout, and any stderr lines prefixed with `⚠️`. | A `🐚` status tooltip after completion. |
| **Piped/Automation** | Piped into another tool like `ask`/`help`. | The same structured Markdown block (stdout and `⚠️`-prefixed stderr); ideal for regex or parsing by specialized tools. | The `🐚` tooltip goes to the terminal, not into the pipe. |
| **Numbered (`-n`)** | Used when line references matter (e.g. quoting a specific log line back to an LLM). | A fenced block whose header echoes the command with an appended `\| cat -n`, and whose body is `cat -n` output over the merged stdout+stderr stream. Because there is no tty, expect uncolored output from commands that would otherwise colorize. | A `🐚` status tooltip after completion. |

## Exit Code

`bx` is transparent regarding execution success and preserves error propagation: It captures the exit status of the wrapped command (`PIPESTATUS[0]`) and returns it as its own exit code — in both the default and `-n` paths. This ensures that if a command fails, any subsequent logic in your shell script (e.g. `bx cmd || handle_error`) will correctly receive the failure signal.

If no command arguments are provided (or none remain after the flags), `bx` exits with status 1 after reporting, on `stderr`, `Error: No command provided.` via `log_and_exit` (exit-icon prefixed `ERROR in bx.sh: ...`).

## Examples

**1. Basic Command Execution**
Transforming a standard directory listing into a structured Markdown block:
```bash
$ bx ls -la
```
**Output:**
```bash
$ ls -la
total 16
drwxr-xr-x  3 user user 4096 Oct 25 10:00 .
drwxr-xr-x  2 user user 4096 Oct 25 09:00 ..
```
🐚

**2. Errors are captured in the fence with a warning prefix**
stderr from the wrapped command is captured, prefixed with `⚠️`, and included inside the fence on stdout:
```bash
$ bx non_existent_command
```
**Output (stdout):**
```bash
$ non_existent_command
⚠️ /bin/bash: line 1: non_existent_command: command not found
```
🐚

**3. Plain mode (no fences)**
Use `-p` to suppress the Markdown fences when the output does not need them:
```bash
$ bx -p ls
file1.txt
file2.sh
```
🐚

**4. Numbered output**
Use `-n` when you want to refer back to specific lines. stdout and stderr are merged into one numbered stream, and the `⚠️` prefix is replaced by the line number. The echoed command includes the `| cat -n` that is appended to the executed pipeline:
```bash
$ bx -n ls -la
```
**Output (stdout):**
```bash
$ ls -la | cat -n
     1  total 16
     2  drwxr-xr-x  3 user user 4096 Oct 25 10:00 .
     3  drwxr-xr-x  2 user user 4096 Oct 25 09:00 ..
     4  -rw-r--r--  1 user user    0 Oct 25 10:00 file1.txt
```
🐚

Note the trade-off: numbering forces the command to run without a tty, so tools that would normally emit color or progress bars produce plain output here. The appended `| cat -n` in the echo is presentational — only the command and its arguments are executed, and the numbering filter is added by `bx` itself.

**5. The "Injection" Pattern (Automation)**
Provide structured system context to a subsequent `ask` query via the pipeline:
```bash
# Use bx to capture dmesg, then ask an LLM to interpret it
bx sudo dmesg | tail -n 20 | help "Are there any hardware disconnect events?" | answer
```