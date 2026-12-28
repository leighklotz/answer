# Evaluation (`dreck` and `drift`)

## `dreck`

Compare A to B in the absence of ground truth or constraints. Useful for comparing newly-generated `hallux` pipeline output in coding, documentation, or analysis tasks.

`dreck` uses a lightweight model-as-judge comparison to:

- Detect “LLM dreck”: unnecessary conversational introductions/outros, boilerplate, or filler.
- Detect lazy elisions: critical content from A omitted, summarized away, or truncated in B.
- Check whether the changes represent a substantive improvement in quality and completeness.
- Report JSON, empty, binary, or other non-text input and stop immediately.

Without ground truth or additional coding context, factual and code-bug detection is limited; use `drift` when constraints or reference values are available.

Usage:

```bash
dreck [fn1] [fn2] -- "additional prompt words"
dreck [fn1] [fn2]
dreck # (interactive/piped input, e.g. git diff or lx output)
```

With file arguments, `dreck` skips identical files (exit 10), candidates starting with a code fence (exit 11), and candidates starting with an `lx` file header (exit 12). Otherwise, it ingests A and B via `lx` and evaluates them with `ask`. Arguments after `--` are appended to the comparison prompt.

## `drift`

Compare A to B in the presence of ground truth or constraints C, all in context.

Usage:

```bash
$ drift FILE_A FILE_B [CONTEXT_FILE...] [-- [EXTRA_PROMPT...]]
$ cat FILE_A FILE_B [CONTEXT_FILE...] | drift
```

For example:
```bash
$ drift foo.md foo-1.md foo.sh
(gx foo.md; bx cat foo.sh) | drift
```

The constraint-aware evaluator checks:

0. JSON, empty, binary, or non-text input: report that fact and stop immediately.
1. **Dreck:** detect unnecessary conversational intro/outro, boilerplate, or filler in B.
2. **Elision:** verify that no critical content from A was omitted, summarized away, or truncated in B.
3. **Constraint drift:** identify where B violates, contradicts, or fails to satisfy C. Cite the constraint source filename and the offending passage.
4. **Factual/code drift:** when expected test output, API contracts, or reference values are present, identify concrete mismatches such as wrong identifiers, incorrect logic, or missing edge-case handling.
5. **Verdict:** conclude with a summary table of `DRIFTED`, `ACCEPTABLE`, or `NEEDS_REVISION`, listing violations with severity (`critical`, `minor`, or `informational`).

Modes:

- With at least two positional files, the first is A, the second is B, and any remaining files provide context. All files must exist. If A and B are identical, evaluation is skipped.
- With no positional files, stdin must contain a bundled stream, such as output from `lx`. Terminal stdin without arguments is an error.
- With exactly one positional file, the command reports that at least two files are required.
- Arguments after `--` are treated as additional prompt text and prepended to the base prompt.

## hx history (in development)

```
klotz:~/wip/answer👣$ ./bin/commands/history-unfinished-13.sh
📥📥
| Date/Time | Filename | Title | Notes |
|-----------|----------|-------|-------|
︎| 2026-09-14 16:58:40 | bash_history_449081 | llama-server build/start and multi-node SSH session | In progress: user exploring history-unfinished script after llama-server deployment to nodes |
︎| 2026-09-14 18:08:09 | bash_history_194128 | Development of history-unfinished.sh script and git-init.sh fixes | In progress: history-unfinished.sh iterated to v13 with LLM integration bugs; dreck.sh fix uncommitted |
```

## `help-commit`

Commit message generation based on diff.

Could include provenance in the future.
