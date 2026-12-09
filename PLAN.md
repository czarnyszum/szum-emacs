# PLAN

This plan redesigns the pinboard/LLM-patch subsystem. It has four parts: pins that live only for the session and are tracked by overlays, a reply protocol where the model addresses lines and sends only what changes, one constitution per request kind, and a smaller set of commands. Every `file:line` reference points at baseline `7e1be1b`. Span rewriting (`szum-text*`, `szum-comments*`) and `szum-llm*` are not touched. `szum-prompt.el` also needs no change: its existing `:constitution`/`:conventions` split (`prompt.el:84-91`) already does what this plan needs.

## 1. Verdicts

| # | Question | Verdict | § |
| --- | --- | --- | --- |
| V1 | Pin substrate | Each pin owns one overlay, and that overlay is its only position state. There are no separate markers. The overlay is created with front-advance nil and rear-advance t. | 2 |
| V2 | Persistence | Delete all of it, including workspace keying. There is one global board, held in memory. | 2.2 |
| V3 | "Stale" | This state no longer exists. Pins that are dead, empty or no longer on a file are dropped, with a message, the next time the board is read. `szum-clear-stale` is retired. | 2.6 |
| V4 | Reply protocol | The model edits lines of a numbered draft through edit blocks. There are three verbs, and every reply must end with `@@ szum end`. No context lines and no echoed source text. | 4 |
| V5 | Snapshot rule | At apply time, compare the text of each edited goal with its text at send time. Context pins and goals the reply does not edit are never compared. | 4.7 |
| V6 | Slot identity | A slot is a line of a named goal that holds a hole at send time. There is no slot registry and there are no slot markers. | 5 |
| V7 | Constitutions | A shared preamble plus one rule block per request kind. They are `defconst`, not `defcustom`. Consult uses no edit protocol. | 6 |
| V8 | Commands | 15 interactive commands become 8. | 7 |
| V9 | Budget | Expected output scales with the text of the named goals only, never with context. | 8 |
| V10 | Draft freshness | The draft is re-rendered at every send, as today. Its header line shows "outdated" based on buffer ticks. No change hooks. | 3.4 |
| V11 | `@@ szum ` sentinel guard | Delete it. The applier never parses the draft. | 3.3 |

## 2. Pin substrate

### 2.1 Structure (`lisp/szum-pinboard.el`)

```elisp
(cl-defstruct (szum-pin (:constructor szum-pin--create) (:copier nil))
  "A pinned span of a file-visiting buffer, alive for this session only."
  (id nil :read-only t)       ; positive integer, never reused
  (kind nil :read-only t)     ; `context' or `goal'
  (overlay nil :read-only t)) ; the only position state
```

Everything else is derived from the overlay at the moment it is read. Nothing is cached:

| Accessor | Definition |
| --- | --- |
| `szum-pin-buffer` | `(overlay-buffer ov)`; nil once the buffer is killed or the overlay is deleted |
| `szum-pin-start` / `szum-pin-end` | `overlay-start` / `overlay-end` |
| `szum-pin-text` | `buffer-substring-no-properties` of start and end, read with the buffer widened |
| `szum-pin-file` | `(buffer-file-name (szum-pin-buffer pin))` (D2) |

Fork: overlay only, or markers plus an overlay? **Overlay only.** In Emacs 27 an overlay's two ends are markers whose insertion types are set by the front-advance and rear-advance flags (`make-overlay` docstring), so a second pair of markers would duplicate them and could fall out of step. One object already gives the buffer, the span, liveness (`overlay-buffer` returns nil after a kill) and the highlight.

### 2.2 Board state, and the ruling on workspaces

```elisp
(defvar szum-pinboard--pins nil "Pins in creation order.")
(defvar szum-pinboard--next-id 1 "Id of the next pin.")
```

**Ruling: workspace keying no longer serves any purpose. Delete it.** It existed to choose where `.szum/pinboard.eld` lives (`pinboard.el:43-49, 95-139`) and to cache boards per directory (`:71-72, 154-171`). Now that nothing is written to disk, all it still does is partition pins. That partition is the reason the single `*szum draft*` has to drop the stored request whenever another workspace's board takes over (`instruments.el:338-351`). It is also the reason for the foreign-workspace fixture and test (`instruments-tests.el:119-134, 482-496`). With global ids, `szum-send` from any buffer is correct by construction, so the warning comment at `instruments.el:735-737` can go.

Symbols deleted in Phase 2 by this ruling, with their callers:

- `szum-pinboard-markers`
- `--parent-directory`, `--dominant-directory`, `--start-directory`, `--normalize-workspace`, `--file`
- `szum-pinboard-workspace`: callers `instruments.el:344`, `draft.el:245`, `patch.el:966-967`
- `szum-pinboard-for-workspace`: caller `instruments.el:183`
- `szum-pinboard-current`: callers `instruments.el:184, 412` and the test fixtures
- `szum-pinboard--cache`
- `szum-pinboard-clear-cache`: callers `instruments-tests.el:70`, `patch-tests.el:28-36`
- the `szum-pinboard` struct (`:78-85`)
- `szum-draft--workspace` and its uses (`draft.el:65-67, 243-246, 261-263, 349-350`)

### 2.3 Overlay properties

Each overlay is created with `(make-overlay beg end nil nil t)`.

| Property | Value | Reason |
| --- | --- | --- |
| front-advance / rear-advance (4th and 5th arguments) | nil / t | Text inserted at either edge joins the pin (I2) |
| `szum-pin` | the pin id | `szum-pinboard-at` finds it through `get-char-property` |
| `face` | `szum-pin-goal` or `szum-pin-context` | Makes the pin's extent visible, including the growth case (row 10 below) |
| `help-echo` | `"szum pin 3 (goal)"` | Identifies the pin under the mouse |
| `evaporate` | not set | An apply that replaces every line of a pin empties it for a moment between `delete-region` and `insert` (`transform.el:348-350`). With evaporate set, the overlay would be deleted at that moment and the pin lost. |
| `priority` | not set | The region and isearch highlights draw on top of it |
| `modification-hooks`, read-only | none | Editing inside a pin must just work; failure mode 1 is exactly this case |

There is no overlay per slot and no overlay per hole (§5).

Faces, added to `szum-pinboard.el`:

```elisp
(defface szum-pin-goal
  '((((background dark)) :background "#1e3323") (t :background "#e8f4e8"))
  "Face of goal pins in source buffers." :group 'szum-pinboard)
(defface szum-pin-context
  '((((background dark)) :background "#262630") (t :background "#efeff4"))
  "Face of context pins in source buffers." :group 'szum-pinboard)
```

### 2.4 Invariants

| Id | Invariant | Enforced by |
| --- | --- | --- |
| I1 | The pin's buffer is live, visits a file, and is not indirect (`buffer-base-buffer` is nil) | `szum-pinboard-add` checks all three. `--prune` re-checks liveness and the file. |
| I2 | Front-advance nil, rear-advance t | `szum-pinboard-add` |
| I3 | Two pins in the same buffer never overlap and never touch. Each pin is treated as a closed interval, so `(and (<= s1 e2) (<= s2 e1))` is a conflict. | Checked for every pin at creation. Checked for each named goal at send (`user-error`) and at apply (`error`), using `szum-pinboard-neighbour`. |
| I4 | A pin is never empty | `--prune` |
| I5 | Ids come from a session counter and are never reused. Pins render context first, then goals, each group in id order. | `szum-pinboard-pins` |
| I6 | Nothing about a pin is written to disk, and no field caches text or position | Structure |

Why I3 is strict about touching: when pin A ends where pin B starts, A's end is rear-advance t and B's start is front-advance nil. Text inserted at that shared position then joins both pins. That includes an `insert` block applied to B's line 0, which A would absorb. Leaving one character between pins rules this out structurally, and the user pays only one unselected character.

### 2.5 What happens to the overlay on each event

| Event | Effect on the overlay | Code required |
| --- | --- | --- |
| Edit above the pin | Both ends shift | None |
| Edit inside the pin | The end shifts; the pin holds the edited text | None |
| Insertion exactly at the start or end | The text joins the pin, as with `szum-transform-span-markers` spans (`transform.el:55-66`, `README.md:591-594`) | None; the README says so |
| Deletion over part of the pin | The pin shrinks to the text that survives | None |
| Deletion over the whole pin | The pin is empty | `--prune` drops it |
| Apply to the pin's own span: one `delete-region` + `insert` per edit inside `atomic-change-group` (`transform.el:341-350`) | Edit at the start: the start stays before the inserted text. Edit at the end: the end moves past it. Interior edit: the end shifts. In every case the pin wraps the result. | None; Phase 2 test `szum-pinboard-test-apply-rewraps` proves it |
| Apply to a neighbouring pin | Cannot affect this pin: edits lie inside the edited goal, and I3 keeps a gap | The I3 check |
| `atomic-change-group` rollback | Undoing the insert, then the delete, restores the text, and the nil/t ends wrap it again | None; test |
| `undo` of an apply | Same as rollback | None; test |
| Another command rewrites a region that contains the pin (wholesale path, `transform.el:319-321`) | The pin collapses to the region start, then wraps the whole insertion, so it grows | None; the face makes it visible (R7) |
| `revert-buffer`, including auto-revert | `insert-file-contents` with REPLACE swaps out a changed middle region, and a pin inside it would end up wrapping arbitrary text. This is inferred, and the design does not rely on it. | `szum-pinboard--before-revert` |
| `kill-buffer` | The overlay detaches (`overlay-buffer` returns nil) | `--prune` |
| The buffer stops visiting a file | Breaks I1 | `--prune` |
| Major-mode change | The overlay survives `kill-all-local-variables` | None |
| Narrowing | Positions are absolute | Readers widen |
| Emacs exits | Every pin is lost | None; the README says so |

The only explicit code needed for re-establishing pins is the revert handler and pruning. No marker is reset after an apply.

### 2.6 Pruning and revert

`szum-pinboard--prune` runs first in `szum-pinboard-pins`, `-goals`, `-find`, `-at` and `-add`. It drops every pin whose buffer is dead, whose buffer no longer visits a file, or whose span is empty. It calls `delete-overlay` on each and messages once per pin:

```
szum-pinboard: dropped pin 3 (goal): buffer killed
szum-pinboard: dropped pin 3 (goal): buffer no longer visits a file
szum-pinboard: dropped pin 3 (goal): its text was deleted
```

At load time, `szum-pinboard.el` runs `(add-hook 'before-revert-hook #'szum-pinboard--before-revert)`. That hook runs only after the user has confirmed the revert (`revert-buffer--default`). It removes every pin of the current buffer and messages:

```
szum-pinboard: removed 2 pins of main.el (buffer reverted)
```

The hook is global, so nothing has to survive a mode change as a buffer-local hook. If the buffer has no pins, the function does nothing.

### 2.7 What "stale" means now

A pin cannot drift, because its overlay moves with the text. Only four conditions remain, and none of them is a stored flag:

| Condition | Detected | Consequence |
| --- | --- | --- |
| Buffer killed, no longer visiting a file, or pin emptied | `--prune` | The pin is dropped automatically |
| A named goal touches or overlaps another pin (I3) | Send and apply | Only that request is refused, and the message names both pins |
| A named goal's text changed between send and apply | Apply (§4.7) | Only that reply is refused |
| A pin's buffer is read-only | Send, for refine and fill | Only that request is refused |

No condition blocks the whole board. `szum-instruments--check-no-stale` (`instruments.el:321-328`, called at `:556`) is deleted. Nothing is left for `szum-clear-stale` to clear, so it is retired (§7).

### 2.8 Public API of `szum-pinboard.el` after Phase 2 (about 170 lines, down from 585)

| Symbol | Contract |
| --- | --- |
| `szum-pinboard-add (kind beg end)` | Pin BEG..END of the current buffer and return the new pin. Signals `user-error` with exactly one of: `"szum-pinboard: unknown pin kind %s"`, `"szum-pinboard: pins need a buffer visiting a file"`, `"szum-pinboard: pins cannot be taken from an indirect buffer"`, `"szum-pinboard: the pinned region is blank"`, `"szum-pinboard: the region overlaps or touches pin %d; leave a character between pins"`. Writes nothing to disk. |
| `szum-pinboard-remove (pin)` | `delete-overlay`, then remove the pin from the list |
| `szum-pinboard-pins ()` / `szum-pinboard-goals ()` | Prune, then return pins in I5 order |
| `szum-pinboard-find (id)` | The pin with this id, or nil |
| `szum-pinboard-at (pos)` | The pin covering POS in the current buffer, or nil |
| `szum-pinboard-neighbour (pin)` | The first other pin that conflicts with PIN under I3, or nil |
| `szum-pinboard-description (pin)` | `"3 goal main.el:40-52 — (defun parse-header (s)"`, using real line numbers from `line-number-at-pos` on the widened buffer. This replaces the offset-as-line display bug at `draft.el:118-126` and `pinboard.el:564-582`. |

```elisp
(defun szum-pinboard--reset ()
  "Discard every pin and restart the id counter.  Messages nothing."
  (mapc (lambda (pin) (delete-overlay (szum-pin-overlay pin))) szum-pinboard--pins)
  (setq szum-pinboard--pins nil szum-pinboard--next-id 1))
```

Test suites call it in cleanup in place of `szum-pinboard-clear-cache` (`instruments-tests.el:70`, `patch-tests.el:35`).

`(require 'elisp-mode)` and `(require 'pp)` (`pinboard.el:34-35`) are deleted along with persistence.

### 2.9 Substrate fork: overlay-only vs markers + overlay

**Status: accepted.**

The user asked for markers with overlays. What ships is overlay-only. An overlay's two ends *are* markers — its insertion types are set by the `front-advance`/`rear-advance` arguments to `make-overlay` — so a second marker pair would duplicate state with nothing to gain: text edits move both under identical rules and they can never disagree.

The rejected alternative, recorded for the file: a marker pair for position plus an overlay as a view, costing two slots, a `--sync-overlay` repair function called from `--prune` and after every apply, two `set-marker` calls in `-remove`, and one extra test. Nothing in the design depends on which was chosen; §2.1, §2.3, §2.5 and §2.8 read the same under either.

For when a package clears every overlay in sight: §10 R8.

### 2.10 Accepted expressiveness loss (I3)

**Approved.** I3's no-overlap-no-touch rule forbids nesting a goal pin inside a context pin — pinning `parse-header` as context and one statement inside it as goal is refused with `"the region overlaps or touches pin 2; leave a character between pins"`. The current code allows that nesting (`pinboard.el:524-532` only refuses stored-`pos` overlap in the same file, so a nested goal passes), and the README must state the loss.

Why: two pins over the same text make every edit's owner ambiguous, which is why `szum-patch--check-cross-pin-overlap` (`patch.el:652-702`) exists today. The workaround is to pin the inner statement as a goal and drop the outer context pin, or pin the outer function as a goal.

### 2.11 One location format (`szum-pinboard.el`)

```elisp
(defconst szum-pinboard--description-format "%d %s %s — %s"
  "Format of `szum-pinboard-description': id, kind, location, summary.")

(defun szum-pinboard-location (pin)
  "Return \"main.el:40-52\" for PIN: base name and 1-based line range.")
```

- **Base name**: `(file-name-nondirectory (szum-pin-file pin))`. Never absolute, never relative to `default-directory` (today's `file-relative-name`, `pinboard.el:575`, breaks in the draft buffer).
- **First line**: `line-number-at-pos (szum-pin-start pin)` on the widened buffer.
- **Last line**: `line-number-at-pos (max (szum-pin-start pin) (1- (szum-pin-end pin)))` — `end` is exclusive, so the day a pin ends with a newline the newline's line is the last text line.
- **Degenerate cases**: a single-line pin gives `main.el:40-40`; a pin with no file cannot exist (I1).

`szum-pinboard-description` returns `(format szum-pinboard--description-format id kind location summary)`:

| Part | Rule |
| --- | --- |
| summary | First line of `(szum-pin-text pin)`, `string-trim`med; a blank first line yields the next non-blank line, else `""` |
| truncation | Longer than 60 characters: `(concat (substring s 0 57) "...")`, so the field is at most 60 |
| example | `4 goal main.el:40-52 — (defun parse-header (s)` |

Three consumers, one format:

| Consumer | Use |
| --- | --- |
| Completion (`instruments.el:205-217`, `:266-295`) | `szum-pinboard-description` verbatim; the comma-replacement at `:279-281` stays |
| Draft header (§3.1) | `szum-pinboard-location` only |
| Every `error`/`user-error` naming a pin | `(format "pin %d (%s) %s" id kind location)`, e.g. `"pin 4 (goal) main.el:40-52"` |

## 3. Draft format

### 3.1 Rendered text

The draft is a pure function of the live pins, rendered in I5 order. The subtitle (`draft.el:61-63`, `:188`) is deleted.

```
;; szum draft — 3 pins

@@ szum pin 1 context util.el:12-14
(defun split-input (s)
  (split-string s "\n\n"))
4 patches

@@ szum pin 4 goal main.el:40-43 (4 lines)
1|(defun parse-header (s)
2|  "Return the header length of S."
3|  szum-hole "length of the text before the first blank line")
4|
```

| Element | Rule |
| --- | --- |
| Title | `;; szum draft — N pins` (`draft.el:91-95` kept) |
| Separator | One blank line before each pin header; nothing follows the last pin |
| Context header | `@@ szum pin <id> context <location>` |
| Goal header | `@@ szum pin <id> goal <location> (<n> lines)` |
| Body, context | The pin's text verbatim |
| Body, goal | Each line as `<k>|<text>`, k = 1..n, unpadded |
| Lines | Split at `\n`; a final terminator starts no extra line; a pin without one ends in a partial line |

The header carries no absolute buffer offsets, which kills the `:pos`-as-line bug (`draft.el:118-126`, `:138-139`), and no file line numbers, so the model cannot confuse the two numbering systems.

The gutter is on goal pins only: about 1 input token per goal line, and only goal lines are addressable.

### 3.2 Render record (`lisp/szum-draft.el`)

```elisp
(cl-defstruct (szum-draft-render (:constructor szum-draft-render-create))
  fragments tick ticks)
;; fragment: (:pin PIN :id ID :kind KIND :text SNAPSHOT :lines N :begin B :end E)
;; ticks:    ((BUFFER . TICK) ...) for every live pinned buffer at build time
```

| Function | New contract |
| --- | --- |
| `szum-draft-build ()` | Reads `szum-pinboard-pins` and their buffers; edits nothing. `:text` is the send-time snapshot compared by §4.7. `:begin`/`:end` keep `draft.el:84-88` meaning. |
| `szum-draft-install (render)` | As `draft.el:204-241`; header text comes from the fragment. `--fragment-header` (`:151-164`) deleted. |
| `szum-draft-show ()` | Zero-argument. No workspace, no `default-directory` (`:261-263`). |
| `szum-draft--revert` | `(szum-draft-install (szum-draft-build))` |
| `szum-draft--jump-to-pin` | `pop-to-buffer (szum-pin-buffer pin)`, `goto-char (szum-pin-start pin)`; a dropped pin gives `user-error "szum-draft: pin %d is no longer on the pinboard"`. Deletes `szum-pin-resolve`/`find-file-noselect` (`:317-332`). |
| `szum-draft-bury`, its `q` binding | Deleted (`:352`, `:355-359`); `special-mode` binds `q` to `quit-window` |

### 3.3 Sentinel guard deleted

`szum-draft--check-fragment-text` (`draft.el:143-149`, called at `:185-186`) and `szum-patch--check-sentinel` (`patch.el:563-573`) go. The applier addresses pins from the render record and never parses the draft, so a context line reading `@@ szum pin 9 goal x.el` can mislead only the model, never the applier; today that line refuses the whole board — failure mode 1 again.

On the reply side a content line beginning `@@ szum ` *is* a header (§4.3), so it can never reach a buffer.

### 3.4 Freshness indicator

`szum-draft--state-line` (`draft.el:282-289`) reports, in order: `"<command>: request in flight"` when `szum-transform--pending` is set; `"outdated: a pinned buffer changed; g re-renders"` when any buffer in `ticks` is dead or its `buffer-chars-modified-tick` differs, or a rendered pin is gone; nil otherwise. Ticks read, no hooks: an automatic re-render would move the draft's tick and the runner's stale guard (`transform.el:173-176`) would discard the reply in flight. Requests stay fresh anyway — every send re-renders (`instruments.el:581-584`, kept).

## 4. Reply protocol (refine and fill)

### 4.1 Shape

```
reply   := prose-line* block+ end-line prose-line*
block   := header content-line*
header  := "@@ szum " PIN " " VERB " " A [ "-" B ]
end     := "@@ szum end"
VERB    := replace | insert | delete
```

| Header | Meaning | Content |
| --- | --- | --- |
| `@@ szum 4 replace 3-5` | Replace pin lines 3..5 | ≥ 1 line |
| `@@ szum 4 replace 3` | Same as `3-3` | ≥ 1 line |
| `@@ szum 4 insert 4` | Insert after line 4; `0` = before line 1; `n` = append | ≥ 1 line |
| `@@ szum 4 delete 2-3` / `delete 2` | Delete those lines | none |

Line numbers always refer to the draft as sent, before any edit. Content lines are verbatim: no prefixes, no context lines, no removed lines.

`@@ szum end` is mandatory. It detects truncation even when the provider omits the stop reason — such replies are `:unknown` and applied today (`llm.el:581-586`, `README.md:725-727`) — makes trailing prose harmless, and costs 4 output tokens.

**Deliberate leniency.** §4.1's `prose-line*` is a decision, not an oversight: strict prompt, tolerant parser. A chatty model that prefixes "Here are the edits:" loses nothing, and tightening the parser to match §6.4 would resurrect failure mode 1. **Do not make the parser strict to match the constitution.**

### 4.2 Regexps (`lisp/szum-patch.el`)

```elisp
(defconst szum-patch--header-regexp
  "\\`@@ szum \\([0-9]+\\) \\(replace\\|insert\\|delete\\) \\([0-9]+\\)\\(?:-\\([0-9]+\\)\\)?[ \t]*\\'")
(defconst szum-patch--end-regexp "\\`@@ szum end[ \t]*\\'")
(defconst szum-patch--structural-prefix "@@ szum ")
(defconst szum-patch--gutter-regexp "\\`[ \t]*[0-9]+|")
```

Groups: 1 pin, 2 verb, 3 A, 4 B (nil when single).

### 4.3 Parsing: `szum-patch--parse (reply)` → blocks

1. Normalise CRLF→LF; `szum-patch--strip-edge-newlines` (kept, `patch.el:66-77`); `szum-patch--strip-fence` (kept, `:84-117`); strip edge newlines again. Empty ⇒ E1.
2. Split into lines; state `before`.
3. Per line, by state — `before`: header ⇒ open block; end line ⇒ stop with zero blocks; `@@ szum ` prefix otherwise ⇒ E2; anything else ⇒ ignore. — `block`: header ⇒ close and open; end line ⇒ close and stop; `@@ szum ` prefix otherwise ⇒ E2; anything else ⇒ append to content.
4. Loop ended without an end line ⇒ E3. A header *after* the end line ⇒ E4.
5. On close: drop trailing whitespace-only content lines; `insert` carrying `-B` ⇒ E5; `B < A` ⇒ E6; `delete` with content ⇒ E7; `replace`/`insert` without content ⇒ E8.
6. Zero blocks ⇒ E9.

Block plist: `(:pin :verb :from :to :content :line :number)`; `:to` = `:from` for a single line, nil for `insert`; `:line` = header's reply line; `:number` = 1-based.

Exact messages and codes E1–E18: §4.5.

### 4.4 Planning: block → buffer edit

Inputs: the fragment snapshot `T`, its line table from `szum-patch--lines` (kept, `patch.el:281-307`), the pin's start marker. Planning runs only after §4.7 proves `T` = live text, so `start + offset` is current.

| Block | Span in `T` (0-based, end exclusive) | Inserted text |
| --- | --- | --- |
| `replace A-B` | Start of line A → start of line B+1, or `\|T\|` when B = n | Content joined by the run's terminator, plus a trailing terminator iff line B had one (`--run-terminator`, `--replacement`, kept `:339-367`) |
| `delete A-B` | Same span | `""` |
| `insert A`, 0 < A < n | Empty span at start of line A+1 | Content joined by T's terminator, plus terminator |
| `insert 0` | Empty span at 0 | As above; if the pin starts mid-line, a leading terminator (today's rule, `:383-389`) |
| `insert n` | Empty span at `\|T\|` | T ends with a terminator: content + terminator. Else terminator + content, no trailing terminator |

T's terminator from `--fragment-terminator` (kept, `:369-371`). Snapshot-only pre-checks on content: **fence** — first line fence-like, last line a fence, `T` fence-like-free ⇒ unwrap with `--strip-fence`, `""` ⇒ E14; **gutter leak** — every non-blank content line matches `szum-patch--gutter-regexp` ⇒ E15.

Edits group per buffer via `szum-patch--collect-edits` and sort via `szum-patch--edit-before-p` (both kept, `:792-836`), then one `szum-transform-replace-spans` per buffer. Equal starts: longer edit first, so `insert A` lands after the replacement of A and before a replacement starting at A+1.

No pin repair after apply: `insert 0` lands on the start marker (nil ⇒ stays inside), `insert n` on the end marker (t ⇒ moves past).

### 4.5 Rejection rules (canonical table)

Every rejection is all-or-nothing: validation edits nothing, so nothing is applied. Every rejection is a plain `error`, never `user-error` (`patch.el:1024-1025` kept), so `szum-transform--apply-result` shows the reply in `*szum-transform result*` with `could not apply: <message>` and messages `szum-<request>: could not apply the answer (<message>)` (`transform.el:204-214`, unchanged). The user can then `szum-send` to retry.

**Renumbering note:** §4.4's inline "E14" (fence) and "E15" (gutter) are **E16** and **E17** below.

| Code | Condition | Message |
| --- | --- | --- |
| E1 | Reply empty after fence and newline stripping | `szum-patch: the reply is empty or its Markdown fence is ambiguous` |
| E2 | A line starting `@@ szum ` that is neither header nor end line | `szum-patch: reply line %d is not an edit header: %S` |
| E3 | No `@@ szum end` line | `szum-patch: the reply does not end with the line "@@ szum end"` |
| E4 | Header after the end line | `szum-patch: reply line %d is an edit header after "@@ szum end"` |
| E5 | `insert` written with a range | `szum-patch: the insert at reply line %d carries the range %d-%d; insert takes one line number` |
| E6 | `B < A` | `szum-patch: the range %d-%d at reply line %d ends before it starts` |
| E7 | `delete` with content lines | `szum-patch: the delete at reply line %d carries content lines; delete takes none` |
| E8 | `replace`/`insert` with no content | `szum-patch: the %s at reply line %d has no content lines; write "delete" to remove lines` |
| E9 | Zero blocks | `szum-patch: the reply contains no edit blocks` |
| E10 | Pin id not in the render record | `szum-patch: reply line %d names pin %d, which this request did not render` |
| E11 | Block names a `context` pin | `szum-patch: reply line %d edits pin %d (%s), which is context and read-only` |
| E12 | Block names a goal outside TARGETS | `szum-patch: reply line %d edits goal %d, which the request does not name` (today's shape, `patch.el:734-736`) |
| E13 | `A < 1`, `A > n`, or `B > n` | `szum-patch: reply line %d addresses line %s of pin %d (%s), which has %d lines` (`%s` is `0` or `3-5`) |
| E14 | Two blocks' ranges in one pin intersect or touch | `szum-patch: reply line %d overlaps the edit at reply line %d for pin %d` |
| E15 | Two `insert`s at the same point in one pin | `szum-patch: reply line %d and reply line %d both insert after line %d of pin %d` |
| E16 | Unremovable per-block fence | `szum-patch: the content at reply line %d is wrapped in a Markdown fence that cannot be removed unambiguously` |
| E17 | Gutter echo (§4.5.1) | `szum-patch: the content at reply line %d repeats the draft's line numbers; write the text without them` |
| E18 | Snapshot mismatch (§4.7) | `szum-patch: pin %d (%s) %s changed after the request was sent; the reply is stale` |
| E19 | Named goal overlaps or touches a neighbour (I3) | `szum-patch: pin %d (%s) %s overlaps or touches pin %d; leave a character between pins` |
| E20 | A target buffer was killed | `szum-patch: a target buffer was killed before the reply could be applied` (kept, `patch.el:846`) |
| E21 | A target buffer is read-only | `szum-patch: buffer %s is read-only; the reply is refused` (kept, `patch.el:848-849`) |

Nothing in this table is tolerated silently. E14's "touch" case is the concrete one you named: `replace 3-5` + `replace 4-6` intersect; `replace 3` + `delete 3` share a range; `replace 3` + `insert 3` **share a start but not a range** and are legal (see §4.6).

Fill (§5) adds two codes:

| Code | Condition | Message |
| --- | --- | --- |
| E22 | A fill block is not a single-line `replace` of a hole line | `szum-patch: reply line %d edits line %d of pin %d (%s), which has no hole; a fill replaces hole lines only` |
| E23 | The hole-line set recomputed at apply differs from the one recorded at send | `szum-patch: the holes of pin %d (%s) %s changed after the request was sent; the reply is stale` |

#### 4.5.1 E17, tightened

A block is a gutter echo iff **all** of these hold:

1. it has ≥ 1 content line;
2. every non-blank content line matches `szum-patch--gutter-regexp` (`\`[ \t]*[0-9]+|`);
3. the numbers extracted, read top to bottom, are **consecutive, increasing by exactly 1**;
4. the first number equals `from` for `replace`/`delete`, or is `from` or `from + 1` for `insert`.

```elisp
(defun szum-patch--gutter-echo-p (block)
  "Non-nil when BLOCK's content repeats the draft's line numbers."
  (let* ((lines (seq-filter (lambda (l) (not (string-blank-p l)))
                            (plist-get block :content)))
         (numbers (mapcar #'szum-patch--gutter-number lines))
         (from (plist-get block :from)))
    (and lines
         (not (memq nil numbers))
         (cl-every #'numberp numbers)
         (cl-loop for (a b) on numbers
                  while b always (= b (1+ a)))
         (memql (car numbers)
                (if (eq (plist-get block :verb) 'insert)
                    (list from (1+ from))
                  (list from))))))
```

A markdown table (`| a | b |`), a nix attrset or a `case … | cond -> …` form does not number consecutively from `from`, so it passes. A model that copied the draft's gutter numbers the lines it saw, so it fails all four. The residual false positive — a genuine consecutive numbered list starting exactly at the replaced line — refuses the reply; the cost is one `szum-send`. The opposite error writes `12|` into the user's source. We take the refusal.

### 4.6 Batch position arithmetic (Q1)

**Answer: (b).** Integer offsets, one coordinate space, sorted descending. No temporary markers.

The argument, from the code: `szum-transform-replace-spans` sorts a *copy* of the edits by descending start (`transform.el:336-340`) and then, per edit, re-reads `(szum-transform--span-position (nth 0 edit))` (`:344-345`) — an integer stays an integer — and does `delete-region` + `goto-char` + `insert` (`:348-350`). Deleting or inserting at position *p* can only move positions **> p**. Since every edit is applied in strictly descending start order, each remaining edit's offsets are still in the original space and still valid. That is the whole reason the sort exists.

The primitive is only sound because **planning is pure and total**: §4.4 computes every block's absolute span from one origin per pin — the start marker read once, before any edit — and no edit is computed from a buffer already modified. And it is only safe to rely on the tie-break because validation has already removed the dangerous pairs: E14 rejects every intersecting or touching range, so two non-empty spans can never share a start; E15 rejects two inserts at one point. What remains at an equal start is exactly one `(insert, replace)` pair, where `szum-patch--edit-before-p` (`:792-811`) puts the longer span first — the replace — and the zero-length insert then lands before the replacement text, which is what `insert A` means when A is also replaced.

**Test that pins it:** `szum-patch-tests-two-edits-one-pin-offsets` — one pin of five lines, a reply containing `@@ szum 1 replace 2-3` with two content lines *longer* than the originals and `@@ szum 1 replace 4` with one shorter line, applied in one batch; assert the buffer text equals the exact expected string, character for character. This fails if any edit is computed against a shifted buffer or if the desc-order sort is lost.

**Sort stability.** `szum-transform-replace-spans` sorts its copy of the edits with `#'sort` and a descending-start comparator (`transform.el:336-340`; the `sort` call is `szum-transform.el:337`). On GNU Emacs 27.1 `sort` is documented stable ("Sort SEQ, stably, comparing elements using PREDICATE"), so equal-start ties keep the order `szum-patch--edit-before-p` (`patch.el:792-811`) produced. A test pins it, so a future swap to `seq-sort` (unstable) fails loudly instead of deleting freshly inserted text: `szum-patch-tests-equal-start-insert-before-replace` — pin lines 1..5, reply `@@ szum 1 insert 3` / `X` and `@@ szum 1 replace 4` / `Y`, assert the buffer is exactly `1\n2\n3\nX\nY\n5\n`.

### 4.7 Send-time snapshot

At send, `szum-draft-build` records `:text` for every rendered pin (already needed to render). At apply, `szum-patch-apply-reply` checks, for **every pin the reply edits** (the set derived from the blocks, not from TARGETS):

```elisp
(unless (string= (plist-get fragment :text)
                 (buffer-substring-no-properties (szum-pin-start pin) (szum-pin-end pin)))
  (error "szum-patch: pin %d (%s) %s changed after the request was sent; the reply is stale" ...))
```

Context pins and unnamed goals are never compared. A context pin cannot be edited (E11), so its drift cannot corrupt anything, and refusing a whole reply because the user typed in a *different* fragment is the same over-refusal class as `szum-instruments--check-no-stale` (`instruments.el:321-328`) that this redesign deletes. A context change that makes a *correct* reply wrong is a quality problem, and `szum-send` re-asks.

This check is what makes §4.4's integer arithmetic sound: it proves the snapshot the offsets were computed against is still the live text.

**Truncation outranks the sentinel (Q4).** A reply whose provider outcome is `:truncated` is **never applied even when a well-formed `@@ szum end` is present**: the runner tests `:truncated` at `transform.el:177-185` and returns before `szum-transform--apply-result` (`:195-197`) is ever reached, so the parser never runs. The two checks are ordered, not alternatives — `@@ szum end` (E3) only adds protection for the `:unknown` case a proxy can produce (`llm.el:581-586`, `README.md:725-727`). Test: `szum-instruments-test-truncated-reply-not-applied`.

### 4.8 Consult delivery

Consult replies are **not parsed at all**; E1–E23 do not apply and there is no `@@ szum end`, no snapshot and no `replace-spans` call. The reply is `string-trim`med and shown in `*szum consult*` by `szum-instruments--show-consult` (`instruments.el:514-531`, kept verbatim), which messages:

```
szum-consult: answer in *szum consult*
```

The runner's gates still apply because they run before the apply function (`transform.el:169-197`): a `:truncated` or `:refused` consult answer lands in `*szum-transform result*` instead. `szum-send` re-asks.

## 5. Slot identity

### 5.1 The unit is the line, and nothing is minted

A fill slot is a **pin-relative line number of a named goal whose line holds a hole, computed from the live text at send**. There is no slot registry, no slot id, no slot marker, no stored mapping, and no `szum-hole` change.

`szum-holes` needs one addition and nothing else:

```elisp
(defun szum-hole-lines (text tokens)
  "Return the 1-based line numbers of TEXT that hold a hole, sorted, distinct."
  (let (lines)
    (dolist (hole (szum-hole-scan text tokens) (sort (delete-dups lines) #'<))
      (push (1+ (cl-count ?\n text :end (plist-get hole :begin))) lines))))
```

`szum-hole-scan` (`holes.el:149-184`) already returns `:begin` offsets, and the whole contract of that module is a pure textual scan with no identity (its `Commentary`, `holes.el:17-25`). This keeps it that way.

### 5.2 Why the line and not the token

Replacing just the token would leave the syntax around it. `body = szum-hole "…"` becomes `body = <code>`, which is wrong in Rust (`=` needs `;` on the line end) and wrong whenever the hole stands for a statement rather than an expression. Python's `raise NotImplementedError("x")`: replacing the token leaves `raise (<code>)("x")`. Extending the span to a following balanced paren group is a parser this project does not have. Replacing the whole hole line has none of these problems, needs no span arithmetic, and reuses the `replace` verb exactly as refine uses it.

### 5.3 How the model refers to a slot

There is no new header. A fill block is `@@ szum <pin> replace <hole-line>` with the replacement lines as content — the refine grammar with one predicate added (E22). The named-goal hole lines are stated in the request body (§6.4), so the model never has to infer them; they are visible in the draft's gutter as well.

### 5.4 Stability across one request

Guaranteed by §4.7, not by the slot machinery:

| Change between send and apply | Detected by | Outcome |
| --- | --- | --- |
| Any text change in the pin, including the hole's line | E18 snapshot | Reply discarded |
| Buffer killed, file dropped, pin emptied | `--prune` → pin gone | E10 |
| Major mode changed, so the token list — and the hole set — changed while the text did not | E23, comparing the recomputed `szum-hole-lines` with the send-time list | Reply discarded |
| A hole added because the model's earlier block inserted `szum-hole` | Nothing — apply-time holes are recomputed from the *snapshot*, not the buffer | Not a problem; later blocks still address send-time lines |

E23 is the one case the snapshot cannot see, which is why the hole-line list is recorded in the render record and compared. It is 4 lines of code and it catches a real edge: the user switching `python-mode` → `python-ts-mode` mid-request.

### 5.5 Partial fills

A fill reply may address a subset of the hole lines. It is **not** an error to leave holes unfilled; the command reports the remainder in one message after a successful apply, computed from the snapshot and the blocks:

```
szum-fill: filled 2 of 3 holes in pin 4 (goal) main.el:40-52; line 9 still holds a hole
```

### 5.6 What this deletes

No slot markers ⇒ no marker inside a replaced span ⇒ the risk the briefing flagged ("slot markers are unsafe inside rewritten spans") does not exist. No `szum-instruments--fillable-goal-ids` pre-flight (`instruments.el:251-264`), no `szum-instruments--holes`/`--tokens-for-pin` pin-text plumbing (`:486-510`), no per-slot overlay. Fill's pre-send gate becomes: every named goal has at least one hole line, else `user-error`

```
szum-instruments: goal pin 4 (goal) main.el:40-52 has no hole to fill
```

with the `C-u` skip behaviour of `instruments.el:313-315` kept.

### 5.7 Multi-hole lines (Q5)

Two holes on one line are **one slot**. A fill block that replaces that line must write the whole line's new text.

| Content the model returns | Verdict | Why |
| --- | --- | --- |
| Both holes filled | Accepted, remainder empty | The normal case |
| One hole filled, the other still `szum-hole "…"` | **Accepted**, no E-code | The line still holds a hole, which is inert text; a later fill addresses that line again and the §5.8 message names it |
| A new `szum-hole` introduced for a helper body | **Accepted** | Refine writes holes; nothing makes a fill different, and the alternative — a rule we cannot check — is worse |
| Whole line replaced, no hole left | Accepted | Normal case |

E22 constrains which line a block may *target* (a hole line at send time). It says nothing about the content. Nothing is rejected for leaving a hole; the post-apply message is the feedback channel. The refine constitution asks for a hole alone on its line so this case stays rare.

### 5.8 The remainder is computed after the apply (Q6)

The remainder is computed **from the applied result, not from the snapshot**: after the last `replace-spans` call, each edited pin is re-scanned with `szum-hole-lines` on its live text. Cost: one textual scan of the already-in-memory text per edited pin. It cannot disagree with what the user sees, because it reads what the user sees.

Reported line numbers are **post-apply**. When no hole remains, nothing is messaged beyond the runner's own `szum-fill: done`.

```
szum-fill: 2 of 3 hole lines filled in pin 4 (goal) main.el:40-52; lines 7, 12 still hold holes
```

## 6. Constitutions

### 6.1 Shape

Five `defconst`s in `lisp/szum-instruments.el`; each constitution is a `concat` of blocks. One constitution is sent per request, so sharing blocks costs no request tokens; it states each rule once, in one place.

```elisp
(defconst szum-instruments--draft-format "…")  ; §6.3
(defconst szum-instruments--edit-grammar "…")  ; §6.4
(defconst szum-instruments-refine-constitution  (concat szum-instruments--draft-format "\n\n" szum-instruments--edit-grammar "\n\n" "…refine…"))
(defconst szum-instruments-fill-constitution    (concat szum-instruments--draft-format "\n\n" szum-instruments--edit-grammar "\n\n" "…fill…"))
(defconst szum-instruments-consult-constitution (concat szum-instruments--draft-format "\n\n" "…consult…"))
```

`defconst`, not `defcustom`: a value customized under the old name would keep teaching the hunks-only grammar forever — exactly the trap `README.md:510-512` documents today. `szum-instruments-constitution` is deleted; a user's saved value is simply not read.

```elisp
(defun szum-instruments--constitution-for (request)
  "Return the constitution for REQUEST, one of `refine', `fill', `consult'."
  (pcase request
    ('refine szum-instruments-refine-constitution)
    ('fill szum-instruments-fill-constitution)
    ('consult szum-instruments-consult-constitution)
    (_ (user-error "szum-instruments: unknown request %S" request))))
```

Consumed at `instruments.el:604-607`, one line changed:

```elisp
(plan (szum-prompt-plan :constitution (szum-instruments--constitution-for request)
                        :context context :body body))
```

### 6.2 Cost

Estimated at 4 characters per token (`szum-llm-estimate-tokens`, `llm.el:447-451`). Replace the estimates with measured `(length …)` values when the tests are written; the caps in 6.7 are what the build enforces.

| Sent with | Chars (est.) | ≈Tokens | Today (`instruments.el:46-136`) |
| --- | --- | --- | --- |
| `refine` | 3,080 | 770 | 1,365 |
| `fill` | 3,000 | 750 | 1,365 |
| `consult` | 1,690 | 420 | 1,365 |

Consult carries no edit grammar, so it costs 69% less; the edit kinds 44% less.

### 6.3 Verbatim: `szum-instruments--draft-format`

```
You are a code-refinement engine embedded in a programmer's editor.  A request
carries a draft: the fragments the user pinned, then one instruction.

The draft begins with one line starting ";; szum draft"; it is not a fragment.
Each pinned fragment begins with a header line of exactly one of these forms:

@@ szum pin <id> context <file>:<a>-<b>
@@ szum pin <id> goal <file>:<a>-<b> (<n> lines)

<id> is a positive integer and <kind> is context or goal.  <file>:<a>-<b> is
where the fragment sits in its file: those are file line numbers and you never
write them.  (<n> lines) appears on goal fragments only and gives the number of
lines in the fragment, so n is the largest line number a goal edit may address.
Everything between one header and the next is that fragment's text.

Fragments of kind context are READ-ONLY: the user pinned them as context and
nothing in them may change.  Of the goal fragments, only the ones the
instruction names are yours to edit; every other goal fragment is read-only for
this request.

Every line of a goal fragment is preceded by its line number and a bar:

1|(defun parse-header (s)
2|  "Return the header length of S.")

The number and the bar are the draft's numbering, not part of the text.  Never
copy them into your answer.  Line numbers are 1-based within the fragment, run
without gaps, and count every line including blank ones.  They address the draft
as you received it, even where your own edit would shift a later line.
```

### 6.4 Verbatim: `szum-instruments--edit-grammar`

```
Answer with edit blocks and nothing else: no prose, no explanation, no Markdown
fences.  Never repeat a line you are not changing.

An edit block starts at column 0 with one header line:

@@ szum <id> replace <first>-<last>
@@ szum <id> replace <line>
@@ szum <id> insert <after>
@@ szum <id> delete <first>-<last>

<id> is the goal fragment's number.  replace and delete remove lines
<first>..<last> inclusive, or the single line <line>.  insert puts its lines
after line <after>, where 0 means before line 1 and the fragment's last line
number means at its end.  Write delete with no content lines to remove lines and
leave nothing in their place.

Every line up to the next header is content: the text to write, verbatim, with
no prefix, no line numbers and no bar.  A leading "+", "-", " " or an empty line
is part of the text.  replace and insert need at least one content line.

Finish the reply with the line

@@ szum end

A line starting "@@ szum " that is neither a header nor the end line, a line
number outside the fragment, two blocks whose ranges overlap in one fragment, a
fragment the instruction does not name, a context fragment, or a missing
"@@ szum end" makes the whole reply unusable: nothing is applied if any part of
it is wrong.
```

### 6.5 Verbatim: refine

```
Refine request: decompose each named goal into subgoals by introducing
intermediate types and functions.  Each named goal is decomposed on its own, and
the definitions you add belong inside that same goal.  A helper that two named
goals need goes in the first of them that needs it.  Change only what the
subgoals require and leave the user's other lines as they are.

A body you leave unimplemented is a hole: write the token szum-hole followed on
the same line by a description in double quotes of what belongs there, and put
the hole alone on its line, for example

    body = szum-hole "parse the header and return its length"

A later fill request replaces that whole line, so state the required behaviour
precisely.
```

### 6.6 Verbatim: fill and consult

fill:

```
Fill request: the instruction lists the hole lines of each named goal.  Replace
each listed hole line with working code that satisfies its description, keeping
the line's syntax valid: write the whole line, not only the hole token.  A line
whose hole is a language placeholder such as undefined, todo!() or
NotImplementedError carries no description; infer the intent from the code
around it.

Fill some or all of the listed lines; leaving one for a later request is
allowed.  Do not answer a hole with another hole.
```

consult:

```
Answer with prose only.  Never write a line starting with "@@ szum ": no edit
blocks are accepted for this request and nothing in the workspace will change.

Consult request: answer the question each named goal fragment asks, using the
other fragments as context.  For one named goal, reply with plain prose and no
heading.  For several, write one section per named goal in ascending id order,
each starting with the line

Pin <id>:

Refer to a line of a fragment as "pin <id> line <n>".  Do not repeat whole
fragments back.
```

### 6.7 Request bodies

`szum-instruments--request-body (request targets)` replaces `instruments.el:157-171`. `szum-instruments--goal-fragment-names` (`:150-155`) becomes:

```elisp
(defun szum-instruments--goal-pin-names (targets)
  (if (= 1 (length targets))
      (format "Goal pin: %d." (car targets))
    (format "Goal pins: %s." (mapconcat #'number-to-string targets ", "))))
```

| Request | Body |
| --- | --- |
| refine | `Request: refine.  Goal pins: 4, 7.` |
| fill (one goal) | `Request: fill.  Goal pin: 4, hole lines 3, 9.` |
| fill (several) | `Request: fill.  Goal pin 4, hole lines 3, 9.  Goal pin 7, hole line 2.` |
| consult | `Request: consult.  Goal pins: 4, 7.` |

The two test literals asserting `"Goal fragment: 1"` and `"Goal fragment: N\."` (`instruments-tests.el:465-466`, `:646-653`) become `"Goal pin: 1"` and `"Goal pin: N\."`.

Two acceptance caps — each is a Phase 3 test in `szum-instruments-tests.el`:

```elisp
(ert-deftest szum-instruments-test-constitution-budget ()
  (should (< (length szum-instruments-refine-constitution) 3400))
  (should (< (length szum-instruments-fill-constitution) 3300))
  (should (< (length szum-instruments-consult-constitution) 2000))
  (should-not (string-match-p "@@ szum hunk" szum-instruments-refine-constitution))
  (should-not (string-match-p "szum-hole" szum-instruments-consult-constitution)))
```

### 6.8 What the constitutions must not contain

| Must not appear | Because |
| --- | --- |
| `@@ szum hunk`, `-`/`+`/space body prefixes, the `...` elision, `begin`/`end` suffixes | The grammar that replaces them has none; a stray reference teaches a reply the parser refuses (E2) |
| Context lines, "3 context lines", "re-copy the line" | Location is the line number; verification is the snapshot (§4.7) |
| `persistent` | The kind is deleted |
| Elision of unchanged text | `@@ szum end` and the missing content lines already express it |
| Per-language hole token lists | `szum-hole-tokens` supplies them at scan time; the constitution names three examples only |

(End of the five body caps: refine 3,400 / fill 3,300 / consult 2,000 characters.)

## 7. Instrument surface

15 interactive commands today — the 13 in the `commandp` list (`instruments-tests.el:807-814`) plus `szum-pinboard-clear-cache` (`pinboard.el:154-157`) and `szum-draft-bury` (`draft.el:355-359`). **8 after.**

| Current | Fate | Rationale |
| --- | --- | --- |
| `szum-pin-context` (persistent) | **retire**, left unbound | The `persistent` kind is deleted; the old binding now signals `void-function szum-pin-context`, which is loud and correct |
| `szum-remove-goal` | **retire** | One removal verb; the kind is visible in the draft header and the description |
| `szum-unpin` | **keep**, accepts any kind | The only removal command |
| `szum-refine` | **keep** | One constitution, one reply shape |
| `szum-fill` | **keep** | One constitution, one reply shape |
| `szum-consult` | **keep** | One constitution, no reply shape |
| `szum-send` | **keep**, simpler | Re-renders and re-sends; the workspace guard (`instruments.el:338-351`) is deleted |
| `szum-clear-goals` | **merge** → `szum-clear-pins` | One operation with a kind argument |
| `szum-clear-context` | **merge** → `szum-clear-pins` | Same |
| `szum-clear-pinboard` | **merge** → `szum-clear-pins` | Same |
| `szum-clear-stale` | **retire** | `:stale` no longer exists (§2.7); `--prune` replaces it |
| `szum-pinboard-clear-cache` | **retire** | The workspace cache is deleted (§2.2) |
| `szum-draft-bury` | **retire** | `special-mode` binds `q` to `quit-window` |

**Corrects V8: 15 → 8, not 9.** The third clear command collapsed.

```elisp
(defun szum-clear-pins (kind)
  "Remove pins of KIND from the pinboard.  KIND is `goal', `context' or `all'."
  (interactive (list (intern (completing-read "Remove pins of kind: "
                                              '("goal" "context" "all") nil t))))
  …)  ; one shape, the confirmation and messages of `instruments.el:753-770`
```

Messages keep the `szum-instruments--clear-pins` shape: `"szum-clear-pins: removed 2 goal pins"`, `"szum-clear-pins: no goal pins to remove"`, `"szum-clear-pins: cancelled"`.

### 7.1 Target resolution

`szum-instruments--target` (`instruments.el:219-231`) gains one branch, because a pin is now visible in its own buffer:

| Buffer | Resolution order |
| --- | --- |
| Draft | Pin at point (`szum-draft-pin-at`), then completion |
| A source buffer | Pin at point (`szum-pinboard-at`), then completion |
| Anywhere else | Completion |

Prefix arguments unchanged: `C-u` every goal, `C-u C-u` `completing-read-multiple` (`instruments.el:297-319`).

### 7.2 Pre-send gate

Seven checks before a paid request; each is a `user-error` naming `pin <id> (<kind>) <location>` (§2.11):

| Check | Since |
| --- | --- |
| Pin exists and is a goal | today (`instruments.el:186-203`) |
| Fill: at least one named goal has a hole line | today (`:557-561`), now line-based |
| Not allowed: any named goal overlapping or touching another pin | I3 (E19's user-facing twin) |
| Not allowed: a named target buffer is read-only (refine, fill) | new |
| Not allowed: the pinboard is empty / no goal pins | today |
| Prune runs first, dropping dead pins | §2.6 |
| `szum-draft-build` cannot fail on sentinel text any more | §3.3 |

## 8. Budget and prompt assembly

### 8.1 Expansion factor

`szum-llm-request-budget` (`llm.el:489-526`) is unchanged: `granted = min(ceiling, context-room)` always, and the expansion argument only decides whether the request is refused before it is paid for. The factor must therefore describe the *reply*, not the input: context pins inflate input and never inflate output.

```elisp
(defconst szum-instruments--expansion-factors
  '((refine . 1.0) (fill . 0.5) (consult . 0.5))
  "Expected reply size relative to the named goals' text, per request.")

(defun szum-instruments--expansion (request targets)
  "Return the expansion factor for REQUEST over goal pins TARGETS."
  (* (alist-get request szum-instruments--expansion-factors)
     (/ (float (szum-instruments--named-chars targets))
        (max 1 (length szum-instruments--user-text)))))
```

`--named-chars` is the sum of `(length (szum-pin-text pin))` over TARGETS; `--user-text` is `(plist-get plan :user)`. Call site (`instruments.el:612-615`):

```elisp
(spec (szum-llm-request-budget spec (plist-get plan :user)
                               (szum-instruments--expansion request targets)
                               (plist-get plan :system)))
```

| Request | Factor | Meaning |
| --- | --- | --- |
| refine | 1.0 × goals/user | A decomposition can approach the goals' own size |
| fill | 0.5 × goals/user | Hole lines are a fraction of each goal |
| consult | 0.5 × goals/user | An answer can rival the question |

Replaces the flat 0.25/0.5 (`instruments.el:613-615`), which assumed hunk-sized replies and refused large goals for reasons that no longer hold.

### 8.2 Reasoning

Unchanged: refine and consult take `szum-llm-with-max-reasoning`, fill takes none (`instruments.el:609-611`).

### 8.3 `szum-prompt` is not modified

`szum-prompt-plan` (`prompt.el:84-91`) already takes `:constitution`, `:context` and `:body` and returns `(:system :user)`; that is exactly what the three kinds need. `szum-prompt.el` and its 11 tests are untouched.

| Part | Source |
| --- | --- |
| `:system` | `(szum-instruments--constitution-for request)` |
| `:context` | The draft buffer's full text, as today (`instruments.el:603`) |
| `:body` | `szum-instruments--request-body` (§6.7) |
| `:user` | `szum-prompt-join` of context and body, blank-line separated |
| Budget input | `(plist-get plan :user)` — the assembled message, per `AGENTS.md:16` |

### 8.4 Timeout

Unchanged (`szum-llm-timeout-for`, `llm.el:528-539`). `@@ szum end` is the content-level truncation net for a proxy that strips the stop reason; it does not change any deadline.

## 9. Phases

Five phases. At the end of each, `make test` is green and `make compile` is warning-free (`AGENTS.md:36-37`). No phase leaves two half-wired protocols on a live path except Phase 2, which is deliberately unwired.

### Phase 1 — pin substrate

Goal: pins are markers plus an overlay in live file buffers, persistence is gone, the **old hunk protocol still runs**. Its grammar is untouched; only where it reads pin positions and text changes.

| Step | File | Work |
| --- | --- | --- |
| 1.0 | `test/szum-transform-tests.el` | Add `szum-transform-test-spans-rewrap-replacement`: a marker pair (nil, t) around a three-line region, `szum-transform-replace-spans` over it, assert the markers still bracket exactly the new text and a second edit applies. This is the load-bearing assumption of the whole design; it lands before anything depends on it. |
| 1.1 | `lisp/szum-pinboard.el` | Rewrite to §2: `szum-pin` struct, global board vars, `-add`/`-remove`/`-pins`/`-goals`/`-find`/`-at`/`-neighbour`/`-description`/`-location`, `--prune`, `--before-revert`, faces. |
| 1.2 | same | Delete: `szum-pinboard-markers`, `-reanchor-radius`, `--directory`, `--file-name`, `--version`, `--kinds`, `--cache`, `-workspace`, `--parent-directory`, `--dominant-directory`, `--start-directory`, `--normalize-workspace`, `--file`, `-for-workspace`, `-current`, `-clear-cache`, `--read-file`, `--unsafe-read-p`, `--read-data`, `--empty`, `--pin-from-data`, `--board-from-data`, `-load`, `--serialize`, `-save`, `--spans`, `--locate`, `-locate`, `--file-text`, `--cached-file-text`, `--anchored`, `--resolve`, `-resolve`, the `szum-pinboard` struct, `-next-id`, `-ordered`, `--kind-rank`, `--before-p`, `--summary`. Requires `elisp-mode`, `pp` dropped. |
| 1.3 | `lisp/szum-draft.el` | `-build` reads live pins; drop `:text`/`:stale` from fragments (keep `:text` as the snapshot); `--pin-header` uses `szum-pinboard-location` and drops `STALE(...)`; delete `--pos-range`, `--fragment-header`, `-bury` and its binding; `-show` loses its argument; delete `--workspace`, `-board-workspace`, `default-directory` assignment; `--jump-to-pin` reads the markers. Header text still `@@ szum fragment <id> <kind> <location>` for this phase only. `--check-fragment-text` stays: the guard is load-bearing until the applier stops parsing the draft; its deletion is Phase 3 step 3.1. |
| 1.4 | `lisp/szum-patch.el` | `--resolve-pin` becomes: buffer, span and text from the pin's markers (one `cond` arm replaces `:484-506`); delete `--pin-buffer`, `--resolve-trailing-space`, `--pin-current-span`, `--check-adopted-spans`; `-apply-reply` loses the `szum-pinboard-save` call at `patch.el:1038` and the `--adopted` pin updates; delete `--update-pins`, `--pin-updates`, `--edits-before` and `--collect-edits`'s pin bookkeeping; markers move themselves. |
| 1.5 | `lisp/szum-instruments.el` | `--board` returns the global board; delete `--resolve-board`; `--pin-fragment` drops the `buffer-file-name` argument and the "not visiting a file" error stays (I1); `--tokens-for-pin`/`--holes` read the pin's buffer; `--check-no-stale` deleted; `szum-clear-stale` deleted; `--refresh-draft` loses the workspace reset. |
| 1.6 | `test/szum-instruments-tests.el` | Rewrite the fixture: no `.git` marker, no `szum-pinboard-clear-cache`; cleanup calls `szum-pinboard--reset`. Delete `-reanchor-and-stale` and `-clear-stale`. Rewrite `-render-order-deterministic` (no persistent), `-send-resolves-shifted-pin` → `-send-renders-live-text`, `-apply-edits-buffer-not-file` (drop the foreign-workspace half), `-hole-detection` (drop the unvisited-file half), `-commands-are-interactive` (drop `szum-pin-context`, `szum-clear-stale`). |
| 1.7 | `test/szum-patch-tests.el` | Delete `-trailing-space-pin-resolved`, `-drifted-pin-reanchored`, `-changed-goal-body-still-stale`; `-adjacent-pin-insertions-refused` → `-adjacent-pins-refused-at-creation` asserting `szum-pinboard-add` signals. Fixture calls `-reset`. |
| 1.8 | `test/szum-pinboard-tests.el` | New suite: `-add-and-read`, `-ids-never-reused`, `-order-context-then-goal`, `-edit-above-shifts`, `-edit-inside-grows`, `-apply-rewraps`, `-kill-buffer-prunes`, `-empty-span-prunes`, `-revert-removes`, `-overlap-refused`, `-touch-refused`, `-borderline-rejected`, `-no-file-refused`, `-indirect-refused`, `-description-format`, `-overlay-removal-survives`. |
| 1.9 | `README.md` | §424-466 pinboard prose: markers, session-only, no file, prune, revert, no `szum-clear-stale`, command list; `:445/:458/:463-466`; Migration section: persistence removal, `szum-clear-stale` retirement; customization: drop `szum-pinboard-reanchor-radius`, `szum-pinboard-markers`. |
| 1.10 | `AGENTS.md` | `:20` rewritten for markers and no saving; `:14` unchanged. |

**Acceptance.** `make test` → 230 (62 llm, 11 prompt, 43 transform, 51 comments, 32 text, 11 instruments, 4 patch, 16 pinboard); `make compile` clean; `git grep -n 'pinboard\.eld\|szum-pinboard-save\|szum-pin-resolve\|:stale'` empty in `lisp/`; pinning a defun and typing three lines above it leaves both endpoints on the same text (manual check, the `-edit-above-shifts` test is the automated one).

Rollback: this phase is self-contained; reverting it restores persistence and the old header.

### Phase 2 — delta applier, unwired

Goal: the new parser, validator and planner exist in `lisp/szum-patch.el` with full test coverage, and **nothing calls them**. The live path still uses the hunk grammar from Phase 1.

| Step | File | Work |
| --- | --- | --- |
| 2.1 | `lisp/szum-patch.el` | Add §4.2 regexps and `szum-patch--blocks`: `--parse` returns blocks per §4.3 (E1–E9); `--gutter-echo-p` per §4.5.1; `--hole-lines` via `szum-hole-lines`. |
| 2.2 | same | Add `szum-patch--plan-blocks (blocks render targets)`: E10–E15, E22–E23, then per-block spans per §4.4 into `(BUFFER EDITS)` groups. |
| 2.3 | same | Add `szum-patch-apply-edits (reply render targets)`: plans, checks E18–E21, applies per buffer, then the fill remainder message (§5.8). The name is new, so the old `szum-patch-apply-reply` keeps its contract for this phase; Phase 3 wires the new one and `AGENTS.md:20` names it once. |
| 2.4 | `test/szum-patch-tests.el` | Add: `-replace-range`, `-replace-single`, `-insert-before/after/append`, `-delete-range`, `-delete-only-content`, `-two-edits-one-pin-offsets` (§4.6), `-equal-start-insert-before-replace` (§4.6), `-overlap-refused`, `-duplicate-delete-refused`, `-out-of-range-refused`, `-line-zero-refused`, `-context-pin-refused`, `-unknown-pin-refused`, `-unnamed-goal-refused`, `-empty-body-refused`, `-missing-end-line-refused`, `-header-after-end-refused`, `-bare-structural-line-refused`, `-leading-prose-tolerated`, `-trailing-prose-tolerated`, `-fenced-reply-tolerated`, `-gutter-echo-refused`, `-gutter-echo-table-tolerated`, `-fill-replaces-hole-line`, `-fill-non-hole-line-refused`, `-fill-crlf-pin`, `-snapshot-mismatch-refused`, `-hole-set-change-refused`. Each asserts buffer text byte-for-byte on refusal (unchanged) and on success. |

**Acceptance.** `make test` → the Phase 1 counts plus ~28 patch tests (4 → 32); transport count zero in every new patch test (no HTTP); `make compile` clean; `git grep -n 'szum-patch-apply-edits' lisp/` matches only its own definition — nothing wired. The old grammar still passes its remaining 4 tests, proving the two coexist.

### Phase 3 — the flip

Goal: the new grammar is live end to end, the hunk machinery is gone, the draft carries the gutter, and the constitutions are the only protocol text left.

| Step | File | Work |
| --- | --- | --- |
| 3.1 | `lisp/szum-draft.el` | Header becomes `@@ szum pin <id> <kind> <loc>` and `… (<n> lines)` for goals; goal lines get `[0-9]+\|` gutters; fragments gain `:lines`, `:ticks`, `:text` (snapshot), `:slots` (hole lines); delete the subtitle, `--check-fragment-text` and its call. |
| 3.2 | `lisp/szum-instruments.el` | Five `defconst`s and `--constitution-for` per §6; delete `szum-instruments-constitution`, `--goal-fragment-names` → `--goal-pin-names`; `--request-body` per §6.7; `--apply-function` returns `szum-patch-apply-edits` for refine and fill, `--show-consult` for consult; `--run` takes its constitution from `--constitution-for` and its factor from `--expansion`; `--fillable-goal-ids` and the fill pre-flight use hole lines; `--target` gains the `szum-pinboard-at` branch (§7.1); `--validate` gains the read-only and I3 checks (§7.2). |
| 3.3 | `lisp/szum-patch.el` | Delete the hunk machinery: `szum-patch-context-lines`, `--hunk-header-regexp`, `--hunk-header`, `--elision-p`, `--line-content`, `--body-entry`, `--pattern`, `--added-lines`, `--finish-hunk`, `--parse` (old), `--match-starts`, `--contents`, `--hunk-plan`, `--begin-replacement`, `--end-replacement`, `--validate-pin`, `--validate`, `--check-overlap`, `--check-cross-pin-overlap`, `--check-sentinel`, `szum-patch-apply-reply`. Rename `szum-patch-apply-edits` → `szum-patch-apply-reply` with signature `(reply render targets)`; the hole lines come from the render record, so there is no fourth argument. |
| 3.4 | `test/szum-patch-tests.el` | Delete the four hunk survivors of Phase 1; keep the 28 new-grammar tests, renaming the entry point in each. |
| 3.5 | `test/szum-instruments-tests.el` | Add `-constitution-budget` (§6.7), `-constitution-per-request` (system prompt differs by kind, and consult's carries no `@@ szum <id>` header form), `-draft-gutter-and-header`, `-draft-freshness-line`, `-snapshot-discard` (edit the goal between send and callback), `-fill-remainder-message`, `-truncated-reply-not-applied` (a well-formed body plus `@@ szum end` with `:truncated` is shown, never applied), and `-target-from-source-buffer`; rewrite `-reply-refused-whole` and `-apply-edits-buffer-not-file` for the new grammar. |
| 3.6 | `README.md` | Rewrite `:474-512` (reply protocol, snapshot, four header forms, `@@ szum end`); `:510-512` (the constitution is a `defconst`, no longer customizable); `:599-604`; `:643-659` (drop `szum-instruments-constitution`, drop `szum-patch-context-lines`). |
| 3.7 | `AGENTS.md` | `:20`: markers, `szum-patch-apply-reply` validates the whole reply then makes one `replace-spans` call per buffer; the snapshot check; fills replace hole lines. |

**Acceptance.** `make test` → 262 (62 llm, 11 prompt, 43 transform, 51 comments, 32 text, 19 instruments, 28 patch, 16 pinboard) = 218 + 16 + 1 − 3 − 2 + 8 + 24, reconciled. `make compile` clean. `git grep -n 'szum hunk\|szum-patch-context-lines\|check-sentinel\|szum-instruments-constitution' lisp/ test/ README.md AGENTS.md` empty. An end-to-end stub-transport run: pin a defun, `szum-fill`, reply `@@ szum 1 replace 3` + code + `@@ szum end`, buffer edited and pin re-wrapped.

### Phase 4 — surface

Goal: the command list is the final one; no behaviour change to the protocol.

| Step | File | Work |
| --- | --- | --- |
| 4.1 | `lisp/szum-instruments.el` | `szum-remove-goal` deleted; `szum-unpin` accepts any kind, its `--target` call becomes `'(context goal)`. `szum-clear-goals`, `-clear-context`, `-clear-pinboard` replaced by `szum-clear-pins (kind)` (§7); `--pins-of-kinds` kept; `--clear-pins` messages take the command name. |
| 4.2 | `test/szum-instruments-tests.el` | `-clear-commands` → `-clear-pins-kinds` (three kinds, each keeps the others, `all` empties, no-op messages, no draft on a no-op); add `-unpin-any-kind`; update `-commands-are-interactive` to the 8 names. |
| 4.3 | `README.md` | `:440-458` command list (8 entries, `szum-clear-pins` with its kinds); `:19` package table row; `:742-763` layout (`szum-pinboard` "markers and overlays, session-only", `szum-patch` "validate an edit-block reply, then apply atomically"); Migration section gains the `szum-pin-context`, `szum-remove-goal` and three-clear-command retirements. |
| 4.4 | `AGENTS.md` | `:14` unchanged; audit that no rule names a deleted symbol. |

**Acceptance.** `make test` → 263 (20 instruments) = 218 + 16 + 1 − 3 − 2 + 9 + 24, reconciled. `make compile` clean. `git grep -n 'szum-clear-goals\|szum-clear-context\|szum-clear-pinboard\|szum-clear-stale\|szum-remove-goal\|szum-pin-context'` empty in `lisp/` and `AGENTS.md`; README hits only in the Migration section. `M-x` completion of `szum-` shows exactly 8 commands.

Rollback lines: Phase 2 — revert the file, nothing else references it; Phase 3 — revert `draft.el`, `instruments.el`, `patch.el` together, the three are one change; Phase 4 — revert `instruments.el` and the README rows.

### Phase 5 — audit

No behaviour change. Documentation, deletion verification, and the ledger.

| Step | File | Work |
| --- | --- | --- |
| 5.1 | `README.md` | `:683-701` test counts → the measured per-suite numbers and total; `:18-19` package table rows; `:424-438` pinboard prose (session-only, markers and overlays, prune, revert, nesting); `:711-741` limitations gain: pins are session-only and gone on restart or `kill-buffer`; a goal pin cannot nest inside a context pin; a third-party overlay clear drops a pin with a message |
| 5.2 | `AGENTS.md` | Full read-through; every rule names a live symbol; `:16` (no retry) and `:20` (validate whole reply, then one `replace-spans` per buffer) unchanged in substance |
| 5.3 | all | `make clean && make compile` warning-free; `make test` → 263 |
| 5.4 | all | Dead-symbol greps must be empty in `lisp/`, `test/`, `AGENTS.md`: `szum hunk`, `szum fragment`, `persistent`, `pinboard.eld`, `reanchor`, `clear-stale`, `clear-goals`, `clear-context`, `clear-pinboard`, `remove-goal`, `szum-pin-context`, `check-sentinel`, `defcustom szum-instruments`, `defcustom szum-patch` |
| 5.5 | this plan's §12 | Replace every estimate with the measured value |

**Acceptance.** 263 tests green; `make compile` exit 0 with no warnings; four greps empty; `grep -c '^(ert-deftest'` per file equals README's numbers.

## 10. Risk register

Likelihood: H/M/L. Impact: H/M/L.

| Id | Risk | L/I | Mitigation | Residual |
| --- | --- | --- | --- | --- |
| R1 | A cheap model produces a malformed reply under the new grammar | M/L | Four header forms plus a verbatim body; strict prompt, tolerant parser (§4.1); `@@ szum end` catches a cut-off; a refusal shows the reply and `szum-send` retries with no re-prompt | A refused reply is a paid, wasted request. If it bites, shrink the constitution; do not widen the parser. |
| R2 | An edit to a goal lands between send and apply | M/H | E18 compares each edited goal's text with its send-time snapshot and discards the reply (E18) | An edit made and undone passes, correctly. A context-pin edit is not caught, deliberately (§4.7). |
| R3 | A large goal cannot be refined within the route's ceiling | M/M | Replies are now deltas, so the cap is rarely the binding constraint; `:truncated` is shown and never applied (`transform.el:177-185`); §8.1's factor refuses pre-send with `llm.el:518-525`'s message naming both numbers | A 20k-token goal is refused on a 16k-ceiling row. The user pins a smaller unit; nothing silently half-applies. |
| R4 | **Restart or `kill-buffer` loses every pin** (accepted, D3) | H/H | `--prune` reports each dropped pin by id; `szum-send` cannot resurrect a dead pin; the README states it | Total loss of the pinboard on exit, revert of a pinned buffer, or `kill-buffer`. The README must say: pins are session-only; re-pin after a restart; nothing is written under `.szum`. |
| R5 | The visible draft goes stale while the request stays fresh | H/L | §3.4 `outdated` header line from buffer ticks; every send re-renders | The header line refreshes on redisplay, not instantly. |
| R6 | A **context** pin's text contains a line reading like an edit header (`@@ szum 4 replace 3`) | L/L | Goal pins cannot: their lines carry the `k\|` gutter, so the line reaches the model as `7\|@@ szum 4 replace 3`. If the model does emit a header parsed out of a context body, that id is not in the render record and **E10 refuses the whole reply**; nothing is applied | One wasted request. Fails safe, by design of E10. |
| R7 | `szum-text`/`szum-comments` rewrites a region containing a pin, and the pin grows to cover the replacement (wholesale path, `transform.el:319-321`) | M/M | The overlay face makes it visible; unpin + re-pin recovers | Undetected automatically. Pinning before a whole-region rewrite is the user's error, and it is visible. |
| R8 | Another package calls `remove-overlays` unfiltered and deletes the pin's overlay | L/H | `--prune` treats a pin whose overlay is gone in a live buffer as dropped and messages `szum-pinboard: dropped pin 3 (goal): its overlay was removed by another package` | The pin is lost, but reported, not silent. This is the accepted cost of V1; the rejected alternative in §2.9 is the only way to survive it. |
| R9 | E17 fires on a genuine consecutively numbered list in the replaced range | L/L | §4.5.1 requires consecutive numbers starting at the target line | One wasted `szum-send`. Chosen over writing `12\|` into source. |
| R10 | A goal cannot be nested inside a context pin (I3) | M/M | Workaround: pin the inner statement as a goal, or the outer as a goal | Accepted (§2.10); the README documents it. |
| R11 | A multi-buffer reply applies to buffer 1 and fails on buffer 2 | L/M | Whole-reply validation first; writability checked for every buffer (`patch.el:838-849`) | Per-buffer atomicity only, as today (`README.md:599-604`, `AGENTS.md:20`). |
| R12 | A legitimate concurrent edit discards a reply (E18, E23) | M/L | The message names the pin; `szum-send` re-asks | A trivially edited goal costs one request. |
| R13 | `undo` after an apply restores text and the pin incorrectly | L/M | Phase 1 `-apply-rewraps`; nil/t markers re-wrap under undo | Not tested against every undo shape; a wrong span is caught by E18 on the next reply. |
| R14 | The gutter inflates input for large goal pins | H/L | Gutter on goal lines only; ~1 token per line | Pure input cost, no output cost. |
| R15 | The `persistent`-pin user loses their pinned preamble entirely | M/L | Retired with the kind (D3) | Must be re-pinned per session, like every other pin. |

## 11. Open decisions

| # | Question | Recommendation |
| --- | --- | --- |
| O1 | `szum-llm`'s outcome taxonomy does not distinguish "truncated reply" from "stream died before emitting anything". The route is stream-only and its retry classifier matches English prose, so an upstream `upstream_stream_incomplete` is classified non-retryable and the request dies after its reasoning budget with one billed output token — exactly how this session's first turn failed. A truncated reply is suspect content and must never be retried; a stream that dies with zero content is safe to retry. | Out of scope for this plan. Report to whoever owns `szum-llm`; do not let this subsystem grow a second retry rule (`AGENTS.md:16`). |
| O2 | `@@ szum end` is mandatory. A proxy that strips the final line would refuse every reply. | Keep mandatory. E3 fails safe, and the alternative is applying a prefix. |
| O3 | `szum-hole-tokens`'s Python entry is `NotImplementedError`, not the whole `raise …` statement. | **No change.** §5.2 replaced the token, so the token's extent no longer decides anything; the line does. |
| O4 | Auto-revert silently drops a buffer's pins (§2.6) | Keep. The message names the count; the alternative is a per-buffer pin snapshot refreshed on revert, which is the persistence D3 removed. |
| O5 | Three Emacs 27.1 behaviours could not be executed in this session (no shell): overlay ends follow `front-advance`/`rear-advance`; `before-revert-hook` runs after revert confirmation; `sort` is stable (the lead verified this empirically). | Phase 1's first 30 minutes; all three have a test (`-apply-rewraps`, `-revert-removes`, `-equal-start-insert-before-replace`). If the overlay-ends test fails, switch pins to the markers-plus-overlay variant in §2.9, which is a two-slot change. |
| O6 | Should the draft omit the `k\|` gutter for `consult`? | Keep one renderer. Cost is input tokens only, and uniformity is worth more than 200 tokens on a large prose pin. |
| O7 | Should `szum-clear-pins` keep the `all` kind? | Keep. It is the panic button, and it is one `completing-read` entry. |
| O8 | Should a fill reply be refused for leaving a hole? | No. §5.7 accepts it and §5.8 reports it after the fact. |

## 12. Number ledger

Every quantity this document claims. Estimates are marked; Phase 5.5 replaces them with measurements.

**Modules and lines.** 13 `lisp/` modules before and after; no module added or removed.

| File | Baseline | Target (est.) | Delta |
| --- | --- | --- | --- |
| `szum-pinboard.el` | 585 | 170 | −415 |
| `szum-patch.el` | 1,043 | 580 | −463 |
| `szum-draft.el` | 362 | 330 | −32 |
| `szum-instruments.el` | 828 | 740 | −88 |
| `szum-holes.el` | 187 | 192 | +5 |
| 8 other modules | 2,306 | 2,306 | 0 |
| **`lisp/` total** | **5,311** | **4,318** | **−993** |

Arithmetic: 5,311 − 993 = 4,318; check 415 + 463 + 32 + 88 − 5 = 993.

**Symbols.** 85 deleted, ~30 added: pinboard 39, patch 28, instruments 12, draft 6.

**Tests.** Baseline 218 = 62 + 11 + 42 + 51 + 32 + 13 + 7 + 0.

| Phase | llm | prompt | transform | comments | text | instruments | patch | pinboard | Total | Equation |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| 0 | 62 | 11 | 42 | 51 | 32 | 13 | 7 | 0 | 218 | baseline |
| 1 | 62 | 11 | 43 | 51 | 32 | 11 | 4 | 16 | 230 | 218 + 16 + 1 − 3 − 2 |
| 2 | 62 | 11 | 43 | 51 | 32 | 11 | 32 | 16 | 258 | 230 + 28 |
| 3 | 62 | 11 | 43 | 51 | 32 | 19 | 28 | 16 | 262 | 218 + 16 + 1 − 3 − 2 + 8 + 24 |
| 4 | 62 | 11 | 43 | 51 | 32 | 20 | 28 | 16 | 263 | 218 + 16 + 1 − 3 − 2 + 9 + 24 |
| 5 | 62 | 11 | 43 | 51 | 32 | 20 | 28 | 16 | 263 | no change |

Suites: 7 → 8 (`test/szum-pinboard-tests.el` added; `test/run-tests.el` untouched, `AGENTS.md:34`).

**Commands.** 15 → 8, delta −7.

**Constitutions** (chars est. / tokens at 4 chars per token):

| Constitution | Chars | ≈Tokens | Cap (test) |
| --- | --- | --- | --- |
| refine | 3,080 | 770 | 3,400 |
| fill | 3,000 | 750 | 3,300 |
| consult | 1,690 | 420 | 2,000 |
| today's single constitution | 5,460 | 1,365 | — |

**Protocol.** E-codes 23 (E1–E23). Block verbs 3 (`replace`, `insert`, `delete`). Header forms 4. Constitutions 3. Deadlines, timeouts and `szum-llm` files touched: 0.

## Appendix A — review corrections

1. §1 V8: the command count read 9; it now reads 8, because the third clear command collapsed into `szum-clear-pins`.
2. §6.3: replaced the entire draft-format block with the corrected text (workspace wording gone, one title line, four header forms, `<n>` line counts).
3. §7: deleted the two rename rows; `szum-insert-goal` and `szum-pin-region` keep their names and behaviour, and `szum-pin-context` is retired but left unbound, so a stale binding signals `void-function`.
4. §8: renamed the alist to `szum-instruments--expansion-factors` in the `defconst` and in the `alist-get` that reads it; the function keeps `szum-instruments--expansion`.
5. Phase 1 step 1.3: no longer deletes `szum-draft--check-fragment-text`; the guard is load-bearing until the applier stops parsing the draft, and Phase 3 step 3.1 deletes it.
6. Phase 1 step 1.4: removed the trailing deliberation; the step now states the deletions and the save-call removal plainly.
7. §12: the ledger arithmetic was false; it now reads "5,311 − 993 = 4,318".
8. §6.7: a spelling error in "acceptance caps" is fixed.
9. §4.1: one paragraph records that tolerating surrounding prose is deliberate — strict prompt, tolerant parser.
10. Added §4.8: consult replies are not parsed, E1–E23 do not apply, the text is trimmed into `*szum consult*`, and the runner's `:truncated`/`:refused` gates still apply.
11. §4.6: added the `sort` stability citation (GNU Emacs 27.1, `szum-transform.el:337`) and the `szum-patch-tests-equal-start-insert-before-replace` regression test.
12. §2.8: added the `szum-pinboard--reset` definition and its use in test cleanup.

Also removed: the delivery markers and trailers, the part-to-section map, the amendment headings, the section map, the section inventory, "Document. 8 parts.", and the "replaces the version sent earlier" note. Cross-references were renumbered for the merged document: §8.2→§7.2, §9.1→§8.1, §13→§12, §7 Q8→§4.1, §6 R8→§10 R8, Phase 2's §7→§4.6; the Phase 3/4 test equations and R6 carry the Part-8 amendments.
