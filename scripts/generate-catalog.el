;;; generate-catalog.el --- Generate lisp/szum-llm-catalog.el  -*- lexical-binding: t; -*-

;;; Commentary:

;; Reads the shared szum-dsh model catalog and writes `szum-llm-catalog'.
;;
;;   make catalog
;;   SZUM_CATALOG=/path/to/kz-pure-models.json make catalog
;;
;; The catalog lists model rows with a wire protocol and an API provider.
;; This script maps protocol+provider to a `szum-llm-providers' id, derives a
;; stable selection id from the row name, and caps the token budget.

;;; Code:

(require 'json)
(require 'seq)
(require 'subr-x)

(defconst szum-generate--default-catalog
  "../szum-dsh/resources/kz-pure-models.json"
  "Catalog path relative to the repository root.")

(defconst szum-generate--max-tokens-cap 32768
  "Upper bound for :max-tokens; catalog ceilings can be enormous.")

(defconst szum-generate--model-token-caps
  '(("glm-5.3" . 131072))
  "Per-model caps below the shared catalog's ceiling, by selection id.

The source catalog says 200000 for GLM 5.3, but the installed pi-ai catalog
states 131072 as the model's true maximum output.  Emit the model's real
ceiling; `szum-llm--max-tokens-overrides' carries the same cap at runtime.")

(defconst szum-generate--slug-overrides
  '(("Qwen" . "qwen4-max"))
  "Selection ids that must stay stable across regenerations.")

(defconst szum-generate--excluded-slugs
  '("deepseek-v4-pro" "sol-pro-6.2" "astra-pro-6.2")
  "Selection ids never emitted into `szum-llm-catalog'.

The comparison is on the exact id, never a prefix.  The list covers all three
ids, the generated rows and the formerly hand-written one, so one place records
the whole removal and regeneration cannot restore any of them.")

(defun szum-generate--provider (provider protocol)
  "Map catalog PROVIDER and PROTOCOL to a `szum-llm-providers' id."
  (unless (member protocol '("openai" "anthropic"))
    (error "generate-catalog: unknown protocol %S" protocol))
  (cond
   ((equal provider "routerai")
    (if (equal protocol "anthropic") "routerai-anthropic" "routerai-openai"))
   ((equal provider "moonshotai")
    ;; Guessing the wire format from the provider name would send an
    ;; anthropic-style body to an OpenAI endpoint; refuse a mixed row.
    (unless (equal protocol "openai")
      (error "generate-catalog: moonshotai uses the openai protocol, not %S"
             protocol))
    "moonshotai")
   (t (error "generate-catalog: no provider for %s/%s" provider protocol))))

(defun szum-generate--slug (row id)
  "Return the selection id for catalog ROW with model ID.

The id is the row name, lowercased and hyphenated.  When the row carries no
version number, the first version in the model id is appended, so \"Opus\"
with \"anthropic/claude-opus-5.5\" becomes \"opus-5.5\"."
  (or (cdr (assoc row szum-generate--slug-overrides))
      (let ((base (string-trim
                   (replace-regexp-in-string "[^a-z0-9.]+" "-" (downcase row))
                   "-" "-")))
        (if (string-match-p "[0-9]" base)
            base
          (if (string-match "\\([0-9]+\\(?:\\.[0-9]+\\)*\\)" id)
              (concat base "-" (match-string 1 id))
            base)))))

(defun szum-generate--selected-models (models)
  "Return MODELS without the excluded selection ids."
  (seq-remove (lambda (model)
                (member (szum-generate--slug (alist-get 'row model)
                                             (alist-get 'id model))
                        szum-generate--excluded-slugs))
              models))

(defun szum-generate--wire-id (provider id)
  "Return the id sent to PROVIDER for catalog model ID.

The Moonshot route takes the bare Kimi ids, not the catalog's
`moonshotai/`-prefixed form."
  (if (equal provider "moonshotai")
      (string-remove-prefix "moonshotai/" id)
    id))

(defun szum-generate--entry (model)
  "Render one catalog MODEL as a `szum-llm-models' entry."
  (let* ((row (alist-get 'row model))
         (id (alist-get 'id model))
         (provider-name (alist-get 'provider model))
         (provider (szum-generate--provider provider-name
                                            (alist-get 'protocol model)))
         (slug (szum-generate--slug row id))
         (reasoning (alist-get 'reasoning model))
         (levels (alist-get 'levels reasoning))
         (highest (alist-get 'highest reasoning))
         (ceiling (min (alist-get 'maxOutputTokens model)
                       (or (cdr (assoc slug szum-generate--model-token-caps))
                           most-positive-fixnum)))
         (max-tokens (min szum-generate--max-tokens-cap ceiling)))
    (format (concat "    (%s\n"
                    "     :label %s\n"
                    "     :provider %s\n"
                    "     :model %s\n"
                    "     :max-tokens %d\n"
                    "     :context-window %d\n"
                    "     :max-output-tokens %d\n"
                    "     :reasoning-levels (%s)\n"
                    "     :reasoning-highest %s)")
            (prin1-to-string slug)
            (prin1-to-string slug)
            (prin1-to-string provider)
            (prin1-to-string (szum-generate--wire-id provider-name id))
            max-tokens
            (alist-get 'contextWindow model)
            ceiling
            (mapconcat #'prin1-to-string levels " ")
            (prin1-to-string highest))))

(defun szum-generate--render (catalog)
  "Render the whole `szum-llm-catalog' file for CATALOG."
  (let ((models (szum-generate--selected-models (alist-get 'models catalog))))
    (concat
     ";;; szum-llm-catalog.el --- Model rows from the szum-dsh catalog"
     "  -*- lexical-binding: t; -*-\n"
     "\n"
     ";;; Commentary:\n"
     "\n"
     ";; Generated by scripts/generate-catalog.el from\n"
     (format ";;   %s\n;;   commit %s, captured %s.\n"
             (alist-get 'source catalog)
             (alist-get 'sourceCommit catalog)
             (alist-get 'capturedAt catalog))
     ";; Do not edit by hand: run `make catalog'.\n"
     "\n"
     ";;; Code:\n"
     "\n"
     "(defconst szum-llm-catalog\n"
     "  '(\n"
     (mapconcat #'szum-generate--entry models "\n")
     ")\n"
     "  \"Model rows generated from the szum-dsh catalog.\n"
     "\n"
     "Each row is (ID . PLIST) for `szum-llm-models'; that variable documents\n"
     "the fields.  A row also carries :max-output-tokens, the completion\n"
     "ceiling the model can produce, and the reasoning ladder as\n"
     ":reasoning-levels and\n"
     ":reasoning-highest.  Rows the resource does not describe, such as the\n"
     "hand-written DeepSeek entries, stay in `szum-llm-models'.  Wire ids\n"
     "follow the provider: RouterAI takes the catalog id, Moonshot takes the\n"
     "bare Kimi id.\")\n"
     "\n"
     "(provide 'szum-llm-catalog)\n"
     ";;; szum-llm-catalog.el ends here\n")))

(defun szum-generate--validate-reasoning (row model)
  "Signal an error unless ROW in MODEL carries a complete reasoning block.

The source schema marks `reasoning' required, so a row without it is a corrupt
input rather than an old format: fail loudly instead of emitting a partial
row."
  (let* ((reasoning (alist-get 'reasoning model))
         (levels (alist-get 'levels reasoning))
         (highest (alist-get 'highest reasoning)))
    (unless (and reasoning (listp reasoning))
      (error "generate-catalog: row %S has no reasoning block" row))
    (unless (and (listp levels) levels
                 (seq-every-p (lambda (level)
                                (and (stringp level)
                                     (not (string-empty-p level))))
                              levels))
      (error "generate-catalog: row %S has no valid reasoning levels" row))
    (unless (= (length levels)
               (length (delete-dups (copy-sequence levels))))
      (error "generate-catalog: row %S repeats a reasoning level" row))
    (unless (and (stringp highest) (not (string-empty-p highest)))
      (error "generate-catalog: row %S has no reasoning highest level" row))
    (unless (member highest levels)
      (error "generate-catalog: row %S has reasoning highest %S outside its levels"
             row highest))))

(defun szum-generate--validate (catalog)
  "Signal an error unless CATALOG is complete and self-consistent."
  (dolist (field '(source sourceCommit capturedAt))
    (let ((value (alist-get field catalog)))
      (unless (and (stringp value) (not (string-empty-p value)))
        (error "generate-catalog: catalog is missing %s" field))
      ;; These are interpolated into the generated file; a newline would
      ;; inject Lisp into a file that is then `require'd.
      (when (string-match-p "[\r\n]" value)
        (error "generate-catalog: %s must not contain a newline" field))))
  (let ((models (alist-get 'models catalog)))
    (unless (and (listp models) models)
      (error "generate-catalog: catalog has no models"))
    (let ((seen nil))
      (dolist (model models)
        (let ((row (alist-get 'row model))
              (id (alist-get 'id model))
              (protocol (alist-get 'protocol model))
              (max-tokens (alist-get 'maxOutputTokens model)))
          (unless (and (stringp row) (not (string-empty-p row)))
            (error "generate-catalog: model has no non-empty row name"))
          (unless (and (stringp id) (not (string-empty-p id)))
            (error "generate-catalog: row %S has no non-empty id" row))
          (unless (member protocol '("openai" "anthropic"))
            (error "generate-catalog: row %S has unknown protocol %S"
                   row protocol))
          (unless (and (integerp max-tokens) (> max-tokens 0))
            (error "generate-catalog: row %S has no positive maxOutputTokens"
                   row))
          (let ((context-window (alist-get 'contextWindow model)))
            (unless (and (integerp context-window) (> context-window 0))
              (error "generate-catalog: row %S has no positive contextWindow"
                     row)))
          (szum-generate--validate-reasoning row model)
          (let ((slug (szum-generate--slug row id)))
            (when (string-empty-p slug)
              (error "generate-catalog: row %S yields an empty id" row))
            (when (member slug seen)
              (error "generate-catalog: duplicate id %S" slug))
            (push slug seen)))))))

(defun szum-generate--main ()
  "Read the catalog named by SZUM_CATALOG and rewrite the generated file."
  (let* ((script (or load-file-name buffer-file-name))
         (root (file-name-directory
                (directory-file-name (file-name-directory script))))
         (catalog-path (expand-file-name
                        (or (getenv "SZUM_CATALOG") szum-generate--default-catalog)
                        root))
         (output (expand-file-name "lisp/szum-llm-catalog.el" root))
         (json-object-type 'alist)
         (json-array-type 'list)
         (json-key-type 'symbol)
         (json-null nil))
    (unless (file-readable-p catalog-path)
      (error "generate-catalog: cannot read %s" catalog-path))
    (let* ((coding-system-for-read 'utf-8)
           (catalog (json-read-file catalog-path)))
      (szum-generate--validate catalog)
      (let ((text (szum-generate--render catalog))
            (temp (make-temp-file "szum-catalog" nil ".el")))
        (unwind-protect
            (let ((coding-system-for-write 'utf-8))
              (with-temp-file temp (insert text))
              (rename-file temp output t))
          (when (file-exists-p temp)
            (delete-file temp)))
        (message "Wrote %s (%d models) from %s"
                 output
                 (length (szum-generate--selected-models
                          (alist-get 'models catalog)))
                 catalog-path)))))

(szum-generate--main)

;;; generate-catalog.el ends here
