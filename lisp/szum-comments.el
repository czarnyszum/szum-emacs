;;; szum-comments.el --- Rewrite source comments with an LLM  -*- lexical-binding: t; -*-

;; Author: czarnyszum
;; Version: 0.1.0
;; Package-Requires: ((emacs "27.1") (szum-llm "0.1.0"))
;; Keywords: tools, convenience
;; URL: https://github.com/czarnyszum/szum-emacs

;;; Commentary:

;; `szum-comments' rewrites the comments of the whole buffer: it fixes their
;; grammar and spelling and extends them with the explanation a reader needs.
;; Code is never touched.  `szum-comments-region' in the companion file does
;; the same for the active region.
;;
;; This file also holds the pieces both commands share: language detection,
;; the constitutions (system prompts), the per-language output conventions and
;; the request/replace machinery.

;;; Code:

(require 'newcomment)
(require 'seq)
(require 'subr-x)
(require 'szum-llm)

(defgroup szum-comments nil
  "Rewrite source comments with a large language model."
  :group 'tools
  :prefix "szum-comments-")

(defcustom szum-comments-constitution
  "You are a meticulous technical editor embedded in a programmer's editor.

You are given one file, or one region of a file, of source code.  Rewrite
the comments in it and nothing else.

Rules:
1. Correct grammar, spelling, punctuation and wording in every comment.
   Keep the author's meaning and tone; do not flatten technical nuance.
2. Extend each comment with the explanation a new reader needs: the intent,
   the preconditions and invariants, units and ranges, error behaviour,
   edge cases, or the reason behind a non-obvious trade-off.  Add at most a
   few sentences per comment, and never merely restate the code.
3. Do not add comments to code that has none, and do not delete comments.
4. Leave code untouched: identifiers, expressions, literals, the indentation
   of code lines and the comment delimiters stay exactly as they are.  Only
   the text inside a comment may change.
5. Keep the existing comment style, placement and language.  Do not reflow a
   comment into a different shape unless the output convention requires it.
6. Return the complete input, rewritten, and nothing else: no Markdown code
   fences, no explanation, no preamble.  If the input contains no comments,
   return it unchanged."
  "System prompt (constitution) for the whole-span fallback request.

Treat it as the product specification for the editor: it fixes what the
model may change (comment text only) and what it may not (code), and it
makes the model return source rather than commentary.  The per-language
output conventions in `szum-comments--format-rules' are appended after it."
  :type 'string
  :group 'szum-comments)

(defcustom szum-comments-comment-constitution
  "You are a meticulous technical editor for source comments. You receive the comments of one file as a numbered list. Each record starts with a line `@N`, then the comment exactly as written, then a line `--`, then up to two lines of the code that follow it, then `==`.

Rewrite each comment so it is correct and useful:
1. Fix grammar, spelling, punctuation and wording. Keep the author's meaning, terminology and language.
2. Extend it with what a new reader needs: intent, preconditions and invariants, units and ranges, error behaviour, edge cases, or the reason for a non-obvious trade-off. At most a few sentences. Never merely restate the code.
3. Keep each comment's delimiters and indentation exactly as given. `//` stays `//`, `--` stays `--`, `{- -}` stays a block. Rust: write a comment that documents the item below as `///`, or `//!` for a module, but never promote an implementation remark. Haskell: `-- |` before the declaration it documents, `-- ^` after what it documents. Other languages: never introduce a style the file does not use.
4. Never merge, split, drop, reorder or renumber comments. Return every record.

Reply with one block per comment, in the same order: the same `@N` line, the rewritten comment, then `--`. No other text, no fences, no explanation."
  "System prompt (constitution) for the comment-extraction request.

Unlike `szum-comments-constitution', the model receives numbered comments
with a little following code as context, not the whole source, and answers
with one block per comment id."
  :type 'string
  :group 'szum-comments)

(defcustom szum-comments-protected-comment-regexps
  '("\\`#!"
    "-\\*-"
    "SPDX-License-Identifier"
    "Copyright"
    "#pragma"
    "noqa"
    "eslint-disable"
    "prettier-ignore"
    "@ts-ignore"
    "//go:"
    ";;; Code:"
    "Package-Requires:")
  "Regexps for comments that are neither sent to the model nor modified.

Each regexp is matched case-insensitively against the comment text.  The
defaults cover shebangs, Emacs modelines, SPDX and copyright notices,
pragmas, lint and formatter directives and the Lisp package header."
  :type '(repeat regexp)
  :group 'szum-comments)

(defconst szum-comments--format-rules
  '((rust . "Output convention: this is Rust. Write documentation comments as rustdoc: `///` for the item that follows and `//!` for the enclosing module or crate. Keep plain `//` notes for implementation remarks that are not part of the public API; do not promote an ordinary `//` comment to a doc comment unless it documents the following item.")
    (haskell . "Output convention: this is Haskell. Write documentation as Haddock: `-- |` before the declaration it documents, `-- ^` after the argument or type it documents, and `{- | ... -}` where a multi-line block is clearer. Keep plain `--` notes for implementation remarks that are not part of the documented interface.")
    (other . "Output convention: use the comment syntax the file already uses. Do not introduce a comment style the file does not contain, and do not reformat code or string literals."))
  "Per-language output conventions appended to `szum-comments-constitution'.")

(defun szum-comments-language (&optional buffer)
  "Return the language of BUFFER as `rust', `haskell' or `other'.

The major mode decides; the file extension is the fallback."
  (with-current-buffer (or buffer (current-buffer))
    (let ((mode (and (boundp 'major-mode) major-mode))
          (extension (and buffer-file-name
                          (downcase (or (file-name-extension buffer-file-name)
                                        "")))))
      (cond
       ((memq mode '(rust-mode rust-ts-mode rustic-mode)) 'rust)
       ((memq mode '(haskell-mode haskell-ts-mode
                     haskell-literate-mode literate-haskell-mode))
        'haskell)
       ((equal extension "rs") 'rust)
       ((member extension '("hs" "lhs")) 'haskell)
       ((and mode (string-match-p "rust" (symbol-name mode))) 'rust)
       ((and mode (string-match-p "haskell" (symbol-name mode))) 'haskell)
       (t 'other)))))

(defun szum-comments-system-prompt (&optional language)
  "Return the system prompt for LANGUAGE, defaulting to the current buffer's."
  (let* ((language (or language (szum-comments-language)))
         (rule (or (cdr (assq language szum-comments--format-rules))
                   (cdr (assq 'other szum-comments--format-rules)))))
    (concat szum-comments-constitution "\n\n" rule)))

(defun szum-comments-user-message (source instructions language)
  "Return the user message for SOURCE with optional INSTRUCTIONS and LANGUAGE."
  (let ((language-name (if (eq language 'other)
                           "the language of the file"
                         (capitalize (symbol-name language)))))
    (concat
     (when (and instructions
                (not (string-empty-p (string-trim instructions))))
       (format "Additional instructions from the user:\n%s\n\n"
               (string-trim instructions)))
     (format "Language: %s\n\nRewrite the comments in the following source.\n\n%s"
             language-name source))))

(defvar szum-comments-instructions-history nil
  "Previous additional-instruction strings.

`M-p' in the prompt recalls them.")

(defun szum-comments--read-instructions ()
  "Read optional free-form instructions; return nil when left blank.

Non-empty input is recorded in `szum-comments-instructions-history'."
  (let ((text (read-string "Additional instructions (RET for none): "
                           nil 'szum-comments-instructions-history)))
    (and text
         (not (string-empty-p (string-trim text)))
         (string-trim text))))

(defvar-local szum-comments--pending nil
  "Non-nil while a request for this buffer is in flight.")

(defvar-local szum-comments--request-id 0
  "Counter identifying the request currently in flight in this buffer.")

(defun szum-comments--acceptable-p (result)
  "Return non-nil when RESULT may replace the source.

A truncated answer, or a stop reason other than a normal one, would drop or
mangle code, so such results are shown to the user instead of applied."
  (let ((stop (plist-get result :stop)))
    (and (not (plist-get result :truncated))
         (or (null stop)
             (member stop (pcase (plist-get result :format)
                            ('openai '("stop"))
                            (_ '("end_turn" "stop_sequence"))))))))

(defun szum-comments--normalise-newlines (text source)
  "Give TEXT the trailing-newline shape of SOURCE."
  (cond
   ((and (string-suffix-p "\n" source)
         (not (string-suffix-p "\n" text)))
    (concat text "\n"))
   ((and (not (string-suffix-p "\n" source))
         (string-suffix-p "\n" text))
    (string-remove-suffix "\n" text))
   (t text)))

(defun szum-comments--unfence (text source)
  "Strip a wrapping Markdown fence from TEXT unless SOURCE is fenced.

A region selected inside a Markdown or Org fenced block starts and ends with
a fence; stripping there would delete the user's own delimiters."
  (if (string-match-p "\\`[ \t]*\\(```\\|~~~\\)" source)
      text
    (szum-llm-strip-fences text)))

(defun szum-comments--show-result (text reason)
  "Show TEXT in a result buffer because it was not applied, for REASON."
  (let ((buffer (get-buffer-create "*szum-comments result*")))
    (with-current-buffer buffer
      (erase-buffer)
      (insert text)
      (goto-char (point-min))
      (setq-local header-line-format (concat "not applied: " reason)))
    (display-buffer buffer)
    (message "szum-comments: answer not applied (%s); see *szum-comments result*"
             reason)))

(defun szum-comments--apply (buffer start end text)
  "Replace START..END in BUFFER with TEXT.

The change is atomic and goes through `replace-buffer-contents', so point,
markers and overlays survive and the undo record stays small."
  (with-current-buffer buffer
    (when buffer-read-only
      (user-error "buffer became read-only"))
    (save-restriction
      (widen)
      (let ((from (marker-position start))
            (to (marker-position end)))
        (unless (and from to (<= from to))
          (error "the span is no longer valid"))
        (atomic-change-group
          (with-temp-buffer
            (insert text)
            (let ((replacement (current-buffer)))
              (with-current-buffer buffer
                (save-restriction
                  (narrow-to-region from to)
                  (replace-buffer-contents replacement))))))))))

(defun szum-comments--comment-open (start)
  "Return the leading delimiter of the comment at START, as written.

The delimiter is the run of non-alphanumeric, non-whitespace characters
at START, extended in Haskell by a Haddock `|' or `^' marker, so `//',
`///', `//!', `-- |', `{-' and `#' stay distinct."
  (save-excursion
    (goto-char start)
    (if (looking-at "[^[:alnum:][:space:]]+")
        (let ((open (match-string-no-properties 0)))
          (if (and (eq (szum-comments-language) 'haskell)
                   (string= open "--")
                   (progn (goto-char (+ start (length open)))
                          (looking-at "[ \t]*[|^]")))
              (concat open (match-string-no-properties 0))
            open))
      (if (and comment-start (not (string-empty-p comment-start)))
          (string-trim comment-start)
        ""))))

(defun szum-comments--scan-comments (beg end)
  "Return the comments between BEG and END as plists.

Each plist carries :start, :end (exclusive), :text and :open.  Only
comments that end inside the span are returned.  The scan uses the major
mode's comment syntax, so comment markers inside strings are ignored."
  (save-excursion
    (save-restriction
      (widen)
      (comment-normalize-vars t)
      (let ((pos beg)
            (comments nil))
        (while (< pos end)
          (goto-char pos)
          (let ((start (comment-search-forward end t)))
            (if (null start)
                (setq pos end)
              (goto-char start)
              (comment-forward)
              (if (<= (point) start)
                  ;; A broken mode must not trap the scan in a loop.
                  (setq pos (min end (1+ start)))
                (let* ((finish (point))
                       (stop (if (eq (char-before finish) ?\n)
                                 (1- finish)
                               finish)))
                  (when (<= stop end)
                    (push (list :start start
                                :end stop
                                :text (buffer-substring-no-properties
                                       start stop)
                                :open (szum-comments--comment-open start))
                          comments))
                  (setq pos finish))))))
        (nreverse comments)))))

(defun szum-comments--comment-context (pos end)
  "Return up to two lines of buffer text after POS, no further than END.

Leading newline is skipped, trailing whitespace is removed and the result
is truncated to 160 characters, matching the context section of the
comment protocol."
  (save-excursion
    (save-restriction
      (widen)
      (let ((start (if (and (< pos end) (eq (char-after pos) ?\n))
                       (1+ pos)
                     pos)))
        (goto-char start)
        (forward-line 2)
        (truncate-string-to-width
         (string-trim-right
          (buffer-substring-no-properties start (min end (point))))
         160)))))

(defun szum-comments--protected-comment-p (text)
  "Return non-nil when TEXT matches a protected comment pattern.

Matching is case-insensitive; the patterns live in
`szum-comments-protected-comment-regexps'."
  (let ((case-fold-search t))
    (seq-some (lambda (regexp) (string-match-p regexp text))
              szum-comments-protected-comment-regexps)))

(defun szum-comments--request-records (comments instructions)
  "Return the user message for COMMENTS, with optional INSTRUCTIONS.

COMMENTS is the list returned by `szum-comments--scan-comments'; ids are
assigned in order from 1.  Each record carries the comment exactly as
written, then up to two lines of following code in the current buffer,
framed by `--' and `=='."
  (concat
   (when (and instructions
              (not (string-empty-p (string-trim instructions))))
     (format "Additional instructions from the user:\n%s\n\n"
             (string-trim instructions)))
   (let ((id 0))
     (mapconcat
      (lambda (comment)
        (setq id (1+ id))
        (let ((context (szum-comments--comment-context
                        (plist-get comment :end) (point-max))))
          (format "@%d\n%s\n--\n%s%s==\n"
                  id
                  (plist-get comment :text)
                  context
                  (if (string-empty-p context) "" "\n"))))
      comments ""))))

(defun szum-comments--parse-reply (reply)
  "Return an alist of (ID . COMMENT-TEXT) parsed from REPLY.

Parsing is line by line: a line matching `^@N$' opens a record, the
following lines up to a line equal to `--' are its text, and anything
else is ignored.  Malformed or unterminated records are dropped."
  (let ((id nil)
        (lines nil)
        (records nil))
    (dolist (line (split-string (or reply "") "\n"))
      (when (string-suffix-p "\r" line)
        (setq line (substring line 0 -1)))
      (cond
       ((string-match "\\`@\\([0-9]+\\)\\'" line)
        ;; A new record before the previous `--' drops the previous one.
        (setq lines nil
              id (string-to-number (match-string 1 line))))
       ((null id) nil)
       ((string= line "--")
        (let ((text (mapconcat #'identity (nreverse lines) "\n")))
          (when (and lines (not (string-empty-p (string-trim text))))
            (push (cons id text) records)))
        (setq id nil
              lines nil))
       ((string= line "==")
        ;; An unterminated record ends here and is dropped.
        (setq id nil
              lines nil))
       (t
        (push line lines))))
    (nreverse records)))

(defun szum-comments--validate-reply (comments parsed)
  "Return validated (COMMENT . TEXT) pairs for PARSED.

COMMENTS is the numbered list sent in the request.  Every block must,
after trimming, still start with its original comment opener, with
`comment-start', or (in Haskell) with `{-`.  A block that fails signals
an error so the caller can show the whole reply and apply nothing."
  (let ((fallback (and comment-start (string-trim comment-start)))
        (haskell (eq (szum-comments-language) 'haskell))
        (seen nil)
        (validated nil))
    (dolist (entry parsed)
      (let* ((id (car entry))
             (text (string-trim (cdr entry)))
             (comment (and (> id 0)
                           (<= id (length comments))
                           (nth (1- id) comments)))
             (open (and comment (plist-get comment :open))))
        (when (memq id seen)
          (error "reply repeats block @%d" id))
        (push id seen)
        (unless (or (and open
                         (not (string-empty-p open))
                         (string-prefix-p open text))
                    (and fallback
                         (not (string-empty-p fallback))
                         (string-prefix-p fallback text))
                    (and haskell (string-prefix-p "{-" text)))
          (error "reply block @%d does not start like a comment" id))
        (when comment
          (push (cons comment text) validated))))
    (nreverse validated)))

(defun szum-comments--apply-comment-edits (buffer edits)
  "Replace comment spans in BUFFER according to EDITS.

Each edit is (START-MARKER END-MARKER TEXT).  Edits are applied from the
end of the buffer backwards inside one atomic change group, so the
markers of earlier spans stay valid.  Trailing whitespace is stripped
from TEXT; the newline that follows a comment lies outside its span and
is left alone."
  (with-current-buffer buffer
    (when buffer-read-only
      (user-error "buffer became read-only"))
    (save-restriction
      (widen)
      (atomic-change-group
        (dolist (edit (sort (copy-sequence edits)
                            (lambda (a b)
                              (> (marker-position (car a))
                                 (marker-position (car b))))))
          (let ((start (car edit))
                (end (cadr edit))
                (text (string-trim-right (caddr edit))))
            (when (or (null (marker-position start))
                      (null (marker-position end))
                      (> (marker-position start) (marker-position end)))
              (error "a comment span is no longer valid"))
            (delete-region start end)
            (goto-char start)
            (insert text)))))))

(defun szum-comments--finish (result context)
  "Apply RESULT for the request described by CONTEXT.

CONTEXT is a plist with :buffer, :tick, :command, :id and :apply.  The
answer is applied only when it is complete and the buffer's modification
tick is unchanged; otherwise it is shown in the result buffer instead."
  (let ((buffer (plist-get context :buffer))
        (tick (plist-get context :tick))
        (command (plist-get context :command))
        (id (plist-get context :id))
        (apply-function (plist-get context :apply)))
    (when (and (buffer-live-p buffer)
               (= id (buffer-local-value 'szum-comments--request-id buffer)))
      (with-current-buffer buffer
        (setq szum-comments--pending nil)
        (cond
         ((/= tick (buffer-chars-modified-tick))
          (message "%s: buffer changed while waiting; result discarded"
                   command))
         ((not (szum-comments--acceptable-p result))
          (szum-comments--show-result
           (string-trim (or (plist-get result :text) ""))
           (if (plist-get result :truncated)
               "truncated at :max-tokens"
             (format "stop reason %s" (plist-get result :stop)))))
         (t
          (condition-case apply-error
              (progn
                (funcall apply-function (plist-get result :text))
                (message "%s: done" command))
            (error
             (szum-comments--show-result
              (string-trim (or (plist-get result :text) ""))
              (format "could not apply: %s" apply-error))
             (message "%s: could not apply the answer (%s)"
                      command apply-error)))))))))

(defun szum-comments--transform-whole (buffer start end language instructions
                                              command)
  "Prepare the whole-span request for BUFFER's START..END.

Return a plist with :system, :user and :apply.  LANGUAGE, INSTRUCTIONS
and COMMAND are as in `szum-comments--transform'."
  (let ((source (buffer-substring-no-properties start end)))
    (when (string-blank-p source)
      (user-error "%s: nothing to rewrite" command))
    (list :system (szum-comments-system-prompt language)
          :user (szum-comments-user-message source instructions language)
          :apply (lambda (text)
                   (szum-comments--apply
                    buffer start end
                    (szum-comments--normalise-newlines
                     (szum-comments--unfence text source)
                     source))))))

(defun szum-comments--transform-comments (buffer comments instructions)
  "Prepare the comment-extraction request for COMMENTS in BUFFER.

Return a plist with :system, :user and :apply.  INSTRUCTIONS is the
optional free-form text from the prompt."
  (list :system szum-comments-comment-constitution
        :user (szum-comments--request-records comments instructions)
        :apply
        (lambda (reply)
          (let* ((parsed (szum-comments--parse-reply reply))
                 (validated (szum-comments--validate-reply comments parsed)))
            (unless validated
              (error "the reply contains no comment blocks"))
            (let ((edits (mapcar
                         (lambda (pair)
                           (let ((comment (car pair)))
                             (list (copy-marker (plist-get comment :start))
                                   (copy-marker (plist-get comment :end))
                                   (cdr pair))))
                         validated)))
            (szum-comments--apply-comment-edits buffer edits))))))

(defun szum-comments--transform (beg end command)
  "Rewrite the comments between BEG and END, reporting as COMMAND.

The request runs asynchronously; the text is replaced only if the buffer
has not changed in the meantime and the answer is complete.  In the
normal path only comment spans are scanned and written; code is never
sent for rewriting.  A mode without comment syntax falls back to the
original whole-span request."
  (when szum-comments--pending
    (user-error "%s: a request is already running in this buffer" command))
  (when buffer-read-only
    (user-error "%s: buffer is read-only" command))
  (when (string-blank-p (buffer-substring-no-properties beg end))
    (user-error "%s: nothing to rewrite" command))
  (let* ((buffer (current-buffer))
         (start (copy-marker beg))
         (end (copy-marker end t))
         (language (szum-comments-language))
         (model (szum-llm-select-model))
         (spec (szum-llm-model-spec model))
         (instructions (szum-comments--read-instructions))
         ;; Read the tick after the prompts.  An edit made while a prompt
         ;; was open is then either part of the request or invalidates the
         ;; tick, never silently applied over a span that no longer matches.
         (tick (buffer-chars-modified-tick))
         (id (1+ szum-comments--request-id))
         (plan
          (if (null comment-start)
              (szum-comments--transform-whole buffer start end language
                                              instructions command)
            (let ((comments
                   (seq-remove
                    (lambda (comment)
                      (szum-comments--protected-comment-p
                       (plist-get comment :text)))
                    (szum-comments--scan-comments start end))))
              (when comments
                (szum-comments--transform-comments buffer comments
                                                   instructions))))))
    (if (null plan)
        (message "%s: no comments found" command)
      (setq szum-comments--request-id id
            szum-comments--pending t)
      (message "%s: asking %s..." command (plist-get spec :label))
      (condition-case err
          (szum-llm-complete
           spec
           (plist-get plan :system)
           (plist-get plan :user)
           (lambda (result)
             (szum-comments--finish
              result
              (list :buffer buffer
                    :tick tick
                    :command command
                    :id id
                    :apply (plist-get plan :apply))))
           (lambda (error-message)
             (when (and (buffer-live-p buffer)
                        (= id (buffer-local-value 'szum-comments--request-id
                                                  buffer)))
               (with-current-buffer buffer
                 (setq szum-comments--pending nil)))
             (message "%s failed: %s" command error-message)))
        (error
         (setq szum-comments--pending nil)
         (signal (car err) (cdr err)))))))

;;;###autoload
(defun szum-comments ()
  "Rewrite and extend the comments in the whole buffer with an LLM.

Comments get correct grammar and spelling plus the extra explanation a
reader needs; code is left untouched.  Prompts for a model and for optional
additional instructions.

An answer cut off at the token budget, or stopped for any reason other than
normal completion, is shown in `*szum-comments result*' instead of being
applied, so a partial answer cannot truncate the buffer."
  (interactive)
  (save-restriction
    (widen)
    (szum-comments--transform (point-min) (point-max) "szum-comments")))

;;;###autoload
(defun szum-comments-cancel ()
  "Abandon the request running in the current buffer.

The answer is ignored if it arrives later."
  (interactive)
  (if (not szum-comments--pending)
      (message "szum-comments: no request is running in this buffer")
    (setq szum-comments--request-id (1+ szum-comments--request-id)
          szum-comments--pending nil)
    (message "szum-comments: request abandoned")))

(provide 'szum-comments)
;;; szum-comments.el ends here
