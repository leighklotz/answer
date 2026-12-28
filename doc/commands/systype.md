# systype

**`systype`** is a system information utility designed to provide basic software metadata as part of an `answer` pipeline. It emits a Markdown-formatted description of the host system that can be piped directly into `ask`, `help`, or `bx` for grounded LLM reasoning.

## Synopsis

```bash
systype
```

`systype` takes no options or arguments.

## Description

When executed, `systype` prints a self-documenting Markdown block suitable for ingestion by the Answer toolchain:

* A header `# Description of this system:`
* An opening Markdown code fence ```` ```bash ````
* The literal prompt `$ uname -a` followed by the live output of `uname -a`
* The contents of `/etc/os-release` with lines matching `^[A-Z_]+_URL="http` removed via `egrep -v`
* A closing Markdown code fence ```` ``` ````

The output is intentionally formatted as a bash fenced block so that downstream tools such as `lx`, `help` and `ask` treat the system data as structured context rather than raw text.

A `$COMPUTER_ICON` status icon is printed to **stderr** before the Markdown block, and after `uname -a` an `emit_icon_tooltip` call emits the same icon on **stderr** with the mouseover tooltip text `$(uname -sr)...`. These terminal cues do not interfere with the piped `stdout` stream.

## Output format

```markdown
# Description of this system:
```bash
$ uname -a
<uname -a output>
<filtered /etc/os-release output>
```
```

## Examples

**System context for a question**

```bash
$ systype | ask "how do I find which package owns /usr/bin/env"
```

**Combined hardware/software profiling**

```bash
$ systype | help "summarize my OS and kernel"
```

**Passing system info to a multi-turn pipeline**

```bash
$ systype | ask "what is my current distribution?" | ask "what is the default package manager for it?"
