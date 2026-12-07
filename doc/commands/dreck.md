# dreck

**`dreck`** is a comparison utility for auditing LLM rewrites. It performs a rigorous side-by-side analysis of two versions of a file — typically an original source and a rewritten version produced by an LLM — and reports on conversational boilerplate, lazy elisions, and substantive quality changes.

The command ingests the two inputs with `lx` and runs them through `ask` with a fixed comparison system prompt. It is intended for detecting "LLM dreck": unnecessary conversational intro/outro or boilerplate in the second file, and for ensuring no critical content from the first file was omitted, summarized away, or truncated.

## Synopsis

```bash
dreck [FILE1 FILE2] [-- [EXTRA_PROMPT...]]
```

If `FILE1` and `FILE2` are supplied, they are ingested via `lx` and piped to `ask`. 
If no files are supplied (e.g., when reading from a pipeline), it compares two entities arriving on stdin — e.g., the output of an existing command or any other stream — using the same comparison logic.

The `--` separator is used to pass additional user prompt words that are appended to the built-in comparison prompt via `ask`.

## Description

`dreck` sources `env.sh` and `logging.sh`, then sources `commands/hx-bootstrap.sh` and runs `hx core` so the rest of the toolchain is on `PATH`.

If two positional arguments are provided, it first performs an equality check using `cmp --quiet`; if the files are identical, it prints `Files are identical.` and exits immediately without triggering an LLM inference. If they differ, it checks whether the second file starts with a Markdown code fence (``` ``` ```) or an `lx` file header (`# file `); if so, it prints the reason and exits with status 11 or 12 respectively. Otherwise, it proceeds to comparison.

The fixed prompt used for every comparison is:

> Perform a rigorous comparison between these two files.
> 0) If the file is JSON, empty, binary data, etc. report that fact and stop immediately.
> 1) Detect any 'LLM dreck' in the second file (unnecessary conversational intro/outro or boilerplate).
> 2) Check for lazy elisions—ensure no critical content from the first file was omitted, summarized away, or truncated in the second version.
> 3) Conclude if the changes represent a substantive improvement in quality and completeness.

Words supplied after `--` on the command line are collected into `USER_PROMPT` and appended to the base prompt before the `ask` call.

When two positional arguments are present:

```bash
lx "$1" "$2" | ask "$@" "$PROMPT"
```

When no files are given the pipeline is:

```bash
ask "$@" "$PROMPT"
```

In both cases `$PROMPT` already includes the user-supplied extension (if any). Note that `"$@"` is forwarded verbatim, so all arguments — including the `--` separator and the extra prompt words — are also visible to `ask`.

## Input Modes

| Condition | Behaviour |
|-----------|-----------|
| `dreck FILE1 FILE2` | Ingests both files with `lx` and compares them. |
| `dreck FILE1 FILE2 -- EXTRA...` | Same as above, with additional prompt words appended to the comparison prompt. |
| `dreck` with piped input | Compares two entities arriving on stdin (e.g., a single block of text from an LLM or the output of a command) and passes them through `ask`. |
| `dreck -- EXTRA...` with piped input | Same as above with an extra user prompt extension appended to the comparison prompt. |



## Examples


**Compare two files**

```bash
$ dreck original.md rewritten.md
$ dreck file1.txt file2.txt
$ lx file1.txt file2.txt | dreck
```

**Compare two files with an additional instruction**
```bash
$ dreck original.md rewritten.md -- "Focus on factual accuracy and citation preservation"
$ lx file1.txt file2.txt | dreck -- "Please emphasize the technical accuracy of the summary."
```

**Compare pipeline inputs**

```bash
# Comparing a single stream of text/diffs against the comparison prompt
$ git diff -U10 file1.md file2.md | dreck -- "Highlight any missing code blocks"
```

**Comparing Git Versions**

Use the git context command `gx` to use dreck to compare the current working-tree version of a file with the version in `HEAD`:

```
$ gx start-llama-server.sh | dreck
$ gx start-llama-server.sh | dreck -- "Highlight any missing code blocks"
```

## Exit Codes

| Code | Meaning |
| :--- | :--- |
| **0** | Comparison completed and reported. |
| **10** | The two files are identical; no inference was run. |
| **11** | The second file starts with a Markdown code fence; not going further. |
| **12** | The second file looks like it starts with an `lx` file header; not going further. |

