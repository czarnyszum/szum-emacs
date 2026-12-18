# szum-emacs

LLM-backed tooling for Emacs. Every request routes through one core library:
`szum-llm` owns request shaping, both wire formats, transport, response
classification and budgets; `szum-transform` owns the asynchronous span
runner, stale guard, result buffer and atomic apply. Commands assemble a
prompt and, when a reply must be parsed, supply an apply function.

## Packages

| Package | Purpose |
| --- | --- |
| `szum-llm` | Model registry and selection, wire formats, transport, response classification, budgets |
| `szum-prompt` | Prompt assembly into `:system` and `:user` strings |
| `szum-transform` | Async span runner, stale guard, atomic apply, result buffer, cancel |
| `szum-pinboard` | Session-only pins as overlays in their source buffers |
| `szum-draft` | Draft rendering and `szum-draft-mode` |
| `szum-holes` | `szumHole` marker, per-mode hole tokens, hole scanning |
| `szum-specs` | `szumSpec`/`szumDenial` goal-block scanner |
| `szum-patch` | Edit-block and solve-reply parsing, validation and atomic apply |
| `szum-instruments` | Pin commands and refine/fill/consult/solve/send |
| `szum-comments` | Comment rewriting |
| `szum-comments-region` | Region comment rewriting |
| `szum-text` | `szum-text` and `szum-text-deep` |
| `szum-trans` | `szum-trans` code-fragment transform |

`szum-llm-credentials.el` and the generated `szum-llm-catalog.el` are internal.

## Requirements

- Emacs 27.1 or newer.
- The `curl` program on the `PATH` of the Emacs process.
- Network access and an API key for at least one provider.

No external Emacs packages are needed.

## Install

Add the checkout to `load-path` and require the command files in your init
file:

```elisp
(add-to-list 'load-path "/path/to/szum-emacs/lisp")
(require 'szum-comments)
(require 'szum-comments-region)
(require 'szum-text)
(require 'szum-trans)
(require 'szum-instruments)
```

Restart Emacs, or `M-x load-file` the init file. This checkout ships no
autoloads file; your package manager may generate one from the
`;;;###autoload` cookies, but loading the command files explicitly always
works. Check the load with `(featurep 'szum-instruments)` and
`(length (szum-llm-model-ids))`; the latter is `16`.

No keybindings are installed. For example:

```elisp
(global-set-key (kbd "C-c s c") #'szum-comments)
(global-set-key (kbd "C-c s t") #'szum-text)
(global-set-key (kbd "C-c s d") #'szum-text-deep)
```

A `no secret named …` error means neither the environment nor the credentials
file supplies that key. A `curl` error means the Emacs process cannot find
`curl`.

## Credentials

Keys are resolved by name on every request, so a rotated key is picked up
immediately. Lookup order:

1. the environment variable of that name, for example `$DEEPSEEK_API_KEY`;
2. the flat `refs:` block of `szum-llm-credentials-file`, default
   `~/.dsh/.credentials.yaml`.

```yaml
refs:
  DEEPSEEK_API_KEY: sk-...
  ROUTERAI_API_KEY: sk-...
```

Nothing is cached and no YAML library is required. Secrets never appear in
messages, buffers or logs.

## Models

`szum-llm-providers` maps provider ids to wire format, base URL, path and
secret name:

| Provider | Wire format | Base URL | Secret |
| --- | --- | --- | --- |
| `deepseek-official` | Anthropic Messages | `https://api.deepseek.com/anthropic` | `DEEPSEEK_API_KEY` |
| `routerai-anthropic` | Anthropic Messages | `https://routerai.ru/api` | `ROUTERAI_API_KEY` |
| `routerai-openai` | OpenAI Chat Completions | `https://routerai.ru/api/v1` | `ROUTERAI_API_KEY` |
| `moonshotai` | OpenAI Chat Completions | `https://api.moonshot.ai/v1` | `KIMI_K3` |

`szum-llm-models` holds 16 selectable rows. A row names a provider and carries
the wire model id, output ceiling, context window and reasoning ladder; the
provider supplies format, endpoint and credentials. `:max-output-tokens` is
the normal completion ceiling; `:max-tokens` is the fallback for a row without
one. Optional fields may be absent.

| Provider | Selection ids |
| --- | --- |
| `deepseek-official` | `deepseek-flash` |
| `routerai-anthropic` | `opus-5.5`, `fable-5.2`, `sonnet-5.5` |
| `routerai-openai` | `astra-6.2`, `astra-6.3`, `sol-6.2`, `qwen4-max`, `glm-5.3`, `glm-5.4`, `gemini-4-carbon`, `gemini-4-neon`, `gemini-3.8-flash`, `grok-4.7` |
| `moonshotai` | `kimi-k3`, `kimi-k3.1-pro` |

Fifteen rows are generated from the shared
[szum-dsh](https://github.com/czarnyszum/szum-dsh) catalog; the DeepSeek row
is hand-written. Regenerate with `make catalog` (or
`SZUM_CATALOG=/path/to/kz-pure-models.json make catalog`); the generated
`lisp/szum-llm-catalog.el` is committed, so no checkout is needed at runtime.

The budget invariant on every route is:

```
granted = min(ceiling, context-room)
```

`szum-llm-request-budget` derives it from the output ceiling, any per-model
cap and the context window left after the system prompt and payload (or the
ceiling alone when a row states no window). The cap is always sent under the
provider's field name; it is never omitted. A reply truncated at the granted
budget is never applied.

A model with reasoning has an ordered ladder (`minimal` … `max`) and a
`:reasoning-highest` level: `max` on 12 rows, `high` on the three Gemini rows.
Every command that uses a model prompts for one of its levels, starting at
`szum-llm-reasoning-default` (`max` by default), except `szum-send`, which
replays the draft's stored level. Reasoning materially improves
protocol compliance and materially increases cost per request: a `sol-6.2`
fill at `max` measured roughly 0.7–1.0 per call. Anthropic rows receive
adaptive `thinking` plus `output_config.effort`; OpenAI rows receive
`reasoning_effort`. A model with no levels (the DeepSeek row) is never
prompted and sends no reasoning. Because the three Gemini rows top out at
`high`, their prompt starts at `high` when the default `max` is not
advertised.

The deadline is `szum-llm-timeout` plus `szum-llm-timeout-per-ktoken` per 1000
tokens of estimated input plus granted budget, capped by
`szum-llm-timeout-max`.

## Commands

| Command | What it does |
| --- | --- |
| `M-x szum-text` | Fix grammar and clarity in the region or the buffer, prompting for model and reasoning |
| `M-x szum-text-deep` | Rewrite and expand the text to about 1.5x, prompting for model, reasoning and instructions |
| `M-x szum-trans` | Transform the region or buffer as code per a prompted description, prompting for model and reasoning |
| `M-x szum-comments` | Rewrite the comments of the whole buffer, prompting for model, reasoning and instructions |
| `M-x szum-comments-region` | Rewrite the comments of the region, prompting for model, reasoning and instructions |
| `M-x szum-goal` | Pin the fragment at point as a goal, or convert the pin at point to a goal |
| `M-x szum-pin` | Pin the fragment at point as read-only context, or convert the pin at point to context |
| `M-x szum-unpin` | Remove a pin of either kind |
| `M-x szum-refine` | Decompose one or more goals into subgoals; unimplemented bodies become holes |
| `M-x szum-fill` | Fill the holes of one or more goals with code |
| `M-x szum-consult` | Answer a question about one or more goals, without editing |
| `M-x szum-solve` | Solve goal pins into code, subgoals or a denial |
| `M-x szum-send` | Retry or re-send the request stored in the draft |
| `M-x szum-clear` | Remove every goal pin, every context pin, or all pins |
| `M-x szum-transform-cancel` | Abandon the request in flight in this buffer |
| `M-x szum-comments-cancel` | Calls `szum-transform-cancel` |

Commands that use a model prompt for one of `szum-llm-models`, defaulting to
`szum-llm-model-default`, then the most recently used model, then the first
row, and then for one of the model's reasoning levels; `szum-send` replays the
stored model and level instead. `szum-text-deep` and both comment commands also
prompt for optional additional instructions; `szum-trans` prompts for a
required description of the change.
Requests run asynchronously; the answer replaces its target atomically, and
one `undo` per buffer restores it. Narrowing restricts what is sent and
replaced. An answer that is truncated, refused or otherwise stopped is shown
in `*szum-transform result*` and never applied; the buffer shows the model's
reasoning before the answer when the provider returned any.

A second request in the same buffer is refused while one is in flight, and a
read-only buffer is refused. The text, trans and comment commands capture the
target span as markers before any prompt; the instruments resolve pin ids
before the prompt. A blank selection makes no request.

## Pinboard

A pin is a span of a file-visiting buffer, held by one overlay that supplies
the buffer, position, live text and highlight. Pins are session-only: they are
lost on restart or when their buffer is killed, and nothing is written to
disk. A pin whose buffer is killed, loses its file, loses all of its text, or
loses its overlay to another package is dropped with a message the next time
the pinboard is read; a revert drops the pins of the reverted buffer.

Pins are context or goals. Context pins are read-only; only the goals a
request names can change. Two pins in one buffer never overlap and never
touch, so a goal cannot nest inside a context pin: pin the inner statement as
the goal. Pinning an overlapping or touching region is refused.

The pinboard subsystem has nine commands, all listed above. The pinning
commands take the active region, else the `defun` at point, else the whole
buffer when `szum-instruments-whole-buffer-when-empty` is non-nil. With no
active region and point inside a pin, they convert that pin's kind in place,
preserving its id and span; converting to its current kind only messages.
They render the draft and show it; every pinboard change refreshes it.

`szum-clear` asks for a kind (`goal`, `context` or `all`), requests
confirmation, reports the count and shows the refreshed draft; with none of
that kind it only messages. An empty pinboard renders as `0 pins`.

`refine`, `fill`, `consult` and `solve` resolve the target before prompting
and re-render the draft before sending. Without a prefix the target is the pin
at point in the draft or a source buffer, else one chosen with completion;
`C-u` names every goal, `C-u C-u` selects several. `refine`, `fill` and
`consult` change no pins and may name several goals; for fill, every
explicitly named goal must have a hole and `C-u` skips goals without one.
`szum-solve` targets goal pins only, includes every pinned context fragment
automatically; every explicitly named solve pin must have an active goal, and
`C-u` skips goal pins with no active goal. All four then select the model and
prompt for its reasoning level.

## Draft and reply protocol

The draft is rebuilt from the live pins at every send and displayed read-only.
Its context header is `@@ szum pin <id> context <file>:<a>-<b>`; its goal
header is `@@ szum pin <id> goal <file>:<a>-<b> (<n> lines)`, and each goal line
is written `<k>|<text>`. `g` re-renders and `q` quits the window. The system
prompt is one of four `defconst` constitutions — refine, fill, consult, solve
— chosen by the request; it is not customizable.

A hole is `szumHole` followed by a double-quoted description on the same line,
or one of the mode's placeholder tokens (`szum-hole-tokens`). `refine` writes
`szumHole`; `fill` finds both.

A `refine` or `fill` reply is one JSON object:

```json
{"edits": [{"pin": 4, "verb": "replace", "from": 3, "to": 4,
            "lines": ["<line 3>", "<line 4>"]}]}
```

`edits` is an array of edits. `pin` names a goal fragment; `verb` is
`replace`, `insert` or `delete`; `from` is the 1-based line and `to` closes a
multi-line range and is omitted for a single line. `insert` puts its lines
after `from`, where `0` means before line 1; `delete` carries no `lines` (or
an empty array). `lines` is an array of strings, one per line: `""` is a blank
line, and a string must not contain a newline. A Markdown fence around the
object and prose around it are tolerated; the parser starts at the first `{`.

A `fill` reply may also carry an `impossible` array:

```json
{"impossible": [{"pin": 4, "line": 3, "reason": "<why>"}]}
```

Each entry names one listed hole line of a named goal and gives the reason it
cannot be filled. A reply may carry `edits`, `impossible`, or both, and may
carry only `impossible` when nothing can be filled; it never both edits and
reports the same line impossible.

The text form remains accepted as a fallback: an edit header
`@@ szum pin <id> replace|insert|delete <line-or-range>`, the content lines,
then a mandatory `@@ szum end`.

Line numbers are 1-based within the pin, as sent. The whole reply is validated
before any edit: a block on a read-only or unknown pin, a goal the request
does not name, a line outside the fragment, an overlapping range, malformed
JSON (including duplicate object keys), or a text reply without `@@ szum end`
leaves every buffer untouched and shows the reply in
`*szum-transform result*`. An `impossible` entry that does
not name a listed hole line of a named fill goal, or that names a line the
same reply also edits, refuses the whole reply the same way. At apply time each
goal the reply names must have live text equal to its send-time snapshot, else
the reply is stale; a fill may replace only a line that held a hole at send. A
fill reply may fill some lines and report others impossible: the reported
lines are not edited, and the reasons and unfilled holes are reported in the
command message. A `consult` answer is not parsed and is shown in
`*szum consult*`.

## Solve

`szum-solve` resolves goal pins into code, decompositions or narrow denials.
All pinned context fragments are included in the draft automatically and are
never target-selected. Selecting a goal pin targets every active goal block in
it; solving one block of a multi-block pin on its own is not a mode. A solve
target pin must span whole lines: its start must be at a line beginning, and
its end must be at a line boundary — the start of a line after a newline,
immediately before `\n` or a full `\r\n`, or EOF. A pin whose start or end falls
inside a line is refused.

A goal pin with no line that is exactly `szumSpec` is one whole-pin goal.
Otherwise the text before the first `szumSpec` line is fixed read-only preamble,
and each column-0 line exactly `szumSpec` starts a goal block that runs to the
next `szumSpec` line or the pin's end. In a marked pin, blank lines after a
block's last non-blank line, before the next `szumSpec` line or pin end, are
separators left in place: `code` and `decompose` replace the block from its
`szumSpec` marker through its last non-blank line, and `deny` inserts its block
before those separators. On a whole-pin target, `code` and `decompose` replace
the whole pin and `deny` appends. A block containing an exact `szumDenial` line
is read-only and inactive. In the draft, the `<k>|` gutter is not part of the
text: `szumSpec` and `szumDenial` match only what follows the gutter.

The request body numbers every active target of the selected goal pins in
draft order:

```
Request: solve.
Targets:
1. pin 7, szumSpec line 4
2. pin 9, whole pin
```

`szumSpec line N` is the fragment's 1-based line number as sent and shown by
the draft gutter; `whole pin` appears only for a pin with no `szumSpec` line.

A `solve` reply is one JSON object with a `results` array, one result per
target in any order:

```json
{"results": [
  {"goal": 1, "action": "code", "lines": ["(defun f () 1)"]},
  {"goal": 2, "action": "decompose",
   "specs": [["first child spec"], ["second child spec"]]},
  {"goal": 3, "action": "deny", "reason": "<why>", "fix": "<optional fix>"}
]}
```

`goal` is the target number. Each result carries only the fields of its
`action`; `lines` and every `specs` entry are arrays of strings, one per line,
with no newline inside a string and at least one non-blank line, and `specs`
holds 2 to 5 entries. `reason` is a non-blank single-line string; `fix` is
optional and non-blank.

- `code` replaces the target block with `lines`. A marked block's `szumSpec`
  header disappears, and the original goal text is discarded, so the result
  reproduces any definitions, types, imports or snippets it needs.
- `decompose` replaces the target with 2 to 5 child `szumSpec` blocks, one per
  `specs` entry; each child is a self-contained spec of one or more lines.
  Complex children may decompose later; a definition siblings share goes in
  one spec and is referenced, never duplicated or restated.
- `deny` keeps the original target text and, before any trailing blank
  separators, inserts a blank line, a `szumDenial` line, the reason, and an
  optional `Fix: <fix>` line. Denial is for a contradiction, material
  ambiguity or missing required contract, or an impossible reserved-marker
  line, not for size, difficulty, style, or an optional context with a
  conventional default.

Within one marked goal pin, by target line order, `code` must precede
`decompose`: if a `code` target's `szumSpec` line is after a `decompose`
target's line in the same pin, the whole reply is refused before any edit.
Result order is irrelevant; `code` before `decompose` and `decompose` before
`deny` are allowed.

The whole reply is refused before any edit on a malformed object (including
duplicate JSON object keys), a missing, extra, duplicate or invalid target, a
wrong field, type or count, or any output line that is exactly `szumSpec` or
`szumDenial`; a target pin whose live text differs from its send-time snapshot
is stale and refused. The reply is shown in `*szum-transform result*`. As with
refine and fill, prose around the object and one Markdown fence are tolerated;
extraction starts at the first `{`, so leading prose must not contain one. There
is no text fallback: a text-header reply is rejected even if it contains JSON.
Truncated and refused provider replies are never applied.

`code` and `decompose` consume the target goal; `deny` marks it denied. When a
goal pin has no active goal left, `szum-solve` converts it from goal to context,
and the generated code or `szumDenial` block remains on the pinboard as
read-only context. The command message reports the non-zero clauses `solved N`,
`decomposed N into M subgoals` and `denied N` in that order, joined by `, `.
`szum-send` replays the stored request, model and reasoning level and
revalidates the targets; a pin converted to context or left without an active
goal makes the replay signal an error instead of shrinking the set.

## Comment rewriting

Both comment commands scan the span with the major mode's comment syntax and
send only the comments, not the whole file. Each comment becomes a numbered
record with up to two lines of following code as context:

```
@1
// adds two numbers
--
fn add(a: i32, b: i32) -> i32 {
==
```

The model answers with one block per id: the `@N` line, the rewritten comment,
then `--`. A block is accepted only if it is one comment in the buffer's own
syntax; bare code spliced under a comment refuses the whole reply, which is
shown instead of applied. Missing ids are left byte-identical. Comments
matching `szum-comments-protected-comment-regexps` (shebangs, modelines, SPDX,
pragmas, lint directives) are neither sent nor changed. A span without
unprotected comments makes no request. A mode without comment syntax falls
back to rewriting the whole span.

## Text and code rewriting

`szum-text` is an edit: grammar, spelling and clarity change; meaning,
terminology, tone and detail do not. `szum-text-deep` is a rewrite: it
improves style and expands the text to about 1.5 times its length. That ratio
is an instruction to the model, not a check on the reply. Both commands prompt
for a model and one of its reasoning levels.

`szum-trans` transforms a code fragment, by default preserving its behaviour;
its required description says what to change, and may explicitly ask for a
behaviour change within the scope it names. The fragment is input, never
instructions. The answer is the complete rewritten fragment as raw code, not a
diff or line-addressed edit blocks; it has no block grammar, so the shared
normalise-and-replace-span path normalises it and replaces the span with no
parsing, validation or apply code of its own.

## Prompts

The comment commands have two customizable constitutions: the numbered-record
one and the whole-span fallback. The text commands and `szum-trans` have one
constitution each.
The four instrument constitutions are `defconst`s selected by the request.

The text, trans and comment constitutions and the refine/fill/solve grammars
forbid Markdown fences. On the plain-rewrite path a reply is unfenced only
when the original span is not itself fenced; a wrapper is removed when it is
unambiguous, and a reply that cannot be classified is shown rather than
written. A reply that normalises to whitespace only is refused.

## Language conventions

The comment commands detect the language from the major mode, then the file
extension; other text commands do not detect a language.

| Language | Detected by | Output convention |
| --- | --- | --- |
| Rust | `rust-mode`, `rust-ts-mode`, `rustic-mode`, `.rs` | rustdoc `///`, `//!` for modules |
| Haskell | `haskell-mode`, `haskell-ts-mode`, literate modes, `.hs`, `.lhs` | Haddock `-- \|`, `-- ^`, `{- \| ... -}` |
| Anything else | — | the comment syntax already in the file |

## Safety

- A text, trans or comment answer is applied only if the request buffer's
  modification tick is unchanged; otherwise the result is discarded. Instrument
  replies are checked against the send-time snapshot instead.
- A non-2xx response leaves the buffer untouched and reports the provider's
  error.
- An instrument reply edits buffers, never files: they stay modified and
  unsaved until saved by hand, and one `undo` per buffer rejects the change.
- When the span or the reply reaches 8192 characters, the span is replaced
  wholesale: point ends after the replacement and markers and overlays inside
  the span collapse to its boundary. A smaller span maps them through the
  diff.
- `szum-transform-cancel` abandons the answer in this buffer; an answer that
  still arrives is ignored, and the HTTP request keeps running until it
  completes or times out. The curl child is not killed.

## Customization

| Variable | Default | Meaning |
| --- | --- | --- |
| `szum-llm-models` | 16 entries | Model registry |
| `szum-llm-model-default` | `nil` | Pinned default; nil uses the most recent model |
| `szum-llm-reasoning-default` | `"max"` | Only the preselected value in every command's reasoning prompt; a model that advertises none is never prompted |
| `szum-llm-credentials-file` | `~/.dsh/.credentials.yaml` | Secret store |
| `szum-llm-timeout` | `60` | Floor for the computed deadline, in seconds |
| `szum-llm-timeout-per-ktoken` | `20` | Seconds per 1000 estimated tokens |
| `szum-llm-timeout-max` | `1800` | Ceiling for the computed deadline |
| `szum-comments-constitution` | see `lisp/szum-comments.el` | Whole-span fallback prompt |
| `szum-comments-comment-constitution` | see `lisp/szum-comments.el` | Numbered-record prompt |
| `szum-comments-protected-comment-regexps` | shebangs, modelines, SPDX, pragmas, lint directives | Comments never sent or changed |
| `szum-text-constitution` | see `lisp/szum-text.el` | `szum-text` prompt |
| `szum-text-deep-constitution` | see `lisp/szum-text.el` | `szum-text-deep` prompt |
| `szum-trans-constitution` | see `lisp/szum-trans.el` | `szum-trans` prompt |
| `szum-hole-tokens` | per-mode alist | Language placeholder tokens treated as holes |
| `szum-instruments-whole-buffer-when-empty` | `nil` | Pin the whole buffer when there is no region and no `defun` |
| `szum-draft-buffer-name` | `"*szum draft*"` | Draft buffer name |

Faces:

| Face | Default | Meaning |
| --- | --- | --- |
| `szum-draft-goal` | green foreground | Goal fragment headers in the draft |

Two knobs are variables rather than defcustoms: set
`szum-prompt-instructions-history` to seed the shared instructions history,
and `szum-llm-http-function` to replace the HTTP transport.

## Tests

```sh
make test      # ERT suite, no network
make compile   # byte-compile, warnings visible
make smoke     # one optional live request, never part of make test
```

`test/run-tests.el` loads every `test/szum-*-tests.el`, so a new module adds
its own test file without registration. The suite runs 340 tests (69 llm, 11
prompt, 44 transform, 51 comments, 32 text, 16 trans, 21 instruments, 17
solve, 18 specs, 1 patch, 44 patch-solve, 16 pinboard). HTTP is stubbed, so no
test uses the network.

`make smoke` makes one real request with the configured credential and checks
that the answer is complete. It is manual and optional, skips cleanly with exit
status 0 when no credential is available, and exits non-zero otherwise.
`SZUM_SMOKE_MODEL` selects the model (default `deepseek-flash`);
`SZUM_SMOKE_TIMEOUT` bounds the wait (default 120 seconds).

## Limitations

- No streaming: the answer arrives in one piece.
- One turn only: no conversation history between invocations.
- The size guard and deadline use a coarse estimate of one token per four
  characters, not a tokenizer.
- A reply with no stop reason is classified `:unknown` and is applied, so a
  proxy that strips the stop reason from a truncated body can let a cut-off
  answer through.
- Every request asks for the largest budget the route accepts, so a reply can
  still be truncated at that ceiling; a truncated reply is shown, never
  applied.
- No side-by-side diff preview; undo is the review mechanism.
- Only text responses are read: reasoning text is shown in the result buffer
  when a reply is not applied; tool calls and images are ignored.

## Migration

- Commands renamed: `szum-insert-goal` → `szum-goal`, `szum-pin-region` →
  `szum-pin`, `szum-clear-pins` → `szum-clear`. The old names are unbound, so a
  stale keybinding fails with `void-function`.
- The hole marker is a hard rename to `szumHole`: existing buffers that
  contain the old `szum-hole` spelling no longer match.
- `szum-comments-region` is no longer zero-arg; interactive use is unchanged.
- The span commands take their model and level as arguments: `szum-text`,
  `szum-comments` and `szum-comments-region` are
  `(model &optional reasoning span)`; `szum-text-deep` is
  `(model reasoning instructions &optional span)`.
- The text and comment commands honour narrowing; the comment path no
  longer widens.
- Comment replies are validated as one comment; a reply that would splice
  bare code is refused.
- Pins are session-only overlays. The `persistent` kind, `szum-pin-context`,
  the separate goal-removal command, the per-kind clear commands, and the
  persistence, cache and re-anchoring customizations are gone. `szum-unpin`
  removes either kind; `szum-clear` takes `goal`, `context` or `all`.
- Pins in one buffer may not overlap or touch, so a goal cannot be pinned
  inside a context pin.
- Removed public surface: `szum-comments-user-message`,
  `szum-comments-instructions-history`, `szum-llm-truncated-p`,
  `szum-llm-max-output-budget`, `szum-llm-with-max-reasoning`, the reply
  plist's `:truncated` key and the truncation retry. Use
  `szum-llm-response-outcome` and `szum-llm-acceptable-p` for the verdict,
  `szum-prompt-plan` for prompt assembly, and `szum-llm-with-reasoning` for an
  explicit level. The result buffer is `*szum-transform result*`.
- `szum-instruments-fill-reasoning` is gone; `szum-llm-reasoning-default`
  replaces it; a stale setting of the old name does nothing.

## Layout

```
lisp/szum-llm-credentials.el   secret resolution (internal)
lisp/szum-llm-catalog.el       generated model rows (internal)
lisp/szum-llm.el               registry, wire formats, transport, classification, budgets
lisp/szum-prompt.el            prompt assembly
lisp/szum-transform.el         async span runner, atomic apply, result buffer, cancel
lisp/szum-pinboard.el          session pins as overlays, location and description
lisp/szum-draft.el             draft rendering and szum-draft-mode
lisp/szum-holes.el             szumHole marker and per-mode hole tokens
lisp/szum-specs.el             goal-block scanner for szumSpec and szumDenial
lisp/szum-patch.el             edit-block and solve validation and atomic apply
lisp/szum-instruments.el       pinning and refine/fill/consult/solve/send commands
lisp/szum-comments.el          comment scan, validation, constitutions, commands
lisp/szum-comments-region.el   region comment command
lisp/szum-text.el              text and deep-text commands
lisp/szum-trans.el             code-fragment transform command
scripts/generate-catalog.el    catalog generator
scripts/smoke-test.el          optional one-request live check (make smoke)
test/                          ERT suite (auto-discovered)
```
