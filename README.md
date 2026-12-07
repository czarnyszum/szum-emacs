# szum-emacs

LLM-backed tooling for Emacs. Every plugin routes its API calls through one
core library, so request shaping, both wire formats, transport and response
parsing exist once instead of once per plugin.

## Packages

| Package | File | Purpose |
| --- | --- | --- |
| `szum-llm` | `lisp/szum-llm.el` | Model registry and selection, OpenAI/Anthropic payloads, async transport, response extraction |
| `szum-comments` | `lisp/szum-comments.el` | `M-x szum-comments` — rewrite the comments of the whole buffer |
| `szum-comments-region` | `lisp/szum-comments-region.el` | `M-x szum-comments-region` — the same, for the active region |

`szum-comments-region` requires `szum-comments`, which is where the shared
constitution, language detection and request machinery live.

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

Add the checkout to `load-path` and load both command files.  Append this to
your init file (`~/.emacs`, `~/.emacs.d/init.el`, or wherever your
`user-init-file` lives):

```elisp
(add-to-list 'load-path "/home/zhxdmu/projects/szum-emacs/lisp")
(require 'szum-comments)        ; also loads szum-llm and the model catalog
(require 'szum-comments-region)
```

Then either restart Emacs or evaluate the new lines in place:

```
M-x load-file RET ~/.emacs RET
```

Nothing is autoloaded: until these `require` forms run, `M-x szum-comments`
does not exist.  That is deliberate — the package ships no autoloads file, so
there is no second place to keep in sync with the checkout.

Verify the load before trying a rewrite:

```elisp
(featurep 'szum-comments)                    ; => szum-comments
(length (szum-llm-model-ids))                ; => 18
(commandp 'szum-comments-region)             ; => t
```

With `use-package` the same thing:

```elisp
(use-package szum-comments
  :load-path "/home/zhxdmu/projects/szum-emacs/lisp")

(use-package szum-comments-region
  :load-path "/home/zhxdmu/projects/szum-emacs/lisp"
  :after szum-comments)
```

No keybindings are installed; bind them yourself if you want them:

```elisp
(global-set-key (kbd "C-c s c") #'szum-comments)
(global-set-key (kbd "C-c s r") #'szum-comments-region)
```

If `M-x szum-comments` reports `no secret named DEEPSEEK_API_KEY`, Emacs
cannot read `~/.dsh/.credentials.yaml` (see below).  If it reports that
`curl` is required, the `PATH` of the Emacs process lacks `/usr/bin` — common
for GUI sessions started from a desktop launcher.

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

The file is re-read when its modification time changes. Only the flat
`refs:` mapping is parsed, so no YAML library is required. Secrets never
appear in messages, buffers or logs.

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
provider and carries the wire model id, token budget and label; the provider
supplies format, endpoint and credentials:

```elisp
("opus-5.5"
 :label "opus-5.5"
 :provider "routerai-anthropic"
 :model "anthropic/claude-opus-5.5"
 :max-tokens 32768
 :context-window 1000000)
```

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

The 16 RouterAI and Moonshot rows are generated from the shared catalog in
[szum-dsh](https://github.com/czarnyszum/szum-dsh)
(`resources/kz-pure-models.json`), so ids, protocols, providers, context
windows and output ceilings match what the DSH plugins route to. The generated
file's header records the source document, commit and capture date.

Regenerate after that catalog changes:

```sh
make catalog
# or
SZUM_CATALOG=/path/to/kz-pure-models.json make catalog
```

`lisp/szum-llm-catalog.el` is committed, so the package needs no szum-dsh
checkout at runtime.

Both commands prompt through `szum-llm-select-model`, so a model or provider
added here appears in every plugin at once — no plugin code changes.

Wire ids follow the provider: RouterAI takes the catalog id
(`qwen/qwen4-max`), Moonshot takes the bare Kimi id (`kimi-k3`). The generator
applies that mapping and keeps `qwen4-max` as a stable selection id.

`:format` accepts `openai` or `anthropic`. A new wire format needs one new
`pcase` arm in `szum-llm-build-payload`, `szum-llm-build-headers` and
`szum-llm-extract-text`; a new provider is one entry in
`szum-llm-providers`.

## Usage

- `M-x szum-comments` — rewrite the comments of the entire buffer.
- `M-x szum-comments-region` — rewrite the comments of the active region.
- `M-x szum-comments-cancel` — abandon the request running in this buffer.

Both prompt for:

1. **Model** — completion over `szum-llm-models`, defaulting to
   `szum-llm-model-default`, else the model used last time, else the first
   entry.
2. **Additional instructions** — optional free-form text, `RET` to skip.

Both prompts keep history: `M-p` recalls earlier instructions and earlier
model choices, and the model picked last time is offered as the default.

The request runs asynchronously, so Emacs stays usable. When the answer
arrives the comments are replaced in place; a single `undo` restores the
previous text.

### How a rewrite is performed

Both commands scan the span with the major mode's comment syntax and send
only the comments, never the whole file. Each comment becomes a numbered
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

## What the model is asked to do

The comment-extraction path uses `szum-comments-comment-constitution`: a
numbered-record editor with the same rules (fix grammar, extend, keep the
delimiters, never merge or renumber). The whole-span fallback uses
`szum-comments-constitution`, which turns the model into a technical editor
whose only job is the comments:

- fix grammar, spelling and punctuation;
- extend each comment with the explanation a reader needs — intent,
  preconditions, invariants, units, error behaviour, edge cases, trade-offs;
- never add comments to undocumented code and never delete comments;
- leave code, indentation and comment delimiters untouched;
- return the source only, with no Markdown fences and no commentary.

The per-language convention is appended to the fallback constitution; the
comment-extraction prompt carries its own Rust and Haskell rules.

## Language conventions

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
- In the comment-extraction path only matched comment spans are written, so
  code cannot change. A reply block that does not look like a comment is
  rejected and the whole reply is shown instead of being applied.
- A second request in the same buffer is refused while one is in flight.
- Read-only buffers and blank spans are rejected before any network call.
- A non-2xx response leaves the buffer untouched and reports the provider's
  error message.
- A response cut off at `:max-tokens`, or stopped for any reason other than
  normal completion (an OpenAI `content_filter`, an Anthropic `refusal`), is
  shown in `*szum-comments result*` and never applied, so a partial answer
  cannot truncate the buffer.
- The replacement is atomic: the whole-span fallback uses
  `replace-buffer-contents`, and comment splicing applies every edit inside
  one change group, so point, markers and overlays survive and undo restores
  the previous text in one step.
- `M-x szum-comments-cancel` abandons the request in the current buffer; if
  the answer still arrives it is ignored.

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
| `szum-llm-http-function` | `nil` | Transport override, used by the tests |

## Tests

```sh
make test      # ERT suite, no network
make compile   # byte-compile, warnings visible
```

The suite covers payloads and headers for both wire formats, response
extraction, error reporting, truncation detection, Markdown-fence stripping,
secret resolution, language detection, comment scanning and parsing, and
both request/replace paths with a stubbed transport.

## Limitations

- No streaming: the answer arrives in one piece after the request completes.
- The deadline grows with the request: `szum-llm-timeout` seconds as a floor,
  plus `szum-llm-timeout-per-ktoken` per 1000 tokens of estimated work, capped
  at `szum-llm-timeout-max`.  A 1 KB whole-span request gets about 90 s, a
  40 KB one about 580 s; the comment-extraction path is far smaller.
- One turn only — no conversation history between invocations.
- The normal path sends comments plus two lines of context each, not the
  whole file. A mode without comment syntax falls back to sending the whole
  span, so very large files in such modes can exceed a model's context
  window.
- No side-by-side diff preview; undo is the review mechanism.
- Only text responses are read; tool calls and images are ignored.

## Layout

```
lisp/szum-llm-credentials.el   secret resolution
lisp/szum-llm.el               registry, wire formats, transport
lisp/szum-comments.el          constitution, language rules, whole-buffer command
lisp/szum-comments-region.el   region command
test/                          ERT suite
```
