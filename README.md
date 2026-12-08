# szum-emacs

LLM-backed tooling for Emacs. Every LLM request routes through one core
library, so request shaping, both wire formats, transport, response
classification and the asynchronous span-transform machinery exist once
instead of once per command.

## Packages

| Package | File | Purpose |
| --- | --- | --- |
| `szum-llm` | `lisp/szum-llm.el` | Model registry and selection, OpenAI/Anthropic payloads, reasoning request plumbing, async transport, response classification, size guard |
| `szum-prompt` | `lisp/szum-prompt.el` | Prompt assembly: constitution, conventions, instructions, context and body into `:system` and `:user` strings |
| `szum-transform` | `lisp/szum-transform.el` | Generic asynchronous span runner: region-or-buffer target, stale guard, atomic apply, result buffer, cancel |
| `szum-comments` | `lisp/szum-comments.el` | `M-x szum-comments` — rewrite the comments of the whole buffer |
| `szum-comments-region` | `lisp/szum-comments-region.el` | `M-x szum-comments-region` — the same, for the active region |
| `szum-text` | `lisp/szum-text.el` | `M-x szum-text` and `M-x szum-text-deep` — rewrite prose |

`szum-llm-credentials.el` (secret resolution) and `szum-llm-catalog.el`
(generated model rows) are internal files loaded by `szum-llm`, not user
commands. `szum-comments-region` requires `szum-comments`; the text commands
load `szum-prompt` and `szum-transform` themselves and both comment commands
do too. A command builds prompts with `szum-prompt-plan`, hands a task plist
to `szum-transform-run`, and never talks to the transport or touches the
buffer outside the runner: `szum-transform` owns the async lifecycle, the
stale guard, the result buffer and the atomic replace primitives, and a
command supplies an apply function only when the reply needs parsing.

## Migration from the previous version

Two public names were removed when the shared modules were extracted:
`szum-comments-user-message` and `szum-comments-instructions-history`.

- Build requests with `szum-prompt-plan` instead of
  `szum-comments-user-message`.
- Use `szum-prompt-instructions-history` instead of
  `szum-comments-instructions-history`. One history is shared by every
  command, so `M-p` recalls instructions across commands.
- The result buffer is `*szum-transform result*`; it was
  `*szum-comments result*`.
- `szum-comments-cancel` is retained as an alias for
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
(length (szum-llm-model-ids))                ; => 18
(commandp 'szum-comments-region)             ; => t
(commandp 'szum-text-deep)                   ; => t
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

`:max-tokens` is the base response budget. Generated rows keep it at 32768;
`szum-text-deep` raises the request's budget when the expected answer is
larger (see below). `:max-output-tokens` is the provider's advertised
completion ceiling; `:context-window` is the model's context window, used by
the size guard. The optional fields
are absent on models that describe none of this, and a missing field never
makes a row invalid.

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

The body shape above was checked against the request bodies the installed
pi-ai build generates. RouterAI's server-side interpretation of
`output_config.effort` was not verified over the network.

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
comment, then `--`. The client parses the reply line by line, checks that
every block still starts with a comment delimiter, and splices each comment
back into its own span. A comment whose id is missing from the reply is left
byte-identical. Because only comment spans are written, this path cannot
change code.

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
active. The answer replaces the target span atomically, and the reply is
unfenced unless the original span is itself a fenced block. Before any
request, both compute a coarse token estimate — `szum-llm-estimate-tokens`,
one token per four characters — and adjust the response budget through
`szum-llm-request-budget`:
`szum-text-deep` raises it for the expected 1.5x answer, capped by the
model's `:max-output-tokens`, and both reject a selection whose estimated
input plus output would not fit `:context-window` or the output ceiling.
`szum-text-deep` refuses the two DeepSeek rows because they advertise no
reasoning levels:

```
szum-llm: model deepseek-v4-pro advertises no reasoning levels; choose a model that does (e.g. opus-5.5, fable-5.2, astra-6.2)
```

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
commentary. The runner strips one wrapping fence from a reply only when the
original span was not itself fenced. Fence detection allows leading
whitespace, so a fenced block that begins after blank lines is still
recognised and keeps its fences.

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
- In the comment-extraction path only matched comment spans are written, so
  code cannot change. A reply block that does not look like a comment is
  rejected and the whole reply is shown instead of being applied.
- A non-2xx response leaves the buffer untouched and reports the provider's
  error message.
- Every reply is classified as complete, truncated, refused, stopped or
  unknown (no stop reason), and `szum-llm-acceptable-p` is the single gate.
  Only complete and unknown replies are applied; a truncated, refused or
  otherwise stopped reply is shown in `*szum-transform result*` and never
  applied, so a partial answer cannot damage the buffer.
- The replacement is atomic and one `undo` restores the previous text. For the
  plain-rewrite path (both text commands and the whole-span comment fallback)
  the replaced span keeps its exact leading ASCII whitespace whatever the
  model returns — space, tab, newline, carriage return, form feed and
  vertical tab; leading Unicode spaces such as U+00A0 and U+3000 are not
  preserved — the model's own leading whitespace is dropped, and the reply
  takes
  the span's trailing-newline shape (exactly one newline when the span ends
  with one, none otherwise). The prompt still sends the selected text
  trimmed.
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

Two more knobs are variables rather than defcustoms: set
`szum-prompt-instructions-history` to seed the shared instructions history, and
`szum-llm-http-function` to replace the HTTP transport (the tests use it to
stub the network; set it with `setq`).

## Tests

```sh
make test      # ERT suite, no network
make compile   # byte-compile, warnings visible
```

`test/run-tests.el` loads every `test/szum-*-tests.el`, so a new module adds
its own test file and needs no registration. The suite runs 151 tests (48
llm, 11 prompt, 27 transform, 40 comments, 25 text) and covers payloads and
headers for both wire formats, reasoning payloads per format, response
classification, error reporting, token estimates and the request-budget
guard, Markdown-fence stripping, secret resolution, prompt assembly, the
transform runner (targets, stale answers, cancellations, edge whitespace,
atomic apply, the wholesale path), and both comment and text commands end to
end with a stubbed transport.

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
  characters, not a tokenizer. The guard counts only the selected text, not
  the system prompt, constitution or additional instructions, so a selection
  at the boundary can pass the guard and still be rejected or cut off by the
  provider.
- A reply with no stop reason is classified `:unknown` and is applied. A
  provider or proxy that strips the stop reason from a truncated body would
  therefore let a cut-off answer through.
- `szum-text-deep` raises the response budget to fit the expected answer, but
  a reply can still be cut off at the ceiling; a cut-off reply is shown, never
  applied.
- The deadline grows with the request: `szum-llm-timeout` seconds as a floor,
  plus `szum-llm-timeout-per-ktoken` per 1000 tokens of estimated work, capped
  at `szum-llm-timeout-max`.  A 1 KB whole-span request gets about 90 s, a
  40 KB one about 590 s; the comment-extraction path is far smaller.
- The normal comment path sends comments plus two lines of context each, not
  the whole file. A mode without comment syntax falls back to sending the
  whole span; the comment commands do not run the text size guard, so a very
  large file in such a mode can exceed a model's context window.
- No side-by-side diff preview; undo is the review mechanism.
- Only text responses are read; tool calls and images are ignored.
- Extraction of request bodies follows the DSH/pi-ai request shape; how
  providers interpret the reasoning parameters was not verified over the
  network.

## Layout

```
lisp/szum-llm-credentials.el   secret resolution (internal)
lisp/szum-llm-catalog.el       generated model rows (internal)
lisp/szum-llm.el               registry, wire formats, transport, response classification, size guard
lisp/szum-prompt.el            prompt assembly
lisp/szum-transform.el         async span runner, atomic apply, result buffer, cancel
lisp/szum-comments.el          comment scan/parse, constitutions, comment commands
lisp/szum-comments-region.el   region comment command
lisp/szum-text.el              text and deep-text commands
scripts/generate-catalog.el    catalog generator
test/                          ERT suite (auto-discovered)
```
