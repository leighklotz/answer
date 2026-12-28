# answer

**`answer`** is an extractor and bridge between structured LLM conversation state (JSON) and standard shell execution (Pristine Plain Text). It acts as a **terminal converter**: it transforms heavy, metadata-rich JSON arrays into the raw text strings that standard command-line tools (`grep`, `python`, `bash`, `unfence`) expect.

It is also an **inference trigger**: if you pipe content to `answer` (whether via structured history or raw piped text), and the resulting state ends with a user role, it automatically executes an inference call to resolve the turn before extracting the assistant's response. This ensures that pipelines remain continuous even when transitioning from human-readable input back into machine-executable code.

`answer` requires stdin. If stdin is a TTY the command exits fast with:
`No stdin detected. Pipe conversation history or input text into answer.`

## Synopsis

```bash
<conversation-json | raw_text> | answer [OPTIONS]
```

`answer` reads from stdin only. It does not accept a prompt as a positional argument. Option parsing stops at the first non-flag word, so any trailing positional arguments are ignored rather than rejected.

## Description

In a pipeline, commands like `ask` and `tools` pass complex JSON arrays containing message histories (prefixed with the magic header `Content-Type: application/x-llm-history+json`). The `answer` command is used to "exit" conversation mode by stripping away all metadata and leaving only the human-readable text.

### Automated Turn Resolution
`answer` always passes its input through the core `_infer` engine (from `bin/functions.sh`). If you pipe a sequence of messages into `answer` that ends in a user prompt (the last message's role is `"user"`), it does not simply parse the JSON; it actively triggers an inference request to the LLM API to complete the turn using the established context. This allows for seamless chaining where you can pass raw terminal output or previous conversation history directly into `answer` and receive only the finalized response from the assistant. If the history is already resolved (the last message is not a user turn), it is passed through unchanged.

## Options

| Flag | Long form | Description |
|------|------------------------|---------------------------------------------------------------------------------------------------|
| `-t` | `--tee`   | **Observation Mode:** When used within a pipeline, this prints a visual preview of the extracted text to **stderr** (with a 👕 emoji) so you can monitor progress in your terminal. The actual `stdout` remains pure plain text for the next command in the pipe. |
| `-m` | `--markdown-tee` | **Markdown Observation Mode:** Like `--tee`, prints a preview to **stderr** with a 👕📑 icon pair, but renders the assistant text through `lowdown -t term` (the `$ANSWER_MD_COMMAND` variable) for markdown formatting. Stdout is unchanged. |
| `-j` | `--json`  | **Data Mode:** Instead of extracting plain text, outputs the full resolved JSON conversation array (preceded by the magic header) to `stdout`. Useful when passing structured state to subsequent tools like `tools` or other LLM wrappers. |

## Input Modes

The behavior of `answer` depends on whether it receives a structured pipeline header or raw stream data:

| Condition | Behavior |
|-----------|----------|
| **Piped (JSON History)** | Detects the magic header (`Content-Type: application/x-llm-history+json`). If the last message is from the user, it triggers an inference call to resolve the turn before extracting content. |
| **Piped (Raw Text/Context)**| Treats incoming raw text as a new prompt or context; resolves via inference if necessary, then extracts the resulting assistant response content. |

`answer` requires stdin to be present; interactive invocation without a pipe exits with an error.

The input must be a JSON array of chat messages; anything else fails in `_infer` with `_infer takes a JSON array of chat messages.`

## Output Modes

### 1. Standard Outputs
| Mode | Context | stdout (Data stream) | stderr (Terminal Feedback) |
|------|---------|-------------------|----------------------------|
| **Extraction** (Default/Interactive) | Used as a terminal endpoint for reading or piping to tools like `unfence`. | Raw plain text of the assistant's response. If stdout is a TTY and `$HX_MD` is set, the text is rendered through `$HX_MD`. | Inference status icons + Errors. A blank line is printed to stderr before final output when stdout is a TTY. Consider trying `innomd -P`, `glow`, `lowdown -t term`.|
| **Observation** (`--tee` in a pipe) | Use this to see what is happening without breaking the pipeline structure. | Raw plain text of the assistant's response. | A visual "preview" (with 👕 emoji) of the extracted text. |
| **Markdown Observation** (`--markdown-tee`) | Mid-pipeline inspection with rendered markdown. | Raw plain text of the assistant's response. | Markdown-rendered preview via `lowdown -t term` prefixed with 👕📑 icons. |
| **JSON Mode** (`--json`) | Used when continuing a structured conversation chain. | Full resolved JSON conversation array (+ magic header). | Inference status icons + Errors. |

### 2. Visual Feedback (`stderr`)
When performing inference, `answer` provides immediate status feedback via emojis on `stderr`:
* 🎯 **Cache Hit:** The response was retrieved instantly from your local cache.
* ✨ **Fresh Request:** A new request was sent to the LLM API (cache miss).
* 🧠 **Reasoning/Thinking:** Detected that the model provided a reasoning or "thinking" block (`reasoning_content`) in its response.

The `--tee` and `--markdown-tee` previews are emitted via `emit_icon_tooltip`, which attaches an OSC 8 mouseover tooltip carrying the first 32 characters of the assistant text; in `TERM=emacs`, `dumb`, or `glass` the tooltip is suppressed and only the icon is printed.

### 3. Failure Behavior
`answer` exits non-zero via `log_and_exit` (⛔ error on `stderr`) when stdin is a TTY, when inference fails (`Inference failed.`), or when the assistant content cannot be extracted (`Cannot extract assistant message content.`). When `LOG_QUERIES` is set, the offending resolved history is included in the error message.

## Examples

**1. Direct Extraction (Terminal Mode)**
Extract the text of an assistant response from a conversation history for reading in your terminal.
```bash
$ ask "What is 2+2?" | answer
4
```

or, identically

```bash
$ ask "What is 2+2?"
4
```

**2. The "Cut-Point" (Extraction for Tooling)**
Convert LLM output into clean text that standard shell tools like `python` or `unfence` can process without JSON interference.
```bash
ask "Write a python script to print 'Hello World'" | answer | unfence | python
```

or, identically 

```bash
ask "Write a python script to print 'Hello World'" | unfence | python
```

**3. Observation Mode (Mid-Pipeline Logic)**
See the response in your terminal as it is being generated, while passing only the raw text down the pipe so that the next command receives clean input rather than JSON history.
```bash
# The preview appears on screen via stderr; stdout passes 'Hello' to echo.
$ ask "Say Hello" | answer --tee | echo "The AI said:" 
👕Hello
The AI said:Hello
```

**4. Markdown Observation Mode**
Render a markdown preview to stderr while keeping stdout plain.
```bash
$ ask "Explain parameter expansion" | answer --markdown-tee | head -n 5
```

**5. Resolving and Extracting from Cache**
If you repeat an identical query, `answer` will indicate the cache was used via stderr before printing the result to stdout:
```bash
$ ask "What is 5 + 5?" | answer
🎯
10
```

or identically

```bash
$ ask "What is 5 + 5?"
🎯
10

**6. Structured Pass-through (JSON Mode)**
Pass the entire updated conversation history (including the new assistant message) back into a pipeline that requires structured context.
```bash
$ ask "Who won the Super Bowl in 2024?" | answer --json | next_structured_tool
# Output: Content-Type: application/x-llm-history+json\n[{"role": "user", ...}, {"role": "assistant", ...}]
```
