# unfence

**`unfence`** is an intelligent extraction utility designed to isolate code blocks from Markdown content within a pipeline. It bridges the gap between conversational LLM output (which contains explanations, multiple snippets, and metadata) and shell execution environments by stripping away non-code text. It serves as a human control point and requires human confirmation.

## Synopsis

```bash
<text|stdin> | unfence [LANGUAGE]
```

The optional `[LANGUAGE]` argument allows you to target a specific block type immediately via the command line.

## Description

When an LLM generates a response, it typically wraps code within Markdown fences (e.g., \`\`\`bash). **unfence** scans the input, identifies available fenced blocks, and extracts content for execution or further processing. 

Unlike a simple parser that only finds the first block, **unfence** is context-aware:
* **Adaptive Extraction:** If no language is provided and only one block exists, it extracts it directly (with an interactive safety prompt if piped). If multiple blocks exist, it enters **Selection Mode**. It also performs basic language inference from shebangs within the code block if a fence lacks a specific language tag (detecting `bash` or `python`).
* **Language Sniping:** Providing a language argument (e.g., `unfence python`) filters the available blocks to those matching that specific language tag. 
* **Auto-answer & Cache Integration:** If the input begins with the pipeline magic header (`Content-Type: application/x-llm-history+json`), it automatically invokes the `answer` command to resolve the conversation state into plain text before attempting extraction. Because this uses the Answer caching mechanism, subsequent extractions of identical prompts are instantaneous and do not require new API calls.
* **Pipeline Safety Gate:** To prevent accidental execution of dangerous code in a pipeline, it provides an interactive safety gate via `/dev/tty` whenever its output is being redirected or when multiple choices are available. This ensures that the prompt does not corrupt your data stream (`stdout`).

## Input Modes

The behavior of `unfence` depends on whether it receives structured history or raw text:

| Condition | Logic | Resulting Content |
|-----------|-------|-------------------|
| **Piped (JSON History)** | Reads a `PIPELINE_MAGIC_HEADER`. Invokes `answer` to resolve the turn, then parses resulting text. | A stream of plain-text Markdown blocks extracted from the assistant's message. |
| **Piped (Plain Text)** | Scans raw incoming text for Markdown code fences. | The content contained within those identified fences. |

## Interactive Modes

### 1. Selection Mode (Multiple Blocks)
If your input contains several different code blocks and you run `unfence` without a target language, the script will prompt you to choose which one to extract:
* **By Index:** Enter the number of the block (e.g., `1`, `2`).
* **By Language:** Enter the name of a language present in the list (e.g., `bash`, `python`) to filter down further. If the name matches more than one block you are asked to disambiguate by number.
* **Cancel:** `q`, `quit`, or `n`.

### 2. Targeted Mode (`unfence <lang>`)
If you run `unfence python`, the script skips general selection and attempts to find all blocks matching that tag:
* **No Match:** It exits 1 with `No code block matching '<lang>' found.`
* **One Match:** It identifies that specific block and prompts for confirmation (if piped/redirected).
* **Multiple Matches:** It asks which of the matching indices you wish to extract via an interactive prompt (cancel with `q`/`quit`).

## Pipeline Safety Gate

To prevent the accidental execution of incorrect or dangerous code in a pipeline, `unfence` provides a safety gate whenever:
1. Its output is being redirected (e.g., using `>`, `|`, or when running in non-interactive shells).
2. Multiple blocks are detected, requiring user selection to resolve ambiguity.

**The Workflow:**
* **Preview:** The whole resolved input (not just the extracted block) is displayed to **stderr** via a pager so that it does not interfere with the pipe. Pager priority: `$PIPETEST_PAGER` $\rightarrow$ `batcat --style=numbers,grid` $\rightarrow$ `bat --style=numbers,grid` $\rightarrow$ `cat`.
* **Confirmation Prompt:** You are prompted in your terminal (reading from `/dev/tty`), with the exact wording depending on the mode:
    * single, untargeted block: `🤖 Proceed? (y/N): `
    * single targeted match: `🤖 Found targeted block (<lang>). Proceed with this command? (y/N): `
    * several blocks: `🤖 Found N code blocks. Extract which? (e.g., bash, python, 1, 2, ..., n, q): `

  This prompt appears on your screen but is *not* sent to the next command in the pipeline.
* **Decision:** 
    * **`y`** (or a block number / unambiguous language name at a selection prompt): The selected content is sent to `stdout` for the next command.
    * **Any other key**: The process prints `🚫 cancelled by user - output discarded` to `stderr` and exits 1, preventing execution of potentially incorrect code.

**No TTY?** If `/dev/tty` is unavailable — non-interactive shells, CI runners, containers, or bare shells with no controlling terminal — the gate cannot be answered. The script fails closed at the prompt rather than silently extracting and emitting code. This is the gate working as designed, not a bug. There is no flag or environment variable that disables it.

## Exit Codes

| Code | Meaning |
|------|---------|
| 0 | A block was extracted and written to stdout |
| 1 | Cancelled at the confirmation/selection prompt, no block matched the requested language, or `answer` failed to resolve the magic header |
| 2 | No fenced code block found in the input (`⚠️ WARN ... No fenced code block found`) |

## Scripted, CI & Automated Use

`unfence` is a **human control gate**. It has no non-interactive mode and no `--yes` flag: every piped or redirected extraction is confirmed by a human at `/dev/tty`. There is nothing to opt in to, because opting out is deliberately not offered.

- **Do not use `unfence` as a scripted or CI extractor.** For deterministic, non-interactive extraction (scripts, pipelines, CI), the documented path is [toolex](https://github.com/leighklotz/toolex). Automatic extraction is a user choice and is performed there, outside this tool.
- **Do not expect a TTY-free bypass.** There is no `--yes`/`--no-confirm`/`-y` flag and no `UNFENCE_YES`/`UNFENCE_NO_CONFIRM` environment variable; the only gate-skipping is done in your own script by choosing toolex instead of unfence.
- **Choosing toolex is the opt-in.** When your pipeline needs to run end-to-end without a human in the loop, invoke toolex explicitly (see the README and `doc/commands/` for how that integrates with the harness). `unfence` stays out of that path.

## Examples

**1. Targeted Extraction (The "Language Sniper")**
If an LLM provides a Bash setup script followed by a Python test script, you can pick only the Python part:
```bash
# This will prompt which python block to use if multiple exist
ask "Write a bash setup and a python validator" | unfence python # -> (Wait for selection)
```

**2. Direct Execution (The "Code-to-Shell" Pattern)**
Extract a shell script from an LLM response and run it immediately:
```bash
# This will trigger the safety prompt via stderr before `bash` executes on stdout
ask "Write a script to list all running processes" | unfence | bash
```

**3. Handling Multiple Blocks Interactively**
If you pipe multiple blocks without specifying a language, the tool guides you through selection:
```bash
# The user is prompted to select by number or language name in their terminal
ask "Give me three different ways to list files in bash" | unfence | bash
```

**4. Cleaning Output for Tools (Redirection)**
Use it mid-pipeline to isolate code from a long conversational response before saving it to a file:
```bash
# The extraction will resolve the JSON, show the preview on stderr, and save only the script to main.py
ask "Write a C++ program that prints Hello World" | unfence > main.cpp && g++ main.cpp -o hello && ./hello
