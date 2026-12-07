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
- Network access to the provider
- An API key for at least one provider

No external Emacs packages are needed: `json`, `url`, `subr-x`, `cl-lib` and
`ert` are all built in.

## Install

```elisp
(add-to-list 'load-path "/path/to/szum-emacs/lisp")
(require 'szum-comments)        ; loads szum-llm too
(require 'szum-comments-region) ; optional
```

With `use-package`:

```elisp
(use-package szum-comments
  :load-path "/path/to/szum-emacs/lisp")

(use-package szum-comments-region
  :load-path "/path/to/szum-emacs/lisp"
  :after szum-comments)
```

## Credentials

Keys are resolved by name, never stored in Emacs variables. Lookup order:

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

`szum-llm-models` is the single registry. Each entry is an id plus a plist:

```elisp
(setq szum-llm-models
      '(("deepseek"
         :label "DeepSeek V4 Pro (deepseek-official)"
         :format anthropic
         :base-url "https://api.deepseek.com/anthropic"
         :path "/v1/messages"
         :model "deepseek-v4-pro"
         :secret-ref "DEEPSEEK_API_KEY"
         :max-tokens 16384
         :temperature 0.2)
        ("qwen4-max"
         :label "Qwen4 Max (RouterAI)"
         :format openai
         :base-url "https://routerai.ru/api/v1"
         :path "/chat/completions"
         :model "qwen/qwen4-max"
         :secret-ref "ROUTERAI_API_KEY"
         :max-tokens 16384
         :temperature 0.2)))
```

Shipping entries:

| Id | Provider | Wire format | Endpoint | Model |
| --- | --- | --- | --- | --- |
| `deepseek` | deepseek-official | Anthropic Messages | `https://api.deepseek.com/anthropic/v1/messages` | `deepseek-v4-pro` |
| `qwen4-max` | RouterAI | OpenAI Chat Completions | `https://routerai.ru/api/v1/chat/completions` | `qwen/qwen4-max` |

Both commands prompt through `szum-llm-select-model`, so adding an entry makes
it available to every plugin at once. That is the extension point for the
future model list: no plugin code changes.

Switching `deepseek` to the cheaper `deepseek-flash` is a one-line `:model`
change.

`:format` accepts `openai` or `anthropic`. Supporting another wire format
means one new `pcase` arm in `szum-llm-build-payload`,
`szum-llm-build-headers` and `szum-llm-extract-text`.

## Usage

- `M-x szum-comments` — rewrite the comments of the entire buffer.
- `M-x szum-comments-region` — rewrite the comments of the active region.

Both prompt for:

1. **Model** — completion over `szum-llm-models`, defaulting to
   `szum-llm-model-default` (or the first entry).
2. **Additional instructions** — optional free-form text, `RET` to skip.

The request runs asynchronously, so Emacs stays usable. When the answer
arrives the source span is replaced in place; a single `undo` restores the
previous text.

## What the model is asked to do

The system prompt (`szum-comments-constitution`) turns the model into a
technical editor whose only job is the comments:

- fix grammar, spelling and punctuation;
- extend each comment with the explanation a reader needs — intent,
  preconditions, invariants, units, error behaviour, edge cases, trade-offs;
- never add comments to undocumented code and never delete comments;
- leave code, indentation and comment delimiters untouched;
- return the source only, with no Markdown fences and no commentary.

The per-language convention is appended to the constitution.

## Language conventions

| Language | Detected by | Output convention |
| --- | --- | --- |
| Rust | `rust-mode`, `rust-ts-mode`, `rustic-mode`, `.rs` | rustdoc: `///` for items, `//!` for modules |
| Haskell | `haskell-mode`, `haskell-ts-mode`, literate modes, `.hs`, `.lhs` | Haddock: `-- \|`, `-- ^`, `{- \| ... -}` |
| Anything else | — | the comment syntax already used in the file |

The major mode wins; the file extension is the fallback. `szum-comments-language`
is the entry point, so new languages are one `cond` arm plus one rule string.

## Safety

- The response replaces the requested span only if the buffer's modification
  tick is unchanged since the request; otherwise the result is discarded with
  a message.
- A second request in the same buffer is refused while one is in flight.
- Read-only buffers and blank spans are rejected before any network call.
- A non-2xx response leaves the buffer untouched and reports the provider's
  error message.
- A response cut off at `:max-tokens` still replaces the text but emits a
  warning that it may be incomplete.

## Customization

| Variable | Default | Meaning |
| --- | --- | --- |
| `szum-llm-models` | two entries | Model registry |
| `szum-llm-model-default` | `nil` | Default choice in the model prompt |
| `szum-llm-credentials-file` | `~/.dsh/.credentials.yaml` | Secret store |
| `szum-comments-constitution` | see `lisp/szum-comments.el` | System prompt |
| `szum-llm-http-function` | `nil` | Transport override, used by the tests |

## Tests

```sh
make test      # ERT suite, no network
make compile   # byte-compile, warnings visible
```

The suite covers payloads and headers for both wire formats, response
extraction, error reporting, truncation detection, Markdown-fence stripping,
secret resolution, language detection and the full request/replace cycle
with a stubbed transport.

## Limitations

- No streaming: the answer arrives in one piece after the request completes.
- No request timeout; a hung connection hangs the callback, not Emacs.
- One turn only — no conversation history between invocations.
- The whole buffer is sent on `szum-comments`; very large files can exceed a
  model's context window.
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
