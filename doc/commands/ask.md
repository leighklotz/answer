# ask

**ask** is the "State Builder" in the Answer framework. It builds user prompts into JSON conversation payloads and advances conversation state through Unix pipes.

## Synopsis

```bash
ask [OPTIONS] [PROMPT...]
```

The first non-flag argument begins the prompt. All remaining words are joined with spaces into a single prompt. Use `--` to stop option parsing early; everything after it is prompt text.

## Conversation state machine

Conversation histories have four explicit states:

| Final message | State | Required next stage |
|---|---|---|
| `user` | `inference` | `answer`, `_infer`, or `ask --tee` performs inference |
| `tool` | `inference` | Follow-up inference is needed |
| `assistant` with nonempty `tool_calls` | `tools` | `tools` executes the calls |
| `assistant` with textual content and no tool calls | `resolved` | No inference needed; append another user turn or extract text |

Empty arrays, malformed messages, unsupported roles, invalid tool calls, and other final-role states are `invalid` and are rejected rather than passed off as resolved answers.

When `ask` receives a history and a new prompt, it **does not append directly to a pending `user` or `tool` turn**. It first resolves that preceding turn through `_infer`, then appends the new `user` message. Consequently:

```bash
ask "What is 20+30?" | ask "Convert that result to octal" | answer
```

produces the sequence `user`, `assistant`, `user`, `assistant`, rather than two consecutive user messages. If the preceding assistant response contains tool calls, `ask` stops with an error and directs the history through `tools` first; ordinary text inference cannot execute tools.

With no new prompt, `ask` preserves the incoming state for the next filter. This lets `tools` receive pending tool calls and `answer` resolve pending inference.

## Routing

* `--tee` / `-t` resolves an `inference` state through `_infer`, prints the final assistant text to `stderr`, and forwards the full history to `stdout`. A `tools` state passes through unchanged for the next filter.
* TTY stdout or `--answer` pipes the built payload through `answer` for plain-text output.
* Ordinary non-TTY output is `PIPELINE_MAGIC_HEADER` plus the JSON history. A pending state is not silently treated as a completed answer.

## Options

| Flag | Long form | Description |
|------|-----------|-------------|
| `-i` | `--input` | Treat stdin as an attachment appended to the prompt after a blank line. In a terminal, read multiple lines until Ctrl-D. |
| `-t` | `--tee` | Resolve inference and show the assistant response on `stderr` while passing structured history on `stdout`. |
| `--use-system-message` | | Prepend `$SYSTEM_MESSAGE` as a leading `system` message. |
| `--answer` | | Route through `answer` even when stdout is not a TTY. |
| `--help` | | Print usage and exit. |
| `--` | | Stop option parsing; following words form the prompt. |

Unknown options are rejected with status 1. Invalid incoming histories and pending tool calls that cannot be advanced by `ask` fail nonzero.

## Input modes

| Condition | Behavior |
|---|---|
| Terminal, no stdin | Build a one-message `user` history from the prompt. |
| Magic-header JSON history + prompt | Validate/classify the history, resolve a preceding pending turn if necessary, then append `user`. |
| Magic-header JSON history, no prompt | Preserve the validated history and its state for the next filter. |
| Raw piped text + prompt | Build a `user` message containing the prompt and `CONTEXT:` plus stdin. |
| Raw piped text, no prompt | Make stdin the first `user` message. |
| `-i` | Append stdin to the prompt as an attachment. |
| No stdin and no prompt | Exit 1 without output. |

## Output and failure behavior

Successful pipeline output remains the magic header followed by a JSON array. Human-readable output goes to `stderr`; structured data stays on `stdout`.

Inference failures, malformed histories, unresolved states, and attempts to append a new prompt to pending tool calls return nonzero. `ask` does not emit a plausible-looking but incomplete history after those failures.

## Examples

```bash
# One-shot terminal answer
ask "What is the capital of Japan?"

# Multi-turn: the first answer is obtained before the second prompt is appended
ask "What is 20+30?" | ask "Convert that result to octal" | answer

# Raw command output as context
sudo dmesg | tail -40 | ask "Summarize the WiFi errors" | answer

# Observe a mid-pipeline answer without losing JSON on stdout
ask "Plan a bash script" | ask -t "Write it" | unfence bash

# Native tool calls must use the tools filter before another prompt or answer
ask "Inspect the repository" | tools git | answer
```
