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

;;; Code:

(require 'json)
(require 'url)
(require 'url-http)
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
     :secret-ref "ROUTERAI_API_KEY")
    ("moonshotai"
     :format openai
     :base-url "https://api.moonshot.ai/v1"
     :path "/chat/completions"
     :secret-ref "KIMI_K3"))
  "API providers.

Each entry is (ID . PLIST), where PLIST holds:

  :format      wire format, either `openai' or `anthropic'
  :base-url    API root, without a trailing slash
  :path        path appended to :base-url for the completion request
  :secret-ref  secret name resolved by `szum-llm-require-secret'

Models name a provider; `szum-llm-model-spec' merges the two."
  :type '(alist :key-type string
                :value-type (plist :key-type symbol :value-type sexp))
  :group 'szum-llm)

(defcustom szum-llm-models
  (append
   '(("deepseek"
      :label "DeepSeek V4 Pro (official)"
      :provider "deepseek-official"
      :model "deepseek-v4-pro"
      :max-tokens 16384
      :temperature 0.2))
   szum-llm-catalog)
  "Models offered to plugins.

Each entry is (ID . PLIST).  ID is the short name shown to users; PLIST
fields are:

  :label          human-readable name shown in the prompt
  :provider       id of a `szum-llm-providers' entry, which supplies
                  :format, :base-url, :path and :secret-ref
  :model          model id sent to the provider
  :max-tokens     response token budget
  :temperature    sampling temperature (omit for providers that refuse it)
  :context-window informational, from the shared catalog

`szum-llm-catalog' is generated from the szum-dsh model catalog by
`make catalog'; add local models here or in your init instead."
  :type '(alist :key-type string
                :value-type (plist :key-type symbol :value-type sexp))
  :group 'szum-llm)

(defcustom szum-llm-model-default nil
  "Model id offered as the default in `szum-llm-select-model'.
Nil means the first entry of `szum-llm-models'."
  :type '(choice (const :tag "First model" nil) string)
  :group 'szum-llm)

(defun szum-llm-model-ids ()
  "Return the ids of the models in `szum-llm-models'."
  (mapcar #'car szum-llm-models))

(defun szum-llm-model-spec (id)
  "Return the resolved spec of model ID.

The model entry is merged with the `szum-llm-providers' entry it names, so
the result carries :format, :base-url, :path and :secret-ref alongside
:label, :model, :max-tokens and :temperature."
  (let* ((entry (or (cdr (assoc id szum-llm-models))
                    (user-error "szum-llm: unknown model %s (available: %s)"
                                id (string-join (szum-llm-model-ids) ", "))))
         (provider-id (plist-get entry :provider))
         (provider (or (cdr (assoc provider-id szum-llm-providers))
                       (user-error
                        "szum-llm: model %s names unknown provider %s"
                        id provider-id))))
    (append entry provider)))

(defun szum-llm-select-model (&optional prompt)
  "Prompt for a model and return its id.

This is the one entry point plugins use for model selection, so that growing
`szum-llm-models' grows every plugin's menu at once.  PROMPT defaults to
\"Model: \"."
  (let ((ids (szum-llm-model-ids)))
    (unless ids
      (user-error "szum-llm: `szum-llm-models' is empty"))
    (let* ((choices (mapcar (lambda (id)
                              (cons (plist-get (szum-llm-model-spec id) :label)
                                    id))
                            ids))
           (default (or (and szum-llm-model-default
                             (member szum-llm-model-default ids)
                             szum-llm-model-default)
                        (car ids)))
           (default-label (car (rassoc default choices))))
      (cdr (assoc (completing-read (or prompt "Model: ")
                                   choices nil t nil nil default-label)
                  choices)))))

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

The result is a JSON-ready alist; `szum-llm-complete' serializes it."
  (let ((format (plist-get spec :format))
        (model (plist-get spec :model))
        (max-tokens (plist-get spec :max-tokens))
        (temperature (plist-get spec :temperature)))
    (pcase format
      ('openai
       (append
        `(("model" . ,model)
          ("messages" . ((("role" . "system") ("content" . ,system))
                         (("role" . "user") ("content" . ,text)))))
        (when max-tokens `(("max_tokens" . ,max-tokens)))
        (when temperature `(("temperature" . ,temperature)))))
      ('anthropic
       (append
        `(("model" . ,model)
          ("system" . ,system)
          ("messages" . ((("role" . "user") ("content" . ,text)))))
        (when max-tokens `(("max_tokens" . ,max-tokens)))
        (when temperature `(("temperature" . ,temperature)))))
      (_ (error "szum-llm: unknown API format %S" format)))))

(defun szum-llm-parse-json (string)
  "Parse JSON STRING into alists with symbol keys."
  (let ((json-object-type 'alist)
        (json-array-type 'list)
        (json-key-type 'symbol)
        (json-null nil)
        (json-false nil))
    (json-read-from-string string)))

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

(defun szum-llm-truncated-p (format response)
  "Return non-nil when RESPONSE was cut off by the token budget.

FORMAT is the wire format the response came in."
  (pcase format
    ('openai (equal (alist-get 'finish_reason
                               (car (alist-get 'choices response)))
                    "length"))
    ('anthropic (equal (alist-get 'stop_reason response) "max_tokens"))
    (_ nil)))

(defun szum-llm-strip-fences (text)
  "Return TEXT without one Markdown code fence wrapping all of it."
  (let ((trimmed (string-trim text)))
    (if (string-match
         "\\`\\(`\\{3\\}\\|~\\{3\\}\\)[^\n]*\n\\(\\(?:.\\|\n\\)*\\)\n\\(?:`\\{3\\}\\|~\\{3\\}\\)[ \t]*\\'"
         trimmed)
        (match-string 2 trimmed)
      text)))

(defvar szum-llm-http-function nil
  "Transport used by `szum-llm-complete'.

When nil, `szum-llm--http-post' is used.  Tests and callers that need a
different transport set this to a function called with URL, HEADERS, BODY,
an ON-DONE callback taking (STATUS . RESPONSE-BODY) and an ON-ERROR callback
taking a message string.")

(defun szum-llm--read-response-body ()
  "Return the decoded body of the current url response buffer, then kill it."
  (let ((body (if (boundp 'url-http-end-of-headers)
                  (progn
                    (goto-char url-http-end-of-headers)
                    (buffer-substring-no-properties (point) (point-max)))
                "")))
    (when (buffer-live-p (current-buffer))
      (kill-buffer (current-buffer)))
    (decode-coding-string body 'utf-8)))

(defun szum-llm--http-post (url headers body on-done on-error)
  "POST BODY to URL with HEADERS, asynchronously.

ON-DONE receives (STATUS . RESPONSE-BODY); ON-ERROR receives a message."
  (let ((url-request-method "POST")
        (url-request-extra-headers headers)
        (url-request-data body)
        (url-show-status nil))
    (condition-case err
        (url-retrieve
         url
         (lambda (status)
           (let ((failure (plist-get status :error)))
             (if failure
                 (progn
                   (when (buffer-live-p (current-buffer))
                     (kill-buffer (current-buffer)))
                   (funcall on-error (format "%s" failure)))
               (let ((code (or (and (boundp 'url-http-response-status)
                                    url-http-response-status)
                               200))
                     (text (szum-llm--read-response-body)))
                 (funcall on-done code text)))))
         nil t)
      (error
       (funcall on-error (format "%s" err))))))

(defun szum-llm-complete (spec system text on-success on-error)
  "Ask the model described by SPEC to answer SYSTEM plus user TEXT.

ON-SUCCESS is called with the response text; ON-ERROR with a message.  The
request is asynchronous: neither callback runs before this function returns."
  (let* ((secret (szum-llm-require-secret (plist-get spec :secret-ref)))
         (format (plist-get spec :format))
         (url (szum-llm-endpoint spec))
         (headers (szum-llm-build-headers spec secret))
         (body (encode-coding-string
                (json-encode (szum-llm-build-payload spec system text))
                'utf-8)))
    (funcall (or szum-llm-http-function #'szum-llm--http-post)
             url headers body
             (lambda (status response-body)
               (cond
                ((and status (>= status 400))
                 (funcall on-error (szum-llm-extract-error response-body status)))
                (t
                 (condition-case err
                     (let* ((json (szum-llm-parse-json response-body))
                            (text (szum-llm-extract-text format json)))
                       (if (and text (not (string-empty-p (string-trim text))))
                           (progn
                             (when (szum-llm-truncated-p format json)
                               (message
                                "szum-llm: response was cut off at :max-tokens; it may be incomplete"))
                             (funcall on-success text))
                         (funcall on-error
                                  (format "empty response: %s"
                                          (truncate-string-to-width
                                           response-body 300 nil nil "...")))))
                   (error
                    (funcall on-error
                             (format "unreadable response: %s" err)))))))
             on-error)))

(provide 'szum-llm)
;;; szum-llm.el ends here
