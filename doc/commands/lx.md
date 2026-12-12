# lx

**`lx`** is the **Context Ingestor** of the Answer framework. It streams target files into a pipeline, automatically wrapping their content in Markdown code fences with appropriate language tags and metadata headers. This ensures that when multiple files are piped into an `ask`, `help`, or `bx` command, they arrive as structured, machine-readable context rather than raw text blocks, allowing the LLM to distinguish between different file contents easily.

## Synopsis

```bash
lx [--line-numbers|-n] [--before=STR] [--after=STR] [files...]
```

`lx` takes file paths as positional arguments and, when standard input is not a TTY, additionally reads file paths from `stdin` (one per line). The two sources are combined, positional arguments first. Ingestion status is reported on `stderr` with `INBOX_ICON` once per file processed, linked to `file://<path>` if the terminal supports hyperlinks.


Note: the usage text printed by `lx --help` is a shortened form that omits `-n` / `--line-numbers`, even though the flag is fully supported.

## Description

**`lx`** automates the preparation of source code, configuration files, and documentation for LLM consumption. By converting raw files into structured Markdown blocks, it solves the problem of "context collision," where an LLM might otherwise confuse multiple input files or fail to identify which programming language is being provided in a large stream.

### Key Features
* **Automatic Language Detection:** Leverages file extensions to determine syntax highlighting tags (e.g., `.py` $\rightarrow$ `python`, `.sh` $\rightarrow$ `bash`). Mapping is performed via an internal extension table with lower-cased keys, so `.PY` and `.py` resolve identically. Extensions not present in the table (or files with no extension) yield an empty tag, producing an untagged fence.
* **Flexible Input Streams:** Supports direct command-line arguments, piping from other commands (`find | lx`), or reading filenames via `stdin`. Positional arguments and `stdin` lines are merged into a single work list; when `stdin` not a TTY (i.e., within a pipeline), names are read line-by-line and empty lines are skipped.
* **Dynamic Placeholders:** Uses `{filename}` and `{language}` placeholders in `--before` to inject real-time metadata into the stream. Escape sequences like `\n` are interpreted via `printf '%b'`.
* **Line Numbers:** Optional `--line-numbers` / `-n` adds line numbers (`cat -n`) to the file contents only; the header and fence lines are never numbered.
* **Markdown Orchestration:** Automatically handles fence opening/closing and provides customizable delimiters using `--before` and `--after`. By default the opening header is a four-backtick fence carrying the language tag, and the closing block is a four-backtick fence followed by a `---` rule. See *Default Delimiters* below.
* **Error Handling:** If a path does not exist, is not a regular file, or is unreadable, `lx` writes an error to `stderr` and exits with status 1, terminating the pipeline. It also exits with status 1 if invoked with no files at all (via arguments or `stdin`).

## Options

| Flag | Long form | Description |
|------|-----------|-------------|
| `-n` | `--line-numbers` | Prepend line numbers to file contents by passing `-n` to `cat`. |
| `--before=STR` | | A custom string to print before each code block. Supports the placeholders `{filename}` and `{language}`, and `\n`-style escapes. Placeholders are expanded only for `--before`. See *Placeholders* below for a worked example. |
| `--after=STR`  | | A custom string to print after each code block. Escapes are interpreted via `printf '%b'`; no placeholders are expanded. Defaults to a standard Markdown close: a four-backtick fence line followed by `---`. |
| `--help`        | | Prints the usage information to `stderr` and exits with status 0. |

Parsing rules:

* Both `--before` and `--after` require the `=` form. A space-separated `--before STR` is **not** recognized and is reported as an unknown option.
* Options must precede the file arguments: the first non-flag argument ends option parsing, and `--` also terminates it. Everything after that point — including strings that look like flags — is treated as a file path.
* An unrecognized option prints `Unknown option: ...` plus the usage message to `stderr` and exits with status 1.
* Repeating `--before` or `--after` keeps the last value; repeating `-n` is idempotent (a single `-n` is passed to `cat`).

### Placeholders (for `--before`)
* `{filename}`: The path/name of the file being processed, exactly as supplied on the command line or `stdin`.
* `{language}`: The detected language tag used for syntax highlighting (empty when the extension is unknown or absent).

Placeholders are expanded only in `--before`. `--after` is printed verbatim apart from backslash escapes.

```bash
# Single-quoted so the shell does not attempt command substitution on the backticks,
# and so \n survives for printf '%b' to expand.
$ lx --before='### File: {filename}\n\n```{language}' script.py | help "Summarize"
```

### Default Delimiters

With no options, each file is emitted as:

```
# file script.py
````python
<file contents>
````
---
```

Concretely, the `--before` default is `# file <path>` + newline + four backticks + language tag + newline, and the `--after` default is four backticks + newline + `---` + newline. Both are passed through `printf '%b'`; the defaults contain no placeholders to expand.

## Default Behavior

If no options are provided, **`lx`** wraps every file in a Markdown block using the current filename and detected language as headers:

```bash
# Example output for script.py (if default settings used):
# file script.py
````python
def hello():
    print("world")
````
---
(Next file...)
```

## Error Handling and Exit Status

| Condition | `stderr` message | Exit |
|-----------|------------------|------|
| Path does not exist | `lx: stat <path>: no such file` | 1 |
| Path is not a regular file (e.g. a directory) | `lx: <path> is not a regular file; skipping` | 1 |
| File is regular but unreadable | `lx: cannot read <path>` | 1 |
| Unrecognized option | `Unknown option: <opt>` + usage | 1 |
| No input at all (no args, and `stdin` is a TTY or zero bytes — e.g. `lx </dev/null`, `find … \| lx` with no matches) | `lx: provide one or more file paths via args or stdin` | 1 |
| `stdin` supplied only blank line(s), or all paths empty (`echo \| lx`, `lx ""`) | *(none)* | 0 |
| `--help` | usage | 0 |

Any failure aborts the entire run: `lx` does not skip a bad file and continue, so downstream commands see no further output. Empty path strings, including blank `stdin` lines, are skipped rather than treated as errors; if *every* supplied path is empty, `lx` produces no output and exits 0. Unterminated final stdin lines are silently dropped.

## Input Modes

| Condition | Behavior | Target |
|-----------|----------|--------|
| **Arguments** | `lx file1.py file2.sh` treats each as a unique source to be wrapped. | Positional files. |
| **Piped (`stdin`)** | When `stdin` is not a TTY, filenames are read one per line (e.g. `find . -name "*.js" \| lx`). Each line is a path to process; empty lines are skipped; any invalid path aborts with status 1. | Filenames via `stdin`. |
| **Both combined** | `lx header.py < files.txt` wraps `header.py` first, then each line of `files.txt`, in that order. | Arguments followed by `stdin`. |

## Examples

**1. Multi-File Context Ingestion**
Stream multiple files into an LLM query to perform cross-file analysis or refactoring.
```bash
$ lx config.yaml database.py logic.sh | help "Explain how these three files interact"
```

**2. Custom Header Injection (Highly Structured)**
Use placeholders to create a professional, highly readable context format for complex code reviews. Quote the value with single quotes so the backticks are literal.
```bash
# Note: options must come before the first positional file argument
$ lx --before='**Source:** `{filename}`\n**Language:** `{language}`\n---\n```{language}' script.py main.js | help "Identify potential bugs"
```

**3. Piping from Shell Utilities**
Use `find` or `grep` to selectively ingest specific files into a pipeline.
```bash
$ find ./src -name "*.go" | lx | ask "Summarize the architecture of this package."
```

**4. Changing Delimiters for File Separation**
`--before` and `--after` replaces the default closing fence and `---` rule entirely; nothing is appended implicitly, so include your own fence if the file content must be closed. These options must come before the file arguments.
```bash
$ lx --before='````\n' --after='````\n\n---\n\n' script.js utils.py | help "Refactor these"
```

**5. Line Numbers**
Include line numbers for easier reference in LLM analysis. Numbering applies to the file contents only, not to the `# file ...` header or the fences.
```bash
$ lx -n src/main.py | help "Find off-by-one errors"
```
