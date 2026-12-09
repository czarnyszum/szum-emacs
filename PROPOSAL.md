# PROPOSAL

## Problem

Pins are text snapshots at fixed positions. Edits above require a text search;
edits inside make the pin stale. Replies are hunks matched by reproducing source
lines; invisible whitespace rejects correct replies. Both rely on exact text and
on the model.

## Direction

Drop persistence (approved). Pins are session-only live ranges. No disk board.

## Pins

Pin = id, kind, buffer, start marker (insertion-type nil), end marker
(insertion-type t), optional overlay. Kinds: `context` (read-only) and `goal`
(editable), rendered in that order. No `persistent` kind or preamble ordering.

Markers are authoritative; text is read live from the buffer. Board stays in
memory per workspace.

No `.szum/pinboard.eld`, no save/load, no re-anchoring, no text search. A pin dies
with its buffer; a whole-buffer revert invalidates it.

At send, snapshot pin text. If it changed by apply time, discard the reply. Edits
above are allowed and apply at the shifted markers.

## Model output

The model addresses pin/slot IDs and returns replacement content only:

```text
@@ szum replace <pin> [<slot>]
<content>
```

No hunk headers, context lines, or removed lines. Fill uses hole slots; refine
replaces the pin or appends. Validate IDs, targets, and snapshots, then apply to
marker spans atomically.

## Affected tools

Modules:

- `lisp/szum-pinboard.el` — in-memory marker pins; remove save/load, re-anchoring,
  `szum-pin-resolve`, `szum-pin-locate`, `szum-pinboard-clear-cache`, the
  `persistent` kind and its ranking.
- `lisp/szum-instruments.el` — marker pin creation, live validation, text
  snapshots, slot markers, new reply parsing/apply, new request body and
  constitution; retire `szum-pin-context`; rename `szum-pin-region` to `szum-pin`;
  `szum-clear-context` clears only `context`.
- `lisp/szum-draft.el` — render live pin text; context then goals; header and jump
  from markers; no stale text.
- `lisp/szum-patch.el` — replace hunk parser/validator with ID-addressed apply;
  remove `szum-patch-context-lines` and hunk matching.

Commands:

- Renamed: `szum-pin-region` → `szum-pin`.
- Retired: `szum-pin-context`, the `persistent` kind and its rank/order, and
  persistent/preamble mentions in the constitution, consult body, docs, and tests.
- Changed: `szum-insert-goal`, `szum-pin`, `szum-remove-goal`, `szum-unpin`,
  `szum-refine`, `szum-fill`, `szum-consult`, `szum-send`, `szum-clear-goals`
  (keeps context), `szum-clear-context` (context only), `szum-clear-pinboard`.
- Redefined: `szum-clear-stale` (invalid/detached pins only).
- Affected function: `szum-draft-show` (live rendering).

Config:

- Removed: `szum-pinboard-reanchor-radius`, `szum-patch-context-lines`.
- Rewritten: `szum-instruments-constitution` (context/goal only).
- Removed file: `.szum/pinboard.eld`.

Tests:

- Rewrite: `test/szum-instruments-tests.el`, `test/szum-patch-tests.el`,
  `test/szum-test-helpers.el` (no `persistent` fixtures, use `szum-pin`).
- Add: `test/szum-pinboard-tests.el`.

Docs: `README.md`, `AGENTS.md` (rename and context/goal-only).

Unaffected: `szum-transform`, `szum-holes`, `szum-prompt`, `szum-llm`,
`szum-comments`, `szum-comments-region`, `szum-text`.

No ctags/etags/xref, tree-sitter, or durable anchors.
