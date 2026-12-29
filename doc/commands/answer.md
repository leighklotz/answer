# answer

**`answer`** resolves conversation state and extracts the final assistant's textual content. It is both an inference trigger and a terminal converter from structured JSON to plain text.

## Synopsis

```bash
<conversation-json> | answer [OPTIONS]
```

`answer` requires non-TTY stdin. Option parsing stops at the first non-flag word; trailing positional arguments are ignored.

## State handling

`answer` passes input through `_infer` using the shared conversation state machine:

| Input final state | Behavior |
|---|---|
| Final `user` | Perform inference and append the complete assistant message. |
| Final `tool` | Perform follow-up inference using the tool result; do not print the raw tool output. |
| Final assistant with textual content and no tool calls | Already resolved; pass through without another inference. |
| Final assistant with `tool_calls` | Pending tool execution. Exit nonzero and direct the history through `tools`; never extract its null content. |
| Empty, malformed, or unsupported final role | Exit nonzero as invalid. |

The final assistant message must therefore be a textual response before default output or `--json` succeeds. In particular, a history ending in `tool` cannot cause raw tool output to be printed as though it were an assistant answer.

Inference preserves the complete native assistant message, including `content: null` and `tool_calls` when a model requests tools, plus `reasoning_content` and provider-specific fields. `_infer` itself does not add tool specifications; native tool execution belongs to `tools`/`toolex`.

## Options

| Flag | Long form | Description |
|------|-----------|-------------|
| `-t` | `--tee` | Print assistant text to `stderr` as well as stdout. |
| `-m` | `--markdown-tee` | Render the `stderr` preview through `$ANSWER_MD_COMMAND` (default `lowdown -t term`). |
| `-j` | `--json` | Emit the full resolved history with the magic header instead of plain text. |

## Input and output

Input is a JSON chat-message array, optionally preceded by `Content-Type: application/x-llm-history+json`. Other input is rejected by `_infer`; raw text is not implicitly converted into a conversation by `answer`.

Default stdout is exactly the final assistant message's string `content` plus a newline. If stdout is a TTY and `$HX_MD` is set, that text is rendered through `$HX_MD` instead. `--json` emits the complete resolved array, not just the last message.

## Failure behavior

`answer` exits nonzero when:

* stdin is a TTY or is not a JSON message array;
* the history is empty, malformed, or has an unsupported final role;
* inference or response validation fails;
* assistant tool calls are still pending; or
* the resolved final assistant message has no nonempty textual content.

With `LOG_QUERIES` set, diagnostics may include the offending history. Failures do not print raw tool results or empty content as successful answers.

## Examples

```bash
# Resolve and print text
ask "What is 2+2?" | answer

# Extract generated code through the confirmation gate
ask "Write a Python hello-world script" | answer | unfence python

# Preserve resolved structured state
ask "Who won the Super Bowl in 2024?" | answer --json | next_structured_tool

# Tool results trigger follow-up inference, not raw tool-output extraction
ask "Inspect the repository" | tools git | answer
```
