# decide

**`decide`** is a structured decision gate in the Hallux toolchain. It transforms unstructured text or conversation history into deterministic, typed answers by applying a user-supplied JSON schema against a state via the **Jev Structured Decision API** (`POST /v1/systemone`).

Where `ask` and `help` are conversational and generative (natural-language in, natural-language out), `decide` is extractive and deterministic (schema + context in, typed JSON out). It is the command you reach for when a shell script needs to *branch* on an answer rather than *read* one.

## Synopsis

```
<state> | decide [OPTIONS] <schema_file>
<state> | decide [OPTIONS] "<intent>" select <name> <type> <instructions> [option …] …
```

## Arguments

| Argument | Description |
|----------|-------------|
| `<schema_file>` | Path to a JSON schema file containing a `questions` object. |
| `"<intent>"` + DSL words | Inline schema: the first positional is a human-readable intent (for log messages), and the remaining tokens form the same DSL stream accepted by `hx schema build` (see `doc/commands/schema.md`). |

## Options

| Flag | Long form | Description |
|------|-----------|-------------|
| `-s` | `--schema FILE` | Path to the JSON schema (alternative to the positional argument). Requires a value. |
| `--model STRING` | | Override the decision model (default: `laya-q8_0`, or `$HX_DECISION_MODEL`). Requires a value. |
| `-j` | `--json` | **Data mode.** Emit only the `answers` object on `stdout` — no prose, no headers. Designed for direct piping into `jq` or downstream automation. |
| `-t` | `--tee` | **Observation mode.** Print an icon plus a human-readable summary to `stderr` while passing the full JSON response (prefixed with the pipeline magic header, compact form) through `stdout` for further piping. |
| `-h` | `--help` | Print the usage block to `stderr` and exit **1**. |

**Option order matters.** Parsing stops at the first positional argument, so every flag must come *before* the schema path or the DSL intent: `decide --json schemas/triage.json`, not `decide schemas/triage.json --json` (the latter is reported as unexpected extra arguments and exits **1**). The same applies in DSL mode, and more strongly: once DSL mode is entered, **everything after the intent is forwarded verbatim to `schema.sh build`**, so no `decide` flag may follow the intent at all.

`--tee` and `--json` are mutually exclusive in effect; when both are given, `--tee` wins and `--json` is ignored.

With no flags, `decide` pretty-prints the full response JSON on `stdout` — TTY or not. All chatter (log lines, status icons, the `--tee` summary) goes to `stderr`, so `stdout` is always safe to pipe.

> **Icons.** `decide` emits status icons via `emit_icon_tooltip`. The glyphs are whatever `bin/env.sh` sets in `$DECISION_ICON` and `$TEE_ICON`; they are shown below for illustration only. The second argument to `emit_icon_tooltip` is a **hover tooltip, never printed text** — so `decide`'s icons carry the endpoint URL and the label `decision` without ever writing those strings to `stderr`.

## Input Modes

`decide` auto-detects the shape of its stdin:

| Condition | Detection | State extraction |
|-----------|-----------|------------------|
| **Pipeline JSON history** | First line matches the Hallux magic header (`Content-Type: application/x-llm-history+json`), which is stripped before parsing | If the array ends with an `assistant` message, its `.content` is used as the state. Enables `ask → decide` chaining. |
| **Bare conversation array** | Stdin parses as a JSON array whose **last element carries a `role`** | Same as pipeline history: the trailing `assistant` message `.content` is the state, without needing the magic header. |
| **Raw text** | Anything else — including unparseable input, and a JSON array whose final element has no `role` | The entire stdin stream is the state, used verbatim. Use for piping logs, command output, or `ask --answer`. |

If a conversation array does **not** end with an `assistant` message, `decide` resolves the history through `answer -m` (the same turn-resolution step `answer` performs) and uses the resulting text as the state. A trailing assistant message with no usable string content is an error, not a silent pass-through.

`decide` requires stdin: interactive invocation without a pipe exits **1** with `No stdin detected.` A state that is empty or whitespace-only also exits **1**. The state is sent to the API with leading and trailing **newline characters** stripped (`^\n+` and `\n+$`), inside a request body of `{ model, state, questions }`.

## Decision Schema

The schema file contains a single `questions` object where each key is a question name and each value is a question definition. `decide` validates this up front — a schema with no non-empty `.questions` object fails with exit **1** before any request is made. `hx schema build` (see `doc/commands/schema.md`) is the primary way to author this file:

```json
{
  "questions": {
    "<question_name>": {
      "type": "choice | score | noul",
      "instructions": "Natural-language prompt for the model",
      "criteria": { ... }   // required for choice & score
    }
  }
}
```

### Inline DSL form

Instead of a pre-built schema file, pass the DSL words directly to `decide`:

```bash
echo "user ran sudo; last login 3d ago" \
  | decide "Security Gate" \
      select is_authorized noul "Does user have admin rights?" \
      select risk_level score "Potential threat level" option 'low|medium|high'
```

`decide` detects DSL mode when there are **at least two** positional tokens and the **second** is `select`, `option`, or `options`. It runs `bin/commands/schema.sh build` in a subprocess, captures the resulting schema JSON into a registered temp file, rejects the build if the output is not valid JSON, and proceeds identically to file-mode.

The grammar is identical to `hx schema build` — see
`doc/commands/schema.md` for the full reference, caveats, and examples.

**Caveat:** because the DSL is positional, the intent string must not
itself be a DSL command word, and instruction/description text must not
*begin* with `select`, `option`, or `options` (same restriction as
`hx schema build`).

An intent with **no** DSL words (`decide "My Intent"`) is therefore not DSL mode: the token is treated as a schema path, the file is not found, and the command exits **1**.

### Answer types

| `type` | Response shape | Meaning |
|--------|---------------|---------|
| `noul` | `{ "type": "noul", "noul": 0.87 }` | Probability of "yes" (0 – 1). No criteria needed. |
| `choice` | `{ "type": "choice", "choice": "billing", "probabilities": {…}, "confidence": 0.94 }` | Model picks one key from your `criteria` map. |
| `score` | `{ "type": "score", "score": 0.98, "legend": {…}, "probabilities": {…}, "confidence": 0.91 }` | Model assigns a continuous score; `legend` maps level index → description. `criteria` is an *ordered* array. |

Every response also carries a top-level `usage` object with `input_tokens` and `output_tokens`.

### Schema example (`schemas/triage.json`)

Authored via `hx schema build`:

```bash
hx schema build "Support Ticket Triage" \
  select department choice "Which team should handle this ticket?" \
  option billing "Payment or subscription issues" \
  option technical "Bugs or integration problems" \
  option sales "Pricing or account questions" \
  select urgency score "How critical or time-sensitive is this?" \
  option 'Low – informational, no action needed|Medium – should be addressed within a day|High – blocking, needs same-day response|Critical – revenue-impacting, escalate now' \
  select is_urgent noul "The message conveys urgency or time-sensitivity." \
  > schemas/triage.json
```

which produces:

```json
{
  "questions": {
    "department": {
      "type": "choice",
      "instructions": "Which team should handle this ticket?",
      "criteria": {
        "billing":   "Payment or subscription issues",
        "technical": "Bugs or integration problems",
        "sales":     "Pricing or account questions"
      },
      "probabilities": {}
    },
    "urgency": {
      "type": "score",
      "instructions": "How critical or time-sensitive is this?",
      "criteria": [
        {"level": "Low – informational, no action needed"},
        {"level": "Medium – should be addressed within a day"},
        {"level": "High – blocking, needs same-day response"},
        {"level": "Critical – revenue-impacting, escalate now"}
      ],
      "probabilities": {}
    },
    "is_urgent": {
      "type": "noul",
      "instructions": "The message conveys urgency or time-sensitivity."
    }
  }
}
```

## Output Modes

| Mode | Trigger | `stdout` | `stderr` |
|------|---------|----------|----------|
| **Full response** (default) | no flags | Full response JSON, pretty-printed by `jq` | `decide:` log line (model, question count, state byte length), then `$DECISION_ICON` with the endpoint URL as tooltip |
| **Data** | `--json` / `-j` | The `answers` object only, pretty-printed by `jq` | `$DECISION_ICON` (tooltip: endpoint URL) |
| **Observation** | `--tee` / `-t` | Magic header + **compact** full response JSON (pipeline-ready) | `$DECISION_ICON`, then `$TEE_ICON` (tooltip: `decision`), then one `name: value` line per question |

The `--tee` summary lines are rendered exactly as:

```
<question_name>: noul=<value>
<question_name>: choice=<value> (conf=<confidence>)
<question_name>: score=<value> (conf=<confidence>)
<question_name>: <raw JSON of the value>     # any other shape
```

### Failure handling

`decide` exits **1** in any of these cases, with a diagnostic on `stderr`:

| Failure | `stderr` also contains |
|---------|------------------------|
| Response is not valid JSON | the offending payload, truncated to 200 characters |
| Response carries a **non-null** `.error` member | the `.error` value as compact JSON |
| Response has no usable `answers` object | the response, truncated to 200 characters |
| `curl`/transport failure | the literal line `# request file` followed by the full request body — note this includes your state text, so guard it if the log is shared |

`{"error": null}` is *not* treated as an error; only a truthy/non-null `.error` is.

## Example Workflows

### 1. Intelligent Router — ask → decide

Use a heavy-reasoning `ask` call to summarise messy system state, then classify the summary into structured data your script can act on:

```bash
bx tail -n 20 /var/log/syslog \
  | ask "Summarize the errors you see" --answer \
  | decide --json schemas/triage.json
```

Output (`--json`):

```json
{
  "department": { "type": "choice", "choice": "technical", "probabilities": {"technical":0.91,"billing":0.05,"sales":0.04}, "confidence":0.93 },
  "urgency":    { "type": "score",  "score":0.82, "legend":{…}, "probabilities":{…}, "confidence":0.88 },
  "is_urgent":  { "type": "noul",   "noul": 0.91 }
}
```

To use the output, for example:

```bash
$ bx tail -n 20 /var/log/syslog \
  | ask "Summarize the errors you see" --answer \
  | decide --json schemas/triage.json \
  | jq '.department.choice'
technical
```

Only `technical` reaches `stdout`: in `--json` mode the icon goes to `stderr` and no summary block is printed, so the pipeline stays clean.

### 2. Pipeline Bridge — observe *and* continue

Preview the decision on your terminal while passing the full structured response down a longer pipeline:

```bash
ask "Should this user be allowed to run 'rm -rf'?" \
  | decide --tee schemas/risk.json \
  | jq '.answers.risk.level' \
  | awk '{ if ($1 < 0.5) system("./rollback.sh") }'
```

`stderr` shows the two icons followed by one `name: value` line per question:

```
<DECISION_ICON> <TEE_ICON>
risk: score=0.32 (conf=0.87)
is_urgent: noul=0.74
```

(The first icon's tooltip is the endpoint URL; the second's is the word `decision`. Neither word is printed.)

`stdout` carries the magic-header-prefixed JSON, so any downstream Hallux command can resume the conversation.

### 3. Automated Incident Response

Trigger a PagerDuty-style alert only when `decide` classifies the incident as auth-related *and* urgent. This uses an auth-specific schema whose `category` choice includes `auth`:

```bash
hx schema build "Incident Triage" \
  select category choice "What kind of incident is this?" \
  option auth "Login failures, credential abuse, permission errors" \
  option network "Connectivity or latency problems" \
  option other "Anything else" \
  select is_urgent noul "Is immediate action required?" \
  > schemas/auth-triage.json
```

```bash
cat /var/log/auth.log \
  | ask --answer \
  | decide --json schemas/auth-triage.json \
  | jq -r '
      if (.category.choice == "auth" and .is_urgent.noul > 0.8)
      then "PAGE" else "OK" end' \
  | { read -r verdict; [[ "$verdict" == "PAGE" ]] && curl -X POST "$PAGERDUTY_URL"; }
```

### 4. Git-Commit Quality Gate

Score a diff before merge:

```bash
git diff HEAD~1..HEAD \
  | decide --json schemas/commit-quality.json \
  | jq '.breaks_api.noul' \
  | awk '{ exit ($1 > 0.7) }'   # non-zero exit → CI fails the PR
```

### One-shot DSL decision (no schema file)

Skip the separate `hx schema build` step entirely:

```bash
bx tail -n 20 /var/log/auth.log \
  | ask "Summarize access anomalies" --answer \
  | decide --json "Access Check" \
      select is_anomaly noul "Is there an anomalous access pattern?" \
      select severity score "How severe is the anomaly?" option 'low|medium|high|critical'
```

Note the flag placement: `--json` precedes the intent. `decide --json "Access Check" select … --json` would hand the second `--json` to `schema.sh build`.

This is functionally identical to:

```bash
hx schema build "Access Check" \
  select is_anomaly noul "Is there an anomalous access pattern?" \
  select severity score "How severe is the anomaly?" option 'low|medium|high|critical' \
  > /tmp/access.json
bx tail -n 20 /var/log/auth.log \
  | ask "Summarize access anomalies" --answer \
  | decide --json /tmp/access.json
```

### Another one-shot example

```bash
echo "user 'alice' has role=admin; last sudo 2 min ago" |
  decide "Security Gate" \
        select is_authorized noul "Does user have admin rights?" \
        select risk_level score "Potential threat level" option 'low|medium|high'
```

- `decide` sees `$1 = "Security Gate"`, `$2 = select` → **DSL mode** (and logs `decide: inline DSL schema (intent: Security Gate)`).
- It runs `bin/commands/schema.sh build "Security Gate" select is_authorized noul … select risk_level score … option low|medium|high` as a subprocess, redirecting the subprocess **stdout** into a registered temp file.
- `stderr` from `schema.sh` (progress, `✓ Field 'is_authorized'…`) passes straight through to your terminal; only the JSON is captured.
- The captured file is validated with `jq empty`; invalid JSON aborts with exit **1**.
- `decide` then reads stdin (the state), builds the request, hits the API, and prints the result — exactly as if you had passed a `.json` file.

You can pipe the result into 'help' to get a pretty report:

```bash
echo "user 'alice' has role=admin; last sudo 2 min ago" |
  decide "Security Gate" \
         select is_authorized noul "Does user have admin rights?" \
         select risk_level score "Potential threat level" option 'low|medium|high' |
  help format pretty report
```

## Integration with the Hallux Ecosystem

| Tool | Role with `decide` |
|------|--------------------|
| `ask` | Upstream: produces the free-text state or JSON history that `decide` classifies. Chain with `\|`. |
| `answer` | Internal fallback: when a piped conversation ends on a `user` turn, `decide` shells out to `answer -m` to resolve a trailing assistant response. `answer` must be on `PATH` for that path to work. |
| `hx schema build` | Upstream: authors the `questions`-object schema file (see `doc/commands/schema.md`). Also invoked internally in DSL mode as `bin/commands/schema.sh build`. |
| `lx` | Upstream: stream file contents as context before `ask` or directly before `decide`. |
| `bx` | Upstream: capture command output as structured context for the decision. |
| `unfence` | Downstream: if a later `ask` generates a script based on the decision, `unfence` extracts it for execution. |
| `hx provenance add` | Post-hoc: bookmark a successful `decide` invocation into Git metadata for audit. |

`decide` sources `env.sh`, `logging.sh`, and `functions.sh` from `bin/` (loaded by `hx-bootstrap.sh`), reusing the shared `log_and_exit`, `_mktemp_reg`, `_ensure_workspace`, `_cleanup_run_dir`, `emit_icon_tooltip`, `_infer_request_post`, and the pipeline-header constants. It is **not** an LLM call in the conversational sense — it is a single, stateless POST to the decision endpoint with a fixed schema, so latency and cost are predictable and low.

Temp artefacts (the raw stdin capture, the state file, the request body, and any DSL-built schema) live under the shared workspace created by `_ensure_workspace` and are removed by the `EXIT` trap unless `HX_KEEP_TEMP_FILES` is set.

## Environment Variables

| Variable | Default | Description |
|----------|---------|-------------|
| `HX_DECISION_MODEL` | `laya-q8_0` | Default decision model; overridden by `--model`. |
| `HX_DECIDE_ENDPOINT` | `${VIA_API_CHAT_BASE}/v1/systemone` | Override the decision endpoint. |
| `OPENAI_API_KEY` | _(empty)_ | Sent as `Authorization: Bearer …` when set. Omitted entirely when unset. |

## Exit Codes

| Code | Meaning |
|------|---------|
| `0` | Decision completed; answers emitted. |
| `1` | **Usage error** — `-h`/`--help`, unknown option, option missing its value, no schema given, unexpected extra arguments (i.e. any flag after the first positional); **or** missing/unreadable schema file, invalid DSL build, schema without a non-empty `.questions`, no stdin / interactive invocation, empty or whitespace-only state, history that `answer -m` cannot resolve, API error, or `curl` failure. Usage text or a diagnostic is written to `stderr`. |
| `2` | Interrupted. |

`-h` shares the usage exit path and therefore returns **1**, not 0. Script on the exit status only if you need to distinguish "asked for help" from "real failure"; otherwise treat any non-zero as failure.

## Notes & Gotchas

| Situation | What to do |
|-----------|------------|
| You need plain text (not JSON) in a script | Use `--tee` and read `stderr`, or `--json \| jq -r …`. The no-flag default emits the full response JSON on `stdout`. |
| You put flags after the schema path (`decide schema.json --json`) | Not accepted — option parsing stops at the first positional and the remainder is reported as unexpected extra arguments (exit **1**). Put flags first: `decide --json schema.json`. |
| You put flags after a DSL intent (`decide "Intent" select … --json`) | Also wrong, and worse: those tokens are forwarded to `schema.sh build` as part of the DSL stream. Put flags before the intent. |
| You pass both `--json` and `--tee` | `--tee` wins; `--json` is ignored. `stdout` gets the magic-header-prefixed full response, not the bare `answers` object. |
| You are chaining `ask` → `decide` and `ask` emitted JSON history | No action needed — `decide` auto-detects the magic header and extracts the last assistant message. |
| The history you pipe ends with a `user` message (no trailing assistant turn) | `decide` resolves it via `answer -m` before deciding, so an extra inference call happens. Requires `answer` on `PATH`. |
| You pipe a JSON array whose last element has no `role` | Not treated as a conversation — the raw JSON text becomes the state verbatim. |
| You are piping a bare JSON conversation array (no magic header) | Accepted when the last element carries a `role`; the trailing `assistant` message becomes the state. |
| You are piping raw text (e.g. `cat logfile \| decide …`) | Also fine — the entire stream becomes the state. Just make sure it is non-empty, and avoid starting the stream with the literal pipeline magic-header line, which is stripped as a header. |
| You need a different model | Pass `--model your-model-id`, or export `HX_DECISION_MODEL` in the environment. Default is `laya-q8_0`. |
| Multiple schema files | `decide` accepts exactly one schema per invocation. To combine, merge the JSON objects in a temp file or a second `jq -s 'add'` step upstream. |
| You want to inspect the request that failed | Set `HX_KEEP_TEMP_FILES=1` to keep the workspace, or read the `# request file` dump that `decide` prints on a `curl` failure. |

## Model Reference

Default model: `laya-q8_0` (`$HX_DECISION_MODEL` / `--model` override).
