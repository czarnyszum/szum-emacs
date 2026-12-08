# szum-emacs

LLM-backed tooling for Emacs. Every LLM request routes through one core
library, so request shaping, both wire formats, transport, response
classification and the asynchronous span-transform machinery exist once
instead of once per command.

## Packages

| Package | File | Purpose |
| --- | --- | --- |
| `szum-llm` | `lisp/szum-llm.el` | Model registry and selection, OpenAI/Anthropic payloads, reasoning request plumbing, async transport, response classification, request budgets |
| `szum-prompt` | `lisp/szum-prompt.el` | Prompt assembly: constitution, conventions, instructions, context and body into `:system` and `:user` strings |
| `szum-transform` | `lisp/szum-transform.el` | Generic asynchronous span runner: region-or-buffer target, stale guard, atomic apply, result buffer, cancel |
| `szum-pinboard` | `lisp/szum-pinboard.el` | Pinboard: pins of workspace fragments, per-workspace persistence, re-anchoring and staleness |
| `szum-draft` | `lisp/szum-draft.el` | Draft rendering and `szum-draft-mode`: the whole pinboard rebuilt as one request buffer |
| `szum-holes` | `lisp/szum-holes.el` | Hole marker and per-major-mode hole tokens, hole scanning with descriptions |
| `szum-patch` | `lisp/szum-patch.el` | Strict hunk protocol: validate a reply against the render record, then apply it atomically |
| `szum-instruments` | `lisp/szum-instruments.el` | `M-x szum-insert-goal`, `szum-pin-region`, `szum-pin-context`, `szum-remove-goal`, `szum-unpin`, `szum-refine`, `szum-fill`, `szum-consult`, `szum-send`, `szum-clear-goals`, `szum-clear-context`, `szum-clear-pinboard`, `szum-clear-stale`, and the instrument constitution |
| `szum-comments` | `lisp/szum-comments.el` | `M-x szum-comments` — rewrite the comments of the whole buffer |
| `szum-comments-region` | `lisp/szum-comments-region.el` | `M-x szum-comments-region` — the same, for the active region |
| `szum-text` | `lisp/szum-text.el` | `M-x szum-text` and `M-x szum-text-deep` — rewrite prose |

`szum-llm-credentials.el` (secret resolution) and `szum-llm-catalog.el`
(generated model rows) are internal files loaded by `szum-llm`, not user
commands. `szum-comments-region` requires `szum-comments`; the text commands
load `szum-prompt` and `szum-transform` themselves and both comment commands
do too. `szum-instruments` is the only file loaded for the pinboard
subsystem: it requires `szum-pinboard`, `szum-draft`, `szum-holes`,
`szum-patch`, `szum-prompt`, `szum-transform` and `szum-llm`. A command builds
prompts with `szum-prompt-plan`, hands a task plist to `szum-transform-run`,
and never talks to the transport or touches the buffer outside the runner:
`szum-transform` owns the async lifecycle, the stale guard, the result buffer
and the atomic replace primitives, and a command supplies an apply function
only when the reply needs parsing.

## Migration from the previous version

The shared modules changed some public names and behaviours:

- `szum-comments-region` is now zero-arg. The old `(beg end)` arguments are
  gone; interactive use is unchanged.
- Every command honours narrowing: only the accessible portion of the buffer
  is sent and replaced. `szum-comments` used to widen the buffer.
- Comment replies are validated as one comment in the buffer's own syntax. A
  reply block that would splice bare code under a comment is refused and the
  whole reply is shown, not applied.
- The apply path preserves the span's leading and trailing whitespace — a
  CRLF terminator stays CRLF — and refuses a reply that normalises to nothing
  instead of blanking the selection.

Public surface removed: `szum-comments-user-message`,
`szum-comments-instructions-history`, `szum-llm-truncated-p`,
`szum-llm-max-output-budget`, the success plist's `:truncated` key (branch on
`:outcome`), the truncation retry and the provider `:default-reasoning` flag.
Use `szum-prompt-plan` for prompt assembly and
`szum-prompt-instructions-history` for the shared instructions history (one
history for every command, so `M-p` recalls instructions across commands);
use `szum-llm-response-outcome` and `szum-llm-acceptable-p` for the reply
verdict, and `szum-llm-output-ceiling` and `szum-llm-granted-tokens` for
budgets. The result buffer is `*szum-transform result*`; it was
`*szum-comments result*`. `szum-comments-cancel` is retained as an alias for
`szum-transform-cancel`.

## Requirements

- Emacs 27.1 or newer (developed and tested against 27.1)
- The `curl` program, used for HTTP requests
- Network access to the provider
- An API key for at least one provider

No external Emacs packages are needed: `json`, `subr-x`, `cl-lib` and `ert`
are all built in.  Requests go through curl rather than url.el, because
url.el 27 aborts a request whose Authorization header receives a 401 and
never hands the provider's error body to the caller.

## Install

Add the checkout to `load-path` and load the command files.  Append this to
your init file (`~/.emacs`, `~/.emacs.d/init.el`, or wherever your
`user-init-file` lives):

```elisp
(add-to-list 'load-path "/home/zhxdmu/projects/szum-emacs/lisp")
(require 'szum-comments)        ; also loads szum-llm and the model catalog
(require 'szum-comments-region)
(require 'szum-text)            ; also loads szum-prompt and szum-transform
(require 'szum-instruments)     ; also loads pinboard, draft, holes and patch
```

Then either restart Emacs or evaluate the new lines in place:

```
M-x load-file RET ~/.emacs RET
```

Nothing is autoloaded: until these `require` forms run, the commands do not
exist.  That is deliberate — the package ships no autoloads file, so there is
no second place to keep in sync with the checkout.

Verify the load before trying a rewrite:

```elisp
(featurep 'szum-comments)                    ; => szum-comments
(featurep 'szum-text)                        ; => szum-text
(featurep 'szum-instruments)                 ; => szum-instruments
(length (szum-llm-model-ids))                ; => 18
(commandp 'szum-comments-region)             ; => t
(commandp 'szum-text-deep)                   ; => t
(commandp 'szum-refine)                      ; => t
```

With `use-package` the same thing:

```elisp
(use-package szum-comments
  :load-path "/home/zhxdmu/projects/szum-emacs/lisp")

(use-package szum-comments-region
  :load-path "/home/zhxdmu/projects/szum-emacs/lisp"
  :after szum-comments)

(use-package szum-text
  :load-path "/home/zhxdmu/projects/szum-emacs/lisp")

(use-package szum-instruments
  :load-path "/home/zhxdmu/projects/szum-emacs/lisp")
```

No keybindings are installed; bind them yourself if you want them:

```elisp
(global-set-key (kbd "C-c s c") #'szum-comments)
(global-set-key (kbd "C-c s r") #'szum-comments-region)
(global-set-key (kbd "C-c s t") #'szum-text)
(global-set-key (kbd "C-c s d") #'szum-text-deep)
```

If a command reports `no secret named DEEPSEEK_API_KEY`, Emacs cannot read
`~/.dsh/.credentials.yaml` (see below).  If it reports that `curl` is
required, the `PATH` of the Emacs process lacks `/usr/bin` — common for GUI
sessions started from a desktop launcher.

## Credentials

Keys are resolved by name on every request, so a rotated key is picked up
immediately. Lookup order:

1. the environment variable of that name (for example `$DEEPSEEK_API_KEY`);
2. the `refs:` block of `szum-llm-credentials-file`, which defaults to
   `~/.dsh/.credentials.yaml`.

```yaml
refs:
  DEEPSEEK_API_KEY: sk-...
  ROUTERAI_API_KEY: sk-...
```

The file is read on every request; nothing is cached, so a rotated key is
picked up by the next request. Only the flat `refs:` mapping is parsed, so no
YAML library is required. Secrets never appear in messages, buffers or logs.

Point `szum-llm-credentials-file` somewhere else if your keys live elsewhere.

## Models

`szum-llm-providers` maps provider ids to wire format, base URL, path and the
secret that authenticates them:

| Provider | Wire format | Base URL | Secret |
| --- | --- | --- | --- |
| `deepseek-official` | Anthropic Messages | `https://api.deepseek.com/anthropic` | `DEEPSEEK_API_KEY` |
| `routerai-anthropic` | Anthropic Messages | `https://routerai.ru/api` | `ROUTERAI_API_KEY` |
| `routerai-openai` | OpenAI Chat Completions | `https://routerai.ru/api/v1` | `ROUTERAI_API_KEY` |
| `moonshotai` | OpenAI Chat Completions | `https://api.moonshot.ai/v1` | `KIMI_K3` |

`szum-llm-models` is the registry of selectable models. An entry names a
provider and carries the wire model id, token budget, context window, output
ceiling and reasoning ladder; the provider supplies format, endpoint and
credentials:

```elisp
("opus-5.5"
 :label "opus-5.5"
 :provider "routerai-anthropic"
 :model "anthropic/claude-opus-5.5"
 :max-tokens 32768
 :context-window 1000000
 :max-output-tokens 200000
 :reasoning-levels ("minimal" "low" "medium" "high" "xhigh" "max")
 :reasoning-highest "max")
```

`:max-tokens` is a fallback ceiling for a legacy row that has no
`:max-output-tokens` (the two hand-written DeepSeek rows use 16384).
`:max-output-tokens` is the route's completion ceiling and normally the value
a request asks for; `:context-window` bounds the whole request. A per-model
cap can lower the ceiling: `glm-5.3` is capped at 131072 that way. The
optional fields are absent on models that describe none of this, and a
missing field never makes a row invalid.

Selection ids are lowercase and hyphenated: the row name, plus the version
from the model id when the row does not already carry one.  `Opus` with
`anthropic/claude-opus-5.5` becomes `opus-5.5`; `Astra` with
`openai/gpt-6.2-astra` becomes `astra-6.2`.

Eighteen models ship out of the box:

| Provider | Selection ids |
| --- | --- |
| `deepseek-official` | `deepseek-flash`, `deepseek-v4-pro` |
| `routerai-anthropic` | `opus-5.5`, `fable-5.2`, `sonnet-5.5` |
| `routerai-openai` | `astra-6.2`, `astra-pro-6.2`, `sol-6.2`, `sol-pro-6.2`, `qwen4-max`, `glm-5.3`, `glm-5.4`, `gemini-4-carbon`, `gemini-4-neon`, `gemini-3.8-flash`, `grok-4.7` |
| `moonshotai` | `kimi-k3`, `kimi-k3.1-pro` |

Sixteen of the eighteen rows are generated from the shared catalog in
[szum-dsh](https://github.com/czarnyszum/szum-dsh)
(`resources/kz-pure-models.json`), so ids, protocols, providers, context
windows, output ceilings and reasoning ladders match what the DSH plugins
route to. The generated file's header records the source document, commit and
capture date. The two `deepseek-official` rows are hand-written: the shared
resource has no DeepSeek rows and no reasoning data for them.

Regenerate after that catalog changes:

```sh
make catalog
# or
SZUM_CATALOG=/path/to/kz-pure-models.json make catalog
```

The default source is the sibling checkout `../szum-dsh`; point
`SZUM_CATALOG` at another path when the catalog lives elsewhere. The generator
validates the resource and fails with the offending row when reasoning,
context or ceiling data is missing, so a corrupt catalog never becomes a
partial model list. `lisp/szum-llm-catalog.el` is committed, so the package
needs no szum-dsh checkout at runtime.

Every rewriting command prompts through `szum-llm-select-model`, so a model
or provider added here appears in every command at once — no command code
changes.

Wire ids follow the provider: RouterAI takes the catalog id
(`qwen/qwen4-max`), Moonshot takes the bare Kimi id (`kimi-k3`). The generator
applies that mapping and keeps `qwen4-max` as a stable selection id.

`:format` accepts `openai` or `anthropic`. A new wire format needs one new
`pcase` arm in `szum-llm-build-payload`, `szum-llm-build-headers` and
`szum-llm-extract-text`; a new provider is one entry in
`szum-llm-providers`.

### Response budget

The invariant is the same on every route, with no exceptions:

```
granted = min(ceiling, context-room)
```

`szum-llm-request-budget` computes it from the model's `:max-output-tokens`
(a legacy row falls back to `:max-tokens`), the per-model cap, and the model's
`:context-window` less the whole request — system prompt and payload, plus a
small slack. The expected answer size, including the deep rewrite's 1.5x
expansion, only decides whether the selection can fit at all; it never lowers
the requested budget.

The cap is always sent, never omitted, under the provider's own field name:
`max_completion_tokens` for `routerai-openai`; `max_tokens` for `moonshotai`
and both Anthropic-format providers (`deepseek-official` and
`routerai-anthropic`). Omitting it makes an OpenAI-compatible proxy fall back
to a small model default, which silently truncates.

Ceilings in the shipped catalog: the three Claude rows request 200000;
`qwen4-max` 393216; `grok-4.7` 450000; `glm-5.3` 131072 (a deliberate
per-model cap, because the model tops out at 131072 even though RouterAI
accepted 200000 there); the remaining RouterAI rows sit between 32768 and
200000. The hand-written DeepSeek rows have 16384, where `:max-tokens`
doubles as the ceiling.

These ceilings are grounded in eight short live RouterAI calls on 2026-12-08:
`opus-5.5`, `fable-5.2` and `sonnet-5.5` each accepted `max_tokens: 200000`;
`glm-5.3` accepted 131072 and 200000; the Anthropic adaptive-thinking request
(`thinking` plus `output_config.effort`) and the OpenAI `reasoning_effort`
parameter were accepted; every call returned HTTP 200 with a complete answer
(`end_turn`/`stop`). The earlier 128000 cap on the Claude rows was a
precaution, not a provider limit.

A reply truncated at the granted budget is never applied: it is shown in
`*szum-transform result*` with the header `not applied: truncated at N tokens`.
There is no escalation and no second request; the maximum was already asked
for, so a truncated reply cannot be completed within the route's budget.

The timeout derives from the granted budget: `szum-llm-timeout` seconds plus
`szum-llm-timeout-per-ktoken` per 1000 tokens of input estimate plus granted
budget, capped at `szum-llm-timeout-max`. With the defaults that is
`60 + ceil(20 * (input-tokens + granted) / 1000)`, capped at 1800, where input
tokens are estimated at one token per four characters for the system prompt
plus the payload. With a 1 KB selection and a 0.5 KB system prompt, a
200000-token ceiling computes about 4070 s and is capped to 1800 s; a
16384-token DeepSeek request computes 396 s; `gemini-4-carbon`'s 32768-token
ceiling computes 724 s.

### Reasoning levels

A model that exposes reasoning carries an ordered ladder, lowest to highest:
`minimal < low < medium < high < xhigh < max`. `:reasoning-highest` is the
top level **that row** takes: `max` on 13 of the 16 generated rows, `high` on
the three Gemini rows. Use the field; never assume `max`.

`szum-text-deep` requests the chosen model's highest level through
`szum-llm-with-max-reasoning`. A model that advertises no levels (only the two
hand-written DeepSeek rows) is rejected with an actionable `user-error`
before any request is sent, and the buffer is untouched.

The level reaches the provider verbatim, with no numeric table and no
`budget_tokens`:

| Wire format | Request body entries added |
| --- | --- |
| `anthropic` | `thinking: {type: "adaptive", display: "summarized"}` and `output_config: {effort: LEVEL}` |
| `openai` (RouterAI OpenAI and Moonshot) | `reasoning_effort: LEVEL` |

A command that requests no level adds no reasoning entries at all, so the
provider's own default applies. The `szum-text` and `szum-comments` commands
send no reasoning parameters.

The request body shape follows the installed DSH/pi-ai build, and the live
RouterAI calls above confirmed the parameters are accepted: the Anthropic
route returns a thinking block and a complete answer when adaptive thinking
is requested, and the OpenAI route returns reasoning content with
`reasoning_effort`. Whether a model reasons when no level is requested
varies per model — in the probes `fable-5.2` and `glm-5.3` produced reasoning
unasked while `opus-5.5` and `sonnet-5.5` did not — so no route-level default
is assumed.

## Usage

- `M-x szum-text` — fix grammar and improve clarity in the active region, or
  in the whole buffer when no region is active. Prompts for a model.
- `M-x szum-text-deep` — rewrite the active region, or the whole buffer, in
  depth. Prompts for a model and for optional additional instructions;
  improves the style and expands the text to about 1.5 times its original
  length, at the model's highest reasoning level.
- `M-x szum-comments` — rewrite the comments of the entire buffer.
- `M-x szum-comments-region` — rewrite the comments of the active region.
- `M-x szum-transform-cancel` — abandon the request running in the current
  buffer; works for every command.
- `M-x szum-comments-cancel` — a kept alias for `szum-transform-cancel`.

Every command that needs a model prompts for one over `szum-llm-models`,
defaulting to `szum-llm-model-default`, else the model used last time, else
the first entry. `szum-text-deep` and the comment commands also prompt for
optional **Additional instructions**: free-form text, `RET` to skip. The
prompts keep `M-p` history: model choices are per session, and one
instructions history is shared by every command through
`szum-prompt-instructions-history`.

The request runs asynchronously, so Emacs stays usable. When the answer
arrives the target span is replaced in place; a single `undo` restores the
previous text. An answer that must not be applied (cut off, refused, or
stopped for another reason) is shown in `*szum-transform result*` instead.
Only the accessible portion of the buffer is used, so narrowing restricts
what is sent and replaced.

### Comment rewriting

Both comment commands scan the span with the major mode's comment syntax and
send only the comments, never the whole file. Each comment becomes a numbered
record with up to two lines of following code as context:

```
@1
// adds two numbers
--
fn add(a: i32, b: i32) -> i32 {
==
```

The model answers with one block per id: the same `@N` line, the rewritten
comment, then `--`. A block is accepted only if it is one comment in the
buffer's own syntax: a line-comment reply must start every non-blank line
with the comment opener, and a block-comment reply must be a single properly
closed block. Bare code spliced under a comment is refused and the whole
reply is shown instead of applied. The line-vs-block style is read from the
buffer's syntax table, so Haskell `{- | ... -}` works. Accepted blocks are
spliced back into their own spans; a comment whose id is missing from the
reply is left byte-identical. Because only comment spans are written, this
path cannot change code. When a mode installs its comment syntax through
`syntax-propertize`, the validator falls back to the `comment-end` rule and
then to the line rule.

Comments matching `szum-comments-protected-comment-regexps` — shebangs,
Emacs modelines, SPDX and copyright notices, pragmas, lint directives — are
neither sent nor changed. A span with no unprotected comments makes no
request at all. A mode without comment syntax falls back to the original
whole-span request, which uses `szum-comments-constitution`.

### Text rewriting

`szum-text` is an edit: it fixes grammar, spelling and punctuation and makes
the text clearer while keeping the author's meaning, terminology, tone and
level of detail. It does not expand the text or add facts.

`szum-text-deep` is a rewrite: it improves the style and expands the text to
about 1.5 times its original length, following the additional instructions.
That ratio is an instruction to the model, not a check on the reply.

Both act on the active region, or on the whole buffer when no region is
active; narrowing restricts the span. The answer replaces the target span
atomically, and the reply is unfenced unless the original span is itself a
fenced block. Before any request, both build the prompt plan and size the
request with `szum-llm-request-budget`, counting the system prompt and the
payload against the model's context window. Both request the largest budget
the route accepts; the expected size (1.5x for the deep rewrite, 1.0
otherwise) is used only to refuse a selection that cannot fit. For a given
selection the two commands normally ask for the same ceiling, and the deep
command simply refuses earlier on large selections. `szum-text-deep` also
refuses a model with no reasoning levels:

```
szum-llm: model deepseek-v4-pro advertises no reasoning levels; choose a model that does (e.g. opus-5.5, fable-5.2, astra-6.2)
```

### Pinboard and instruments

The pinboard holds references to fragments of the workspace and is the source
of truth for every instrument: the draft buffer is rebuilt from it at every
call, so hand edits to the draft do not survive. A pin is stored as a file,
its position and its text; when the file shifts, the text is searched for near
the remembered position and the pin follows it. A pin whose text is gone is
reported stale and kept, and a request is refused while any pin is stale. A
pin is re-resolved before a request is sent and before a reply is applied, so
a goal whose text only drifted near its remembered position still applies; a
goal whose body really changed still refuses the reply.
Persistent pins are saved in `.szum/pinboard.eld` in the workspace and come
first in every draft; context pins follow, then the goals. Persistent and
context pins are read-only; of the goal pins, only the ones a request names may
be changed by the model.

- `M-x szum-insert-goal` — pin the fragment at point as a goal.
- `M-x szum-pin-region` — pin the fragment at point as read-only context.
- `M-x szum-pin-context` — pin it as persistent read-only context.
- `M-x szum-remove-goal` — remove a goal pin.
- `M-x szum-unpin` — remove a context or persistent pin.
- `M-x szum-refine` — decompose one or more goals into subgoals, adding
  intermediate types and functions; the bodies it leaves unimplemented become
  holes.
- `M-x szum-fill` — fill the holes of one or more goals with working code.
- `M-x szum-consult` — answer the question in one or more goals, without
  editing.
- `M-x szum-send` — retry or deliberately re-send the request stored in the
  draft.
- `M-x szum-clear-goals` — remove every goal pin, keeping context and
  persistent pins.
- `M-x szum-clear-context` — remove every context and persistent pin, keeping
  the goals.
- `M-x szum-clear-pinboard` — remove every pin.
- `M-x szum-clear-stale` — remove the pins that no longer resolve.

The clear commands ask for confirmation, report how many pins were removed,
and show the refreshed draft, so an empty pinboard renders as
`0 pins`; with nothing of the selected kind on the pinboard they only message
that there is nothing to remove. `szum-clear-stale` re-resolves the pinboard
against the live buffers first, so a pin whose text merely drifted with the
file is fresh and kept, while a really missing, ambiguous or gone-file pin is
removed.

The pinning commands also render the pinboard into the draft buffer and show
it: the first one creates the draft, and every pinboard change refreshes it, so
the draft is a live view of the pins. They take the active region, else the
`defun` at point, else the whole buffer when
`szum-instruments-whole-buffer-when-empty` is non-nil.

`refine`, `fill` and `consult` change no pins, so they need no review step,
and one request may name several goals. They resolve the target before
prompting for a model, so a wrong target costs no model prompt: without a
prefix argument the target is the pin at point in the draft, or a pin chosen
with completion elsewhere; `C-u` names every goal pin; `C-u C-u` selects
several goal pins with completion, with descriptions kept comma-free so a
fragment such as `f(a, b)` stays one candidate. The command then validates the
pinboard, renders the draft once more to include pin changes since the last
render, and sends at once; the request lists the named ids in ascending order.

A fill is strict about the goals it names: every named goal must have a hole,
and a goal without one is reported by id instead of being filled. With `C-u`
the goals without a hole are skipped with a message, and the command refuses
only when no goal with a hole remains. `refine` and `consult` ask for the
model's highest reasoning level; `fill` requests none. A goal written by
`refine` marks an unimplemented body with `szum-hole` followed by a quoted
description on the same line, and the per-major-mode tokens in
`szum-hole-tokens` (Haskell's `undefined`, Rust's `todo!()`, and so on) are
holes too. Each named goal is refined independently and the definitions added
belong inside that goal; a helper two goals need goes in the first named goal
that needs it. A consult answer has one prose section per named goal, each
headed `Goal fragment <id>:`, and a single goal gets plain prose.

The draft buffer is read-only, and its fragment headers are buttons that jump
to the pinned text. `g` rebuilds the draft from the pinboard and `q` buries it.
`szum-send` re-validates the stored request against the current pinboard,
rebuilds the draft and sends: use it to retry after a failure or a cancellation,
or to re-send deliberately. The request, target and model stay stored after a
send. A reply is validated against the render record and the named goal set
before anything is written: the model answers with hunks that edit named goal
fragments, and a hunk in a read-only pin, an unknown pin, a goal the request
does not name or a malformed line makes the whole reply unusable. A `refine` or
`fill` reply is applied to the source buffers, never to the files on disk; a
`consult` answer is shown in `*szum consult*`. A second send is refused while
one is in flight; cancel the first with `szum-transform-cancel` to send again.

`szum-instruments-constitution` is sent verbatim: a value saved before
multi-goal support keeps its old wording and will not describe the named-goal
rules, so reset or update it after upgrading.

## What the model is asked to do

The comment commands use two constitutions. The comment-extraction path uses
`szum-comments-comment-constitution`: a numbered-record editor with the same
rules (fix grammar, extend, keep the delimiters, never merge or renumber). The
whole-span fallback uses `szum-comments-constitution`, which turns the model
into a technical editor whose only job is the comments:

- fix grammar, spelling and punctuation;
- extend each comment with the explanation a reader needs — intent,
  preconditions, invariants, units, error behaviour, edge cases, trade-offs;
- never add comments to undocumented code and never delete comments;
- leave code, indentation and comment delimiters untouched;
- return the source only, with no Markdown fences and no commentary.

The per-language convention is appended to the fallback constitution; the
comment-extraction prompt carries its own Rust and Haskell rules.

### Text prompts

`szum-text-constitution` asks for an edit: correct grammar, spelling and
punctuation; make the prose clearer; keep meaning, terminology, tone, level of
detail, structure and formatting; add no facts and drop none; return only the
text.

`szum-text-deep-constitution` asks for a complete rewrite: improve style and
organise the prose better, expand it to about 1.5 times its length with the
explanation a reader needs (intent, consequences, conditions, examples,
reasoning), never pad or invent facts, honour the additional instructions, and
return only the text. Both constitutions forbid Markdown fences and
commentary. On the plain-rewrite path the runner strips fences from a reply
only when the original span is not itself fenced; a span that begins with a
fence after any blank lines keeps its own delimiters. When a reply contains
no fence lines it is used as ordinary text. If the trimmed reply opens with a
fence line and its last non-blank line is a closing fence of the same marker —
an indented closer counts, a mismatched or malformed one does not — the text
between them is used. Anything else that contains fence lines is refused
rather than applied: an unterminated fence, a malformed closer, a fenced
block preceded by other text, or prose after the closing fence. The result is
a property worth relying on: a fence delimiter from the model's wrapper is
never written into a buffer. When the rule cannot decide, the reply is shown
in `*szum-transform result*` and the selection is left untouched. Complete
fence lines — a run of three or more marker characters — that sit *inside* a
complete block are treated as content, so a Markdown answer containing a code
fence still works. A shorter one- or two-character fence-like line inside the
wrapper makes the reply ambiguous and is refused. An empty body is refused.

## Language conventions

The comment commands detect the language from the major mode, then the file
extension; other text commands do not detect a language.

| Language | Detected by | Output convention |
| --- | --- | --- |
| Rust | `rust-mode`, `rust-ts-mode`, `rustic-mode`, `.rs` | rustdoc: `///` for items, `//!` for modules |
| Haskell | `haskell-mode`, `haskell-ts-mode`, literate modes, `.hs`, `.lhs` | Haddock: `-- \|`, `-- ^`, `{- \| ... -}` |
| Anything else | — | the comment syntax already used in the file |

The major mode wins; the file extension is the fallback. `szum-comments-language`
is the entry point, so new languages are one `cond` arm plus one rule string.

## Safety

- The response is applied only if the buffer's modification tick is
  unchanged since the request; otherwise the result is discarded with a
  message.
- Model and additional-instructions prompts happen while the command is
  building its request, before the shared runner checks for an in-flight
  request or a read-only buffer. A refusal for either condition therefore
  appears after the prompts, not instead of them.
- A second request in the same buffer is refused while one is in flight;
  read-only buffers are refused.
- A blank selection makes no request. `szum-text` and `szum-text-deep` signal
  `user-error "there is no text to rewrite"`. `szum-comments` signals the same
  error in a mode without comment syntax (its whole-span fallback), while in a
  comment-mode buffer it reports `szum-comments: no comments found` as a
  message when nothing unprotected can be sent.
- The target span is captured as markers before any prompt. An insertion
  exactly at either edge lands inside the span, so text typed at the start or
  the end while a prompt is open becomes part of the rewritten span rather
  than being left outside it.
- In the comment-extraction path only matched comment spans are written, so
  code cannot change. A reply block that is not exactly one comment in the
  buffer's syntax (bare code under a comment, an unterminated block) is
  rejected and the whole reply is shown instead of being applied.
- An instrument reply edits buffers, never files: the edited buffers stay
  modified and unsaved until saved by hand, and one `undo` rejects the change.
  The whole reply is validated against the render record before any buffer is
  written, so a hunk in a read-only fragment, an unknown fragment id, a goal
  the request does not name or a malformed line leaves every buffer untouched
  and shows the reply in `*szum-transform result*` instead.
- A non-2xx response leaves the buffer untouched and reports the provider's
  error message.
- Every reply is classified as complete, truncated, refused, stopped or
  unknown (no stop reason), and `szum-llm-acceptable-p` is the single gate.
  Only complete and unknown replies are applied; a truncated, refused or
  otherwise stopped reply is shown in `*szum-transform result*` and never
  applied, so a partial answer cannot damage the buffer.
- A truncated reply is never applied: it is shown in
  `*szum-transform result*` and the buffer is untouched (see Response budget
  above).
- The replacement is atomic and one `undo` restores the previous text. For the
  plain-rewrite path (both text commands and the whole-span comment fallback)
  the replaced span keeps its leading ASCII whitespace verbatim — space, tab,
  newline, carriage return, form feed and vertical tab; leading Unicode
  spaces such as U+00A0 and U+3000 are not preserved — and its trailing
  whitespace shape: the last newline terminator, CRLF or LF, is re-emitted
  unchanged with any indentation after it, otherwise the trailing whitespace
  run is kept. The reply's own edge whitespace is dropped. A reply that
  normalises to whitespace only is refused and shown, so it cannot blank the
  selection. The prompt still sends the selected text trimmed.
- Spans below 8192 characters (the larger of the selection and the reply)
  go through `replace-buffer-contents`, whose refined diff is time- and
  cost-bounded (0.5 s and 10000 comparison costs). At 8192 or above, the span
  is replaced wholesale with `delete-region` and one insertion, inside the
  same change group: linear, milliseconds even for hundreds of kilobytes, but
  markers and overlays wholly inside the replaced span collapse to its start
  boundary instead of tracking the new text. Markers and overlays outside the
  span survive and shift correctly on both paths. Point placement depends on
  the path. A wholesale replacement always leaves point at the end of the
  replacement. A refined replacement maps point through the diff: text that
  did not change leaves point where it was, text inside a changed hunk maps
  to the start of that hunk. Comment splicing uses
  one delete-and-insert edit per comment span, so the marker caveat applies to
  each rewritten comment.
- `M-x szum-transform-cancel` stops waiting for the answer in the current
  buffer; an answer that still arrives is ignored, and the request itself is
  not stopped. `M-x szum-comments-cancel` is kept as an alias.

## Customization

| Variable | Default | Meaning |
| --- | --- | --- |
| `szum-llm-models` | 18 entries | Model registry |
| `szum-llm-model-default` | `nil` | Pinned default; nil uses the most recent model |
| `szum-llm-credentials-file` | `~/.dsh/.credentials.yaml` | Secret store |
| `szum-llm-timeout` | `60` | Floor for the computed deadline, in seconds |
| `szum-llm-timeout-per-ktoken` | `20` | Seconds added per 1000 estimated tokens |
| `szum-llm-timeout-max` | `1800` | Ceiling for the computed deadline |
| `szum-comments-constitution` | see `lisp/szum-comments.el` | Whole-span fallback system prompt |
| `szum-comments-comment-constitution` | see `lisp/szum-comments.el` | Comment-extraction system prompt |
| `szum-comments-protected-comment-regexps` | shebangs, modelines, SPDX, pragmas, lint directives | Comments never sent or changed |
| `szum-text-constitution` | see `lisp/szum-text.el` | System prompt for `szum-text` |
| `szum-text-deep-constitution` | see `lisp/szum-text.el` | System prompt for `szum-text-deep` |
| `szum-instruments-constitution` | see `lisp/szum-instruments.el` | System prompt sent with every instrument request |
| `szum-instruments-whole-buffer-when-empty` | `nil` | Pin the whole buffer when there is no region and no `defun` |

Faces:

| Face | Default | Meaning |
| --- | --- | --- |
| `szum-draft-goal` | green foreground | Header lines of goal fragments in the draft, the fragments the model may change |

Two more knobs are variables rather than defcustoms: set
`szum-prompt-instructions-history` to seed the shared instructions history, and
`szum-llm-http-function` to replace the HTTP transport (the tests use it to
stub the network; set it with `setq`).

## Tests

```sh
make test      # ERT suite, no network
make compile   # byte-compile, warnings visible
make smoke     # one optional live request, never part of make test
```

`test/run-tests.el` loads every `test/szum-*-tests.el`, so a new module adds
its own test file and needs no registration. `test/szum-test-helpers.el`
holds shared fixtures and is deliberately not a suite: the runner matches
only `szum-*-tests.el`. The suite runs 218 tests (62 llm, 11 prompt, 42
transform, 51 comments, 32 text, 13 instruments, 7 patch) and covers payloads
and headers for both wire formats, reasoning payloads per format, response
classification, error reporting, token estimates and the request-budget
arithmetic, Markdown-fence stripping, secret resolution, prompt assembly, the
transform runner (span markers, stale answers, cancellations, edge whitespace,
atomic apply, the wholesale path), both comment and text commands end to end
with a stubbed transport, the patch applier (malformed replies, out-of-set
hunks, boundary hunks, the final empty context line, mid-line begin
insertion, and re-anchoring a drifted or trailing-whitespace pin while a
really edited goal still refuses), and the instruments: deterministic draft
rendering, pin
re-anchoring and staleness, whole-reply refusal on a read-only fragment,
buffer-not-file application, hole detection, the in-flight send guard, the
fill pre-flight hole check, the `C-u` all-goals fill that keeps only the
hole-bearing goals, the bulk clear commands that keep the unselected kinds
and render the empty `0 pins` draft, `szum-clear-stale` removing only the
pins that no longer resolve, and goal-fragment header highlighting in the
draft.

`make smoke` makes one real request with the configured credential and checks
that the answer comes back `:complete`. It is manual and optional, never part
of `make test`, and skips cleanly with exit status 0 when no credential is
available. `SZUM_SMOKE_MODEL` selects the model (default `deepseek-flash`) and
`SZUM_SMOKE_TIMEOUT` bounds the wait in seconds (default 120). It prints the
outcome and the granted response budget, and exits non-zero unless the answer
was complete.

## Limitations

- No streaming: the answer arrives in one piece after the request completes.
  That is deliberate.
- One turn only — no conversation history between invocations.
- The 1.5x expansion of `szum-text-deep` is a prompt instruction, not
  enforced: the reply may be shorter or longer. There is no length check.
- `M-x szum-transform-cancel` only abandons the answer. The HTTP request
  keeps running until it completes or reaches its timeout, up to
  `szum-llm-timeout-max` (1800 s by default); the curl child is not killed.
- The size guard and the deadline use a coarse estimate of one token per four
  characters, not a tokenizer. The guard counts the system prompt and the
  payload against the context window, so estimate error can still let a
  boundary-large selection exceed the model's real limit.
- A reply with no stop reason is classified `:unknown` and is applied. A
  provider or proxy that strips the stop reason from a truncated body would
  therefore let a cut-off answer through.
- Every request asks for the largest budget the route accepts (and the
  context window leaves), so a reply can still be truncated at that ceiling;
  a truncated reply is shown and never applied.
- A maximum-budget request can reach the `szum-llm-timeout-max` ceiling
  (1800 s by default); rows with smaller ceilings finish sooner.
- The normal comment path sends comments plus two lines of context each, not
  the whole file. A mode without comment syntax falls back to sending the
  whole span, whose size is then checked like any other request.
- No side-by-side diff preview; undo is the review mechanism.
- Only text responses are read; tool calls and images are ignored.
- The wire shape of the request follows the DSH/pi-ai build; the live probes
  confirmed RouterAI accepts the reasoning parameters, but other providers
  were not probed.

## Layout

```
lisp/szum-llm-credentials.el   secret resolution (internal)
lisp/szum-llm-catalog.el       generated model rows (internal)
lisp/szum-llm.el               registry, wire formats, transport, response classification, budgets
lisp/szum-prompt.el            prompt assembly
lisp/szum-transform.el         async span runner, atomic apply, result buffer, cancel
lisp/szum-pinboard.el          pins, per-workspace persistence, re-anchoring
lisp/szum-draft.el             draft rendering and szum-draft-mode
lisp/szum-holes.el             hole marker and per-major-mode hole tokens
lisp/szum-patch.el             strict hunk validation and atomic apply
lisp/szum-instruments.el       pinning and refine/fill/consult/send commands
lisp/szum-comments.el          comment scan/parse/validation, constitutions, comment commands
lisp/szum-comments-region.el   region comment command
lisp/szum-text.el              text and deep-text commands
scripts/generate-catalog.el    catalog generator
scripts/smoke-test.el          optional one-request live check (make smoke)
test/                          ERT suite (auto-discovered); szum-test-helpers.el holds shared fixtures
test/szum-instruments-tests.el instruments suite
test/szum-patch-tests.el       patch protocol suite
```
