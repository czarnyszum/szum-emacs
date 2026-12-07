# AGENTS.md

These rules apply to all repository changes. Exceptions require explicit user approval.

## Scope and compatibility

- Implement only the requested change. Avoid unrelated edits and style churn.
- Support GNU Emacs 27.1. Use only APIs available in that release. Do not use `string-replace`, `string-search`, `length=`, `ensure-list`, `file-name-concat`, `pos-bol`, `plistp`, or `replace-region-contents`.
- Add no dependencies. The bundled libraries `seq`, `subr-x`, `json`, and `cl-lib` are available; require the libraries you use. `curl` is the only external program allowed at runtime.

## Implementation

- Keep provider differences, transport, wire formats, and response parsing in `szum-llm`. Plugins must call the core, not implement HTTP or JSON handling.
- Obtain secrets through `szum-llm-require-secret`. Never print, log, echo, quote, URL-encode, or pass a secret as a process argument.
- Use the existing atomic apply path for buffer edits. Change only the intended span. Never call `delete-region` outside `atomic-change-group`.
- Enable lexical binding in new Lisp files. Prefix package-defined global symbols with the package name; use `--` for private names.

## Documentation

- Document user behavior and setup in `README.md`, function contracts in docstrings, and agent rules in `AGENTS.md`. State each fact once. Link rather than repeat.
- Update the owning text in the same change as the behavior it describes. A change with missing, stale, or duplicated documentation is incomplete.
- Keep the shortest complete explanation. Omit promotion, hedging, metaphors, and filler. Comments must explain why; remove comments that paraphrase code.
- Do not add changelogs, history files, task lists, roadmaps, notes, progress logs, metrics, or dashboards. Use Git for history and tests for status.

## Verification and handoff

- Reproduce reported defects before editing. If a claim is false, give the evidence. If it remains unverified, label it suspected. For a confirmed defect, fix the cause and add the regression test that would have caught it.
- Add or update an ERT test for every behavior change. Tests must run offline. Stub `szum-llm-http-function` for HTTP calls.
- When catalog inputs change, run `make catalog` and include the resulting `lisp/szum-llm-catalog.el` in the change. It is a tracked build input, not documentation. Never edit it by hand.
- Run `make test` and `make compile` before reporting completion. Tests must pass and compilation must produce no warnings. If either check fails or cannot run, report the blocker rather than claiming completion.
- Do not commit, push, tag, or create a branch unless asked. Preserve existing user changes. Leave no temporary artifacts, including `*.bak`, `*.orig`, debug scripts, captured responses, or temporary fixtures.
- Report only findings, changes, and verification. Distinguish confirmed findings from suspected ones. Name the commands run and quote their output without exposing secrets.
