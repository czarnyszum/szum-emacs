# AGENTS.md

These rules apply to all repository changes. Exceptions require explicit user approval.

## Scope and compatibility

- Implement only the requested change. Avoid unrelated edits and style churn.
- Support GNU Emacs 27.1. Use only APIs available in that release. Do not use `string-replace`, `string-search`, `length=`, `ensure-list`, `file-name-concat`, `pos-bol`, `plistp`, or `replace-region-contents`.

## Implementation

- Keep provider differences, transport, wire formats, and response parsing in `szum-llm`. Plugins must call the core, not implement HTTP or JSON handling.
- Keep wire-format vocabulary in `szum-llm.el`: request field names (`reasoning_effort`, `thinking`, `output_config`, `max_tokens`), stop-reason values and response block shapes must not appear in another `lisp/` file. Test stubs may simulate wire bodies.
- Assemble prompts only with `szum-prompt` and run commands only with `szum-transform`. A new command supplies a task plist to `szum-transform-run`; it must not re-implement target resolution, pending bookkeeping, the stale guard, the result buffer or buffer edits.
- Capture the target span with `szum-transform-span-markers` before any prompt, and pass those markers to `szum-transform-run`. Resolving the span after a prompt can send and replace a different region. Instrument requests target pins instead: resolve the pin ids before the prompt.
- Budget every request through `szum-llm-request-budget` with the assembled system prompt. The invariant is `granted = min(ceiling, context-room)` on every route: always request the maximum the route accepts, never omit the response cap, and never lower it to an estimate. Pass the assembled user message from the prompt plan (`(plist-get plan :user)`), not the raw selection, so an instructions block or record framing counts against the context window. A truncated reply is shown in `*szum-transform result*` and never applied; do not add a retry or a larger follow-up request.
- Select reasoning interactively with `szum-llm-select-reasoning`, thread the level as an argument exactly like the model, and apply it to a spec with `szum-llm-with-reasoning`; the runner must not read a reasoning global. Never hardcode a level or assume `max`; a model without levels gets none.
- Obtain secrets through `szum-llm-require-secret`. Never print, log, echo, quote, URL-encode, or pass a secret as a process argument.
- Edit buffers only through `szum-transform-replace-span` or `szum-transform-replace-spans`. Change only the intended span. Never call `delete-region` outside `atomic-change-group`.
- The instruments edit user buffers only through `szum-transform-replace-spans`, called by `szum-patch-apply-reply` after it has validated the whole reply: validate everything first, then make one atomic apply per buffer. `szum-transform-replace-spans` is atomic only within a buffer; there is no cross-buffer transaction, so a failure between two buffers is possible once applying starts, even though validation has already ruled out protocol errors. Pins are session-only overlays in their source buffers: read a pin's buffer, span and text from its overlay at the moment of use, never from a cached position or text, and never save a pinboard to disk. The draft buffer is read-only because it is generated; its only exemption is a narrow `(let ((buffer-read-only nil)) ...)` around the `szum-transform-run` call.
- For a refine or fill request, the whole named set is passed to `szum-patch-apply-reply` and validation covers it up front: every named goal must resolve and, for fill, have a hole line. Every goal the reply names is checked against its send-time snapshot; for a fill, every block and every `impossible` entry must target a hole line recorded at send, and a line may not be both edited and reported impossible. A block or `impossible` entry on any goal outside the named set refuses the whole reply.
- For a solve request, every named goal pin must span whole lines (start at a line beginning; end at the start of a line, immediately before `\n` or a full `\r\n`, or at EOF); instrument and reply validation refuse a misaligned pin, and the target list covers every active goal of every named goal pin, identified by pin and `szumSpec` line (or whole pin when markerless). Every target pin is checked against its send-time snapshot; every active target must be answered exactly once, and the whole reply is refused before any edit on a missing, extra, duplicate or malformed result, wrong field/type/count, duplicate JSON object key, `code` target after a `decompose` target in the same pin (by target line order), or output line (code, spec, reason or fix) exactly `szumSpec` or `szumDenial`. `code` removes a marked `szumSpec` header and `decompose` writes 2-5 child `szumSpec` blocks; in a marked pin both replace the marker and body through the last non-blank line, leaving trailing blank separators, and `deny` keeps the target text and inserts a blank line and `szumDenial` block before those separators; on a whole-pin target `code` and `decompose` replace the whole pin and `deny` appends. A goal pin with no active goals left after apply is converted to context.
- Use the canonical marker spellings `szumHole`, `szumSpec` and `szumDenial`; only Elisp symbol names use the hyphenated package prefix (`szum-hole-*`, `szum-spec-*`).
- Enable lexical binding in new Lisp files. Prefix package-defined global symbols with the package name; use `--` for private names.

## Documentation

- Document user behavior and setup in `README.md`, function contracts in docstrings, and agent rules in `AGENTS.md`. State each fact once. Link rather than repeat.
- Update the owning text in the same change as the behavior it describes. A change with missing, stale, or duplicated documentation is incomplete.
- Keep the shortest complete explanation. Omit promotion, hedging, metaphors, and filler. Comments must explain why; remove comments that paraphrase code.
- Do not add changelogs, history files, task lists, roadmaps, notes, progress logs, metrics, or dashboards. Use Git for history and tests for status.

## Verification and handoff

- Reproduce reported defects before editing. If a claim is false, give the evidence. If it remains unverified, label it suspected. For a confirmed defect, fix the cause and add the regression test that would have caught it.
- Add or update an ERT test for every behavior change. Tests must run offline. Stub `szum-llm-http-function` for HTTP calls.
- Add a new suite as `test/szum-<module>-tests.el`; `test/run-tests.el` discovers it. Do not edit the runner to register tests.
- When catalog inputs change, run `make catalog` and include the resulting `lisp/szum-llm-catalog.el` in the change. It is a tracked build input, not documentation. Never edit it by hand.
- Run `make test` and `make compile` before reporting completion. Tests must pass and compilation must produce no warnings. If either check fails or cannot run, report the blocker rather than claiming completion.
- Do not commit, push, tag, or create a branch unless asked. Preserve existing user changes. Leave no temporary artifacts, including `*.bak`, `*.orig`, debug scripts, captured responses, or temporary fixtures.
- Report only findings, changes, and verification. Distinguish confirmed findings from suspected ones. Name the commands run and quote their output without exposing secrets.
