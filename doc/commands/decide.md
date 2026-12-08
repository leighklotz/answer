# decide

Structured decision gate: schema + state in, typed JSON out.

## Usage

```text
<conversation-json | raw-text> | decide [--tee|--json] [--model M] <schema.json>
<conversation-json | raw-text> | decide [--tee|--json] [--model M] "<intent>" select … option …
```

Single stateless POST to `/v1/systemone` (Jev Structured Decision API). Every
question is evaluated in parallel and in isolation against the same state — no
text generation, nothing to parse.

Stdin is auto-detected:

- magic-header conversation JSON → last assistant message is the state
- plain JSON conversation array → last assistant message is the state
- anything else → the entire stream is the state

The schema can be supplied as a file path or as an inline DSL (same grammar as
`hx schema build`).

## Output

- default: full response JSON on stdout
- `--json`: the answers object only, on stdout
- `--tee`: human summary on stderr, full response JSON on stdout

The `--tee` stdout stream is the raw systemone response JSON with **no**
magic header. It is not an `x-llm-history` stream and must not be piped into
`answer` or `_infer`, whose contract is a JSON array of chat messages.

## Exit codes

0 success, 1 usage/schema/API failure, 2 interrupted.