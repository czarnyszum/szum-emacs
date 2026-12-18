;;; szum-llm.el --- LLM plumbing shared by the szum plugins  -*- lexical-binding: t; -*-

;; Author: czarnyszum
;; Version: 0.1.0
;; Package-Requires: ((emacs "27.1"))
;; Keywords: tools, convenience, hypermedia
;; URL: https://github.com/czarnyszum/szum-emacs

;;; Commentary:

;; The single place that knows how to talk to an LLM.  Plugins describe what
;; they want; this file owns model selection, request shaping, the two wire
;; formats (OpenAI Chat Completions and Anthropic Messages), transport,
;; response extraction and error reporting.
;;
;; Adding a provider means adding an entry to `szum-llm-models' and, if it
;; speaks a new wire format, a `pcase' arm in `szum-llm-build-payload',
;; `szum-llm-build-headers' and `szum-llm-extract-text'.
;;
;; Reasoning levels come from the model catalog; `szum-llm--reasoning-payload'
;; is the only place that spells them for the two wire formats.  The fragments
;; follow the DSH/pi-ai request bodies; how the providers interpret them was
;; not verified over the network.

;;; Code:

(require 'json)
(require 'seq)
(require 'subr-x)
(require 'szum-llm-credentials)
(require 'szum-llm-catalog)

(defcustom szum-llm-providers
  '(("deepseek-official"
     :format anthropic
     :base-url "https://api.deepseek.com/anthropic"
     :path "/v1/messages"
     :secret-ref "DEEPSEEK_API_KEY")
    ("routerai-anthropic"
     :format anthropic
     :base-url "https://routerai.ru/api"
     :path "/v1/messages"
     :secret-ref "ROUTERAI_API_KEY")
    ("routerai-openai"
     :format openai
     :base-url "https://routerai.ru/api/v1"
     :path "/chat/completions"
     :secret-ref "ROUTERAI_API_KEY"
     :max-tokens-field "max_completion_tokens")
    ("moonshotai"
     :format openai
     :base-url "https://api.moonshot.ai/v1"
     :path "/chat/completions"
     :secret-ref "KIMI_K3"))
  "API providers.

Each entry is (ID . PLIST), where PLIST holds:

  :format            wire format, either `openai' or `anthropic'
  :base-url          API root, without a trailing slash
  :path              path appended to :base-url for the completion request
  :secret-ref        secret name resolved by `szum-llm-require-secret'
  :max-tokens-field  payload field carrying the response token cap; omit for
                     the default \"max_tokens\"

Models name a provider; `szum-llm-model-spec' merges the two."
  :type '(alist :key-type string
                :value-type (plist :key-type symbol :value-type sexp))
  :group 'szum-llm)

(defcustom szum-llm-models
  (append
   '(("deepseek-flash"
      :label "deepseek-flash"
      :provider "deepseek-official"
      :model "deepseek-flash"
      :max-tokens 16384))
   szum-llm-catalog)
  "Models offered to plugins.

Each entry is (ID . PLIST).  ID is the short name shown to users; PLIST
fields are:

  :label             human-readable name shown in the prompt
  :provider          id of a `szum-llm-providers' entry, which supplies
                     :format, :base-url, :path and :secret-ref
  :model             model id sent to the provider
  :max-tokens        fallback response ceiling for a legacy row without
                     :max-output-tokens
  :temperature       sampling temperature (omit for providers that refuse it)
  :context-window    context window in tokens; `szum-llm-request-budget'
                     counts the whole request against it and refuses one
                     that cannot fit
  :max-output-tokens completion ceiling accepted by the route, in tokens;
                     a request that may think asks for all of it
  :reasoning-levels  accepted reasoning levels as strings, lowest to highest
  :reasoning-highest highest level the model takes, from :reasoning-levels
  :reasoning         level requested for one call; set only by
                     `szum-llm-with-reasoning'

The fields after :temperature are optional; a missing one means the model
advertises no such capability.  `szum-llm-catalog' is generated from the
szum-dsh model catalog by `make catalog'; add local models here or in your
init instead."
  :type '(alist :key-type string
                :value-type (plist :key-type symbol :value-type sexp))
  :group 'szum-llm)

(defcustom szum-llm-model-default nil
  "Model id offered as the default in `szum-llm-select-model'.
Nil means the most recently used model, or the first entry of
`szum-llm-models'."
  :type '(choice (const :tag "Most recent" nil) string)
  :group 'szum-llm)

(defcustom szum-llm-reasoning-default "max"
  "Initial level offered by the `szum-llm-select-reasoning' prompt.
When the chosen model does not advertise it, the prompt starts at the model's
highest level instead.  Nil starts the prompt at that highest level and means
no reasoning when the function is called without prompting.  The interactive
commands always prompt, so this is an initial value, never a silent override."
  :type '(choice (const :tag "No reasoning" nil) string)
  :group 'szum-llm)

(defvar szum-llm-model-history nil
  "Model ids chosen most recently first.

`szum-llm-select-model' offers the first of these as the default, so a
repeated command keeps the model the user picked last time.")

(defvar szum-llm--model-label-history nil
  "Completion history of model labels, for \\[previous-history-element].")

(defun szum-llm-model-ids ()
  "Return the ids of the models in `szum-llm-models'."
  (mapcar #'car szum-llm-models))

(defconst szum-llm--max-tokens-overrides
  '(("glm-5.3" . 131072))
  "Model-specific response caps below the shared catalog's ceiling.

The catalog records the vendor's ceiling; the installed pi-ai catalog states a
lower true maximum for GLM 5.3 (131072 while the catalog says 200000), so cap
it at what the model can actually produce.  Keep this list to rows whose
catalog value is demonstrably optimistic; the generated catalog carries the
same cap.")

(defun szum-llm-model-spec (id)
  "Return the resolved spec of model ID.

The model entry is merged with the `szum-llm-providers' entry it names, so
the result carries :format, :base-url, :path and :secret-ref alongside
:label, :model, :max-tokens and :temperature, plus the optional
:context-window, :max-output-tokens and reasoning fields, and the computed
:max-tokens-cap when a per-model override corrects the catalog ceiling."
  (let* ((entry (or (cdr (assoc id szum-llm-models))
                    (user-error "szum-llm: unknown model %s (available: %s)"
                                id (string-join (szum-llm-model-ids) ", "))))
         (provider-id (plist-get entry :provider))
         (provider (or (cdr (assoc provider-id szum-llm-providers))
                       (user-error
                        "szum-llm: model %s names unknown provider %s"
                        id provider-id)))
         (spec (append entry (copy-sequence provider)))
         (cap (cdr (assoc id szum-llm--max-tokens-overrides))))
    (if cap (plist-put spec :max-tokens-cap cap) spec)))

(defun szum-llm-spec-label (spec)
  "Return the user-facing label of SPEC: its :label, :model, or \"model\"."
  (or (plist-get spec :label)
      (plist-get spec :model)
      "model"))

(defun szum-llm-select-model (&optional prompt)
  "Prompt for a model and return its id.

This is the one entry point plugins use for model selection, so that growing
`szum-llm-models' grows every plugin's menu at once.  PROMPT defaults to
\"Model: \"."
  (let ((ids (szum-llm-model-ids)))
    (unless ids
      (user-error "szum-llm: `szum-llm-models' is empty"))
    (let* ((choices (mapcar
                     (lambda (id)
                       (let ((entry (cdr (assoc id szum-llm-models))))
                         (cons (or (plist-get entry :label) id) id)))
                     ids))
           (recent (seq-find (lambda (id) (member id ids))
                             szum-llm-model-history))
           (default (or (and szum-llm-model-default
                             (member szum-llm-model-default ids)
                             szum-llm-model-default)
                        recent
                        (car ids)))
           (default-label (car (rassoc default choices)))
           (chosen (cdr (assoc (completing-read (or prompt "Model: ")
                                                choices nil t nil
                                                'szum-llm--model-label-history
                                                default-label)
                               choices))))
      (setq szum-llm-model-history
            (cons chosen
                  (delete chosen (copy-sequence szum-llm-model-history))))
      chosen)))

(defun szum-llm-select-reasoning (spec &optional prompt)
  "Return the reasoning level SPEC should request, or nil for none.

With PROMPT non-nil, prompt among the levels SPEC advertises, using PROMPT as
the label when it is a string (default \"Reasoning: \").  RET accepts
`szum-llm-reasoning-default', or the highest advertised level when SPEC does
not advertise the configured one.  A SPEC that advertises no levels returns
nil without prompting.

Without PROMPT, return `szum-llm-reasoning-default', or nil when the option is
nil or SPEC advertises no levels.  Signal `user-error' when SPEC advertises
levels but not the configured one."
  (let ((levels (szum-llm-reasoning-levels spec)))
    (cond
     ((null levels) nil)
     (prompt
      (completing-read (if (stringp prompt) prompt "Reasoning: ")
                       levels nil t nil nil
                       (if (member szum-llm-reasoning-default levels)
                           szum-llm-reasoning-default
                         (szum-llm-reasoning-highest spec))))
     ((null szum-llm-reasoning-default) nil)
     ((member szum-llm-reasoning-default levels)
      szum-llm-reasoning-default)
     (t
      (user-error
       "szum-llm: model %s does not advertise reasoning level %s (levels: %s)"
       (szum-llm-spec-label spec) szum-llm-reasoning-default
       (string-join levels ", "))))))

(defun szum-llm-endpoint (spec)
  "Return the completion URL described by SPEC."
  (concat (string-remove-suffix "/" (plist-get spec :base-url))
          (plist-get spec :path)))

(defun szum-llm-build-headers (spec secret)
  "Return the HTTP headers for SPEC authenticated with SECRET."
  (let ((format (plist-get spec :format)))
    (pcase format
      ('openai (list (cons "Authorization" (concat "Bearer " secret))
                     (cons "Content-Type" "application/json")))
      ('anthropic (list (cons "x-api-key" secret)
                        (cons "anthropic-version" "2023-06-01")
                        (cons "Content-Type" "application/json")))
      (_ (error "szum-llm: unknown API format %S" format)))))

(defun szum-llm-build-payload (spec system text)
  "Return the request body for SPEC with SYSTEM prompt and user TEXT.

The result is a JSON-ready alist; `szum-llm-complete' serializes it.  The
response cap is always sent, under the provider's `:max-tokens-field'
\(\"max_tokens\" unless it names another): an OpenAI-compatible proxy falls
back to a small model default when the field is missing, which truncates
answers.  `szum-llm--reasoning-payload' appends the format-specific reasoning
entries."
  (let* ((format (plist-get spec :format))
         (model (plist-get spec :model))
         (temperature (plist-get spec :temperature))
         (base
          (pcase format
            ('openai
             `(("model" . ,model)
               ("messages" . ((("role" . "system") ("content" . ,system))
                              (("role" . "user") ("content" . ,text))))))
            ('anthropic
             `(("model" . ,model)
               ("system" . ,system)
               ("messages" . ((("role" . "user") ("content" . ,text))))))
            (_ (error "szum-llm: unknown API format %S" format)))))
    (append base
            (list (cons (or (plist-get spec :max-tokens-field) "max_tokens")
                        (szum-llm-granted-tokens spec)))
            (when temperature (list (cons "temperature" temperature)))
            (szum-llm--reasoning-payload format spec))))

(defun szum-llm-reasoning-levels (spec)
  "Return SPEC's advertised reasoning levels, lowest first, or nil.

A legacy spec without the field means the model advertises no levels."
  (plist-get spec :reasoning-levels))

(defun szum-llm-reasoning-highest (spec)
  "Return the highest reasoning level SPEC advertises, or nil.

Uses :reasoning-highest when present, otherwise the last advertised level."
  (or (plist-get spec :reasoning-highest)
      (car (last (szum-llm-reasoning-levels spec)))))

(make-obsolete 'szum-llm-with-max-reasoning
               'szum-llm-with-reasoning "0.1.0")

(defun szum-llm-with-reasoning (spec level)
  "Return a copy of SPEC that requests reasoning LEVEL.

A nil LEVEL, or a SPEC that advertises no levels, leaves SPEC unchanged: a
model without reasoning support silently sends no reasoning entries.  Signal
`user-error' when SPEC advertises levels but not LEVEL.  SPEC is not mutated."
  (if (or (null level)
          (null (szum-llm-reasoning-levels spec)))
      spec
    (let ((levels (szum-llm-reasoning-levels spec)))
      (unless (member level levels)
        (user-error
         "szum-llm: model %s does not advertise reasoning level %s (levels: %s)"
         (szum-llm-spec-label spec)
         level
         (or (and levels (string-join levels ", ")) "none")))
      (plist-put (copy-sequence spec) :reasoning level))))

(defun szum-llm--reasoning-payload (format spec)
  "Return the payload entries that request SPEC's :reasoning for FORMAT.

Return nil when SPEC carries no :reasoning; signal `user-error' when the
level is not advertised.  The single place in the package set that spells the
reasoning parameters: both formats send the level verbatim, Anthropic Messages
inside adaptive `thinking' plus `output_config.effort', OpenAI Chat
Completions as `reasoning_effort'."
  (let ((level (plist-get spec :reasoning)))
    (when level
      (let ((levels (szum-llm-reasoning-levels spec)))
        (unless (member level levels)
          (user-error
           "szum-llm: model %s does not advertise reasoning level %s (levels: %s)"
           (szum-llm-spec-label spec)
           level
           (or (and levels (string-join levels ", ")) "none"))))
      (pcase format
        ('openai
         (list (cons "reasoning_effort" level)))
        ('anthropic
         (list (cons "thinking" (list (cons "type" "adaptive")
                                      (cons "display" "summarized")))
               (cons "output_config" (list (cons "effort" level)))))
        (_ (error "szum-llm: unknown API format %S" format))))))

(defun szum-llm-parse-json (string)
  "Parse JSON STRING into alists with symbol keys."
  (let ((json-object-type 'alist)
        (json-array-type 'list)
        (json-key-type 'symbol)
        (json-null nil)
        (json-false nil))
    (json-read-from-string string)))

(defun szum-llm--json-parse-preserving-duplicates (string)
  "Parse JSON STRING with duplicate object keys preserved.
Objects become alists, so a repeated key remains a repeated entry, while
arrays become vectors so objects and arrays stay distinguishable.  Signal on
malformed JSON."
  (let ((json-object-type 'alist)
        (json-array-type 'vector)
        (json-key-type 'symbol)
        (json-null nil)
        (json-false nil))
    (json-read-from-string string)))

(defun szum-llm--json-duplicate-key (value)
  "Return a one-element list holding the first duplicate object key in VALUE.
Return nil when VALUE has none.  VALUE must come from
`szum-llm--json-parse-preserving-duplicates', so objects are alists (a
repeated key is a repeated entry) and arrays are vectors."
  (cond
   ((vectorp value)
    (let ((index 0)
          (found nil))
      (while (and (< index (length value)) (not found))
        (setq found (szum-llm--json-duplicate-key (aref value index)))
        (setq index (1+ index)))
      found))
   ((consp value)
    (let ((seen nil)
          (found nil))
      (while (and (consp value) (not found))
        (let* ((entry (car value))
               (key (car entry)))
          (if (member key seen)
              (setq found (list key))
            (push key seen)
            (setq found (szum-llm--json-duplicate-key (cdr entry)))))
        (setq value (cdr value)))
      found))
   (t nil)))

(defun szum-llm-parse-json-strict (string)
  "Parse JSON STRING into alists with symbol keys, or signal.

Unlike `szum-llm-parse-json', this refuses invalid JSON instead of accepting
the lenient extensions of `json-read', such as a trailing comma, and names a
truncated value.  It also refuses duplicate object keys at any nesting level;
the native reader collapses them, so a duplicate-preserving parse checks the
validated text before the value is used.  The native reader supplies the
precise complaint when the build has one; a build without native JSON falls
back to `szum-llm-parse-json'."
  (let ((value (if (fboundp 'json-parse-string)
                   (funcall 'json-parse-string string
                            :object-type 'alist
                            :array-type 'list
                            :null-object nil
                            :false-object nil)
                 (szum-llm-parse-json string))))
    (let ((duplicate (szum-llm--json-duplicate-key
                      (szum-llm--json-parse-preserving-duplicates string))))
      (when duplicate
        (error "szum-llm: duplicate JSON object key %S"
               (symbol-name (car duplicate)))))
    value))

(defun szum-llm-extract-text (format response)
  "Extract the assistant text from RESPONSE for wire FORMAT."
  (pcase format
    ('openai
     (let* ((choices (alist-get 'choices response))
            (message (alist-get 'message (car choices)))
            (content (alist-get 'content message)))
       (cond
        ((stringp content) content)
        ((listp content)
         (mapconcat (lambda (part) (or (alist-get 'text part) "")) content "")))))
    ('anthropic
     (mapconcat (lambda (block)
                  (if (equal (alist-get 'type block) "text")
                      (or (alist-get 'text block) "")
                    ""))
                (alist-get 'content response)
                ""))
    (_ (error "szum-llm: unknown API format %S" format))))

(defun szum-llm--content-text (value)
  "Return the text carried by VALUE, or the empty string.
VALUE is a string or a list of parts; a part may be a string or an alist
carrying text, thinking or summary.  Used for reasoning fields whose shape
differs between providers."
  (cond
   ((stringp value) value)
   ((listp value)
    (mapconcat
     (lambda (part)
       (cond
        ((stringp part) part)
        ((listp part)
         (or (alist-get 'text part)
             (alist-get 'thinking part)
             (alist-get 'summary part)
             ""))
        (t "")))
     value ""))
   (t "")))

(defun szum-llm--first-text (values)
  "Return the first non-empty text of VALUES, or nil."
  (while (and values (string-empty-p (szum-llm--content-text (car values))))
    (setq values (cdr values)))
  (when values
    (szum-llm--content-text (car values))))

(defun szum-llm-extract-reasoning (format response)
  "Extract the assistant reasoning from RESPONSE for wire FORMAT.

Return nil when RESPONSE carries no reasoning.  Anthropic Messages report it
in thinking content blocks; OpenAI Chat Completions report it in the
message's reasoning_content or reasoning field."
  (pcase format
    ('openai
     (let* ((choices (alist-get 'choices response))
            (message (alist-get 'message (car choices))))
       (szum-llm--first-text
        (list (alist-get 'reasoning_content message)
              (alist-get 'reasoning message)))))
    ('anthropic
     (let ((reasoning
            (mapconcat
             (lambda (block)
               (if (equal (alist-get 'type block) "thinking")
                   (szum-llm--content-text (alist-get 'thinking block))
                 ""))
             (alist-get 'content response)
             "")))
       (unless (string-empty-p reasoning)
         reasoning)))
    (_ (error "szum-llm: unknown API format %S" format))))

(defun szum-llm-extract-error (body status)
  "Describe an HTTP STATUS failure whose response body is BODY."
  (let ((message (ignore-errors
                   (let* ((json (szum-llm-parse-json body))
                          (error (alist-get 'error json)))
                     (or (alist-get 'message error)
                         (alist-get 'type error))))))
    (format "HTTP %s: %s" status
            (or message
                (truncate-string-to-width (string-trim (or body ""))
                                          300 nil nil "...")))))

(defun szum-llm-strip-fences (text)
  "Return TEXT with the model's Markdown wrapper removed, or the empty string.

The decision is positional, never a scan for the first plausible closing
fence, so two separate delimiters can make the reply ambiguous: a reply whose
wrapper cannot be identified returns the empty string, and the caller then
shows it in the result buffer instead of writing it into a buffer.  That is
the guarantee: a fence delimiter belonging to the model's wrapper is never
written into the user's text.

A fence-like line has, after optional leading whitespace, a run of at least
two backticks or of at least two tildes.  The opener is the first non-blank
line: after optional leading whitespace, at least three characters of one
marker, optionally followed by an info string.  The closer is the last
non-blank line: after optional leading whitespace, at least three characters
of the same marker, followed by whitespace only.  When TEXT has no fence-like
line it is returned trimmed.  Otherwise the wrapper is removed only when both
the opener and the closer hold and the body has no short (one-character or
two-character) fence-like line; the result is the text strictly between them.
Any other fence-like reply is ambiguous and returns the empty string."
  (let* ((trimmed (string-trim text))
         (lines (split-string trimmed "\n"))
         (first (car lines))
         (last (car (last lines)))
         (fence-like-p (lambda (line)
                         (and (string-match "\\`[ \t]*\\(`+\\|~+\\)" line)
                              (match-string 1 line))))
         (fence-like nil))
    (dolist (line lines)
      (when (funcall fence-like-p line)
        (setq fence-like t)))
    (if (not fence-like)
        trimmed
      (let* ((opening-run (and first (funcall fence-like-p first)))
             (closing-run (and last (funcall fence-like-p last)))
             (opener (and opening-run (>= (length opening-run) 3)))
             (closer (and opener opening-run closing-run
                          (eq (aref opening-run 0) (aref closing-run 0))
                          (>= (length closing-run) 3)
                          (string-match-p
                           "\\`[ \t\r]*\\'"
                           (substring last (match-end 0))))))
        (if (not (and opener closer))
            ""
          (let ((inner (butlast (cdr lines)))
                (ambiguous nil))
            (dolist (line inner)
              (let ((run (funcall fence-like-p line)))
                (when (and run (< (length run) 3))
                  (setq ambiguous t))))
            (if ambiguous
                ""
              (mapconcat #'identity inner "\n"))))))))
(defvar szum-llm-http-function nil
  "Transport used by `szum-llm-complete'.

When nil, `szum-llm--http-post' is used.  Tests and callers that need a
different transport set this to a function called with URL, HEADERS, BODY,
an ON-DONE callback taking (STATUS RESPONSE-BODY) and an ON-ERROR callback
taking a message string.")

(defcustom szum-llm-timeout 60
  "Minimum seconds to wait for a completion response before giving up.

The actual deadline grows with the size of the request; see
`szum-llm-timeout-for'."
  :type 'integer
  :group 'szum-llm)

(defcustom szum-llm-timeout-per-ktoken 20
  "Seconds allowed per 1000 tokens of estimated work.

\"Work\" is the input estimate plus the granted response budget from
`szum-llm-granted-tokens', the figure `szum-llm-timeout-for' scales with.  At
the default, the deadline assumes about 50 tokens per second, which is
conservative for reasoning models."
  :type 'integer
  :group 'szum-llm)

(defcustom szum-llm-timeout-max 1800
  "Upper bound, in seconds, on any computed deadline."
  :type 'integer
  :group 'szum-llm)

(defconst szum-llm-default-max-tokens 4096
  "Response token budget used when a spec names no limit.

The last-resort ceiling: `szum-llm-request-budget' grants the smaller of the
advertised ceiling and the context room; a spec that advertises no ceiling of
its own falls back to this value.")

(defconst szum-llm-budget-slack 1000
  "Tokens reserved when sizing a request, for formatting and estimate error.")

(defvar szum-llm--timeout nil
  "Deadline of the request currently being dispatched.")

(defun szum-llm-estimate-tokens (text)
  "Return a coarse token estimate for TEXT: one token per four characters.

No tokenizer is involved; the result only scales deadlines and size checks."
  (ceiling (/ (length text) 4.0)))

(defun szum-llm--max-tokens-cap (spec)
  "Return SPEC's response cap override in tokens, or no cap."
  (or (plist-get spec :max-tokens-cap) most-positive-fixnum))

(defun szum-llm-output-ceiling (spec)
  "Return the largest response budget SPEC's route accepts, in tokens.

The catalog's :max-output-tokens is the model ceiling; a per-model
override lowers it where the catalog is optimistic.  A legacy row falls back
to :max-tokens and then to `szum-llm-default-max-tokens'."
  (min (or (plist-get spec :max-output-tokens)
           (plist-get spec :max-tokens)
           szum-llm-default-max-tokens)
       (szum-llm--max-tokens-cap spec)))

(defun szum-llm-granted-tokens (spec)
  "Return the response budget SPEC requests, in tokens.

`szum-llm-request-budget' stores the granted budget in :max-tokens; the value
never exceeds the route's `szum-llm-output-ceiling'."
  (min (or (plist-get spec :max-tokens)
           (szum-llm-output-ceiling spec))
       (szum-llm-output-ceiling spec)))

(defun szum-llm--context-room (spec system text)
  "Return output tokens left in SPEC's context window for this request.

SYSTEM and TEXT are both counted, plus `szum-llm-budget-slack'.  Return nil
when SPEC does not say how large its context window is."
  (let ((window (plist-get spec :context-window)))
    (when window
      (- window
         (szum-llm-estimate-tokens (or system ""))
         (szum-llm-estimate-tokens text)
         szum-llm-budget-slack))))

(defun szum-llm-request-budget (spec text &optional expansion system)
  "Return SPEC with the response budget granted for TEXT and SYSTEM.

TEXT is the user payload and SYSTEM the system prompt; both count against the
model's :context-window.  EXPANSION is the expected output/input ratio: 1.0
for a same-size rewrite (the default), 1.5 for the deep rewrite.

Grant the maximum the route accepts on every route, with no exceptions:

  granted = min(ceiling, context-room)

Thinking tokens count against the cap and no estimate of how long a reasoning
model will think is trustworthy, so requesting the maximum costs nothing extra
\(billing is per generated token) and removes avoidable truncation.  EXPECTED
below only decides whether the selection can fit at all.

Signal `user-error' before any request is sent when the ceiling or the context
window cannot hold the expected answer; the message names the model and the
numbers at fault."
  (let* ((expansion (or expansion 1.0))
         (input (+ (szum-llm-estimate-tokens (or system ""))
                   (szum-llm-estimate-tokens text)))
         (expected (+ (ceiling (* input expansion)) szum-llm-budget-slack))
         (ceiling (szum-llm-output-ceiling spec))
         (window (plist-get spec :context-window))
         (room (szum-llm--context-room spec system text))
         ;; Invariant: granted = min(ceiling, context-room) on every route.
         (granted (if room (min ceiling room) ceiling))
         (label (szum-llm-spec-label spec)))
    (when (< granted expected)
      (if (and room (< room expected))
          (user-error
           "szum-llm: %s: about %d input tokens plus about %d expected output tokens do not fit the model's %d-token context window; select a smaller region or a model with a larger context window"
           label input expected window)
        (user-error
         "szum-llm: %s: the expected answer is about %d tokens; the model's output ceiling is %d tokens"
         label expected ceiling)))
    (plist-put (copy-sequence spec) :max-tokens granted)))

(defun szum-llm-timeout-for (text spec &optional system)
  "Return the deadline in seconds for a request carrying TEXT and SYSTEM.

The work estimate is the input estimate of both strings plus the granted
response budget `szum-llm-granted-tokens'.  The result is never below
`szum-llm-timeout' and never above `szum-llm-timeout-max'."
  (let* ((input (+ (szum-llm-estimate-tokens (or system ""))
                   (szum-llm-estimate-tokens text)))
         (work (+ input (szum-llm-granted-tokens spec))))
    (min szum-llm-timeout-max
         (+ szum-llm-timeout
            (ceiling (* szum-llm-timeout-per-ktoken (/ work 1000.0)))))))

(defun szum-llm--strip-bom (string)
  "Return STRING without a leading byte-order mark."
  (if (and (> (length string) 0) (= (aref string 0) #xFEFF))
      (substring string 1)
    string))

(defconst szum-llm--stop-outcomes
  '((anthropic ("end_turn" . :complete) ("stop_sequence" . :complete)
               ("max_tokens" . :truncated) ("refusal" . :refused)
               ("pause_turn" . :stopped) ("tool_use" . :stopped))
    (openai ("stop" . :complete)
            ("length" . :truncated)
            ("content_filter" . :refused)
            ("tool_calls" . :stopped)
            ("function_call" . :stopped)))
  "Provider stop reason to canonical outcome, per wire format.

A reason absent from this table maps to `:stopped', so a new provider value is
never applied by accident.  A new wire format adds one entry here.")

(defun szum-llm-stop-reason (format response)
  "Return the provider stop reason of RESPONSE for wire FORMAT."
  (pcase format
    ('openai (alist-get 'finish_reason (car (alist-get 'choices response))))
    ('anthropic (alist-get 'stop_reason response))
    (_ nil)))

(defun szum-llm-response-outcome (format response)
  "Return the canonical outcome keyword for RESPONSE in wire FORMAT.

One of :complete, :truncated, :refused, :stopped or :unknown.  :unknown means
no stop reason was reported, which counts as normal completion; an explicit
but unrecognised reason becomes :stopped, which must not be applied."
  (let ((reason (szum-llm-stop-reason format response)))
    (if (null reason)
        :unknown
      (or (cdr (assoc reason
                      (cdr (assq format szum-llm--stop-outcomes))))
          :stopped))))

(defun szum-llm-acceptable-p (result)
  "Return non-nil when RESULT may replace the source text.

True for the outcomes :complete and :unknown, false for :truncated, :refused
and :stopped."
  (memq (plist-get result :outcome) '(:complete :unknown)))

(defun szum-llm--interpret-response (format status response-body)
  "Classify a transport reply.

Return (ok . PLIST) carrying :text, :reasoning, :stop, :outcome and :format,
or
\(error . MESSAGE).  A body that is not JSON, an empty body, or a redirect
becomes an error rather than a signal: this runs inside the process
sentinel, where a signal would strand the caller's callbacks."
  (cond
   ((or (null status) (>= status 300))
    (cons 'error (szum-llm-extract-error response-body (or status 0))))
   (t
    (condition-case err
        (let* ((body (szum-llm--strip-bom response-body))
               (json (szum-llm-parse-json body))
               (answer (szum-llm-extract-text format json))
               (reasoning (szum-llm-extract-reasoning format json))
               (outcome (szum-llm-response-outcome format json)))
          (cond
           ((alist-get 'error json)
            (cons 'error (szum-llm-extract-error body status)))
           ((or (null answer) (string-empty-p (string-trim answer)))
            (cons 'error
                  (format "empty response: %s"
                          (truncate-string-to-width body 300 nil nil "..."))))
           (t
            (cons 'ok (list :text answer
                            :reasoning reasoning
                            :stop (szum-llm-stop-reason format json)
                            :outcome outcome
                            :format format)))))
      (error
       (cons 'error
             (format "unreadable response: %s" (error-message-string err))))))))

(defun szum-llm--curl-escape (string)
  "Escape STRING for a double-quoted curl configuration value."
  (let ((out ""))
    (dolist (character (string-to-list string) out)
      (setq out (concat out
                        (if (memq character '(?\" ?\\))
                            (concat "\\" (char-to-string character))
                          (char-to-string character)))))))

(defun szum-llm--curl-config (url headers body-file response-file timeout)
  "Return curl configuration text for URL, HEADERS, BODY-FILE and TIMEOUT."
  (concat
   (format "url = \"%s\"\n" (szum-llm--curl-escape url))
   "request = \"POST\"\n"
   "silent\n"
   "show-error\n"
   (format "max-time = %d\n" timeout)
   (format "output = \"%s\"\n" (szum-llm--curl-escape response-file))
   "write-out = \"%{http_code}\"\n"
   (mapconcat (lambda (header)
                (format "header = \"%s: %s\"\n"
                        (szum-llm--curl-escape (car header))
                        (szum-llm--curl-escape (cdr header))))
              headers "")
   (format "data-binary = \"@%s\"\n" (szum-llm--curl-escape body-file))))

(defvar szum-llm--temp-directories nil
  "Temporary request directories of the curl transport currently alive.

Each holds the request body and a 0600 curl.conf with the API key, so they are
also removed from `kill-emacs-hook': a kill must not leave the secret on disk.")

(defun szum-llm--cleanup-temp-directories ()
  "Delete the temporary request directories still on disk."
  (dolist (directory szum-llm--temp-directories)
    (ignore-errors (delete-directory directory t)))
  (setq szum-llm--temp-directories nil))

(defun szum-llm--forget-temp-directory (directory)
  "Stop tracking temporary request DIRECTORY and delete it."
  (setq szum-llm--temp-directories
        (delete directory szum-llm--temp-directories))
  (ignore-errors (delete-directory directory t)))

(add-hook 'kill-emacs-hook #'szum-llm--cleanup-temp-directories)

(defun szum-llm--http-post (url headers body on-done on-error)
  "POST BODY to URL with HEADERS through curl, asynchronously.

ON-DONE receives (STATUS . RESPONSE-BODY); ON-ERROR receives a message.

curl is used instead of url.el because url.el 27 aborts any request whose
Authorization header is answered with 401, and never delivers the provider's
error body to the caller.  curl also gives the request a real timeout."
  (let ((curl (executable-find "curl"))
        (timeout (or szum-llm--timeout szum-llm-timeout)))
    (unless curl
      (user-error "szum-llm: the `curl' program is required for HTTP requests"))
    (let* ((directory (make-temp-file "szum-llm-" t))
           (config-file (expand-file-name "curl.conf" directory))
           (body-file (expand-file-name "body" directory))
           (response-file (expand-file-name "response" directory)))
      (push directory szum-llm--temp-directories)
      (let ((coding-system-for-write 'binary))
        (with-temp-file body-file
          (set-buffer-multibyte nil)
          (insert body)))
      (with-temp-file config-file
        (insert (szum-llm--curl-config url headers body-file response-file
                                       timeout)))
      (set-file-modes body-file #o600)
      (set-file-modes config-file #o600)
      (condition-case err
          (make-process
           :name "szum-llm"
           :buffer (generate-new-buffer " *szum-llm curl*")
           :command (list curl "--config" config-file)
           :connection-type 'pipe
           :noquery t
           :sentinel
           (lambda (process _event)
             (when (memq (process-status process) '(exit signal))
               (let* ((status-text
                       (with-current-buffer (process-buffer process)
                         (prog1 (string-trim (buffer-string))
                           (kill-buffer))))
                      (code (string-to-number status-text))
                      (text (if (file-readable-p response-file)
                                (with-temp-buffer
                                  (let ((coding-system-for-read 'binary))
                                    (insert-file-contents response-file))
                                  (decode-coding-string (buffer-string) 'utf-8))
                              ""))
                      (exit (process-exit-status process)))
                 (szum-llm--forget-temp-directory directory)
                 (if (and (zerop exit) (> code 0))
                     (funcall on-done code text)
                   (funcall on-error
                            (format "curl failed (exit %s%s)%s"
                                    exit
                                    (if (> code 0) (format ", HTTP %s" code) "")
                                    (if (> (length text) 0)
                                        (format ": %s"
                                                (truncate-string-to-width
                                                 text 300 nil nil "..."))
                                      ""))))))))
        (error
         (szum-llm--forget-temp-directory directory)
         (signal (car err) (cdr err)))))))

(defun szum-llm-complete (spec system text on-success on-error)
  "Ask the model described by SPEC to answer SYSTEM plus user TEXT.

ON-SUCCESS receives a plist with :text, :reasoning, :stop, :outcome and
:format;
ON-ERROR receives a message string.  Both run after this function returns,
except when the request cannot be built (a missing or malformed secret) or
the transport rejects it synchronously."
  (let* ((secret (szum-llm-require-secret (plist-get spec :secret-ref)))
         (format (plist-get spec :format))
         (url (szum-llm-endpoint spec))
         (headers (szum-llm-build-headers spec secret))
         (szum-llm--timeout (szum-llm-timeout-for text spec system))
         (body (encode-coding-string
                (json-encode (szum-llm-build-payload spec system text))
                'utf-8)))
    (funcall (or szum-llm-http-function #'szum-llm--http-post)
             url headers body
             (lambda (status response-body)
               (let ((outcome (szum-llm--interpret-response
                               format status response-body)))
                 (if (eq (car outcome) 'ok)
                     (funcall on-success (cdr outcome))
                   (funcall on-error (cdr outcome)))))
             on-error)))

(provide 'szum-llm)
;;; szum-llm.el ends here
