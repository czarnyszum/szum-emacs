;;; szum-comments.el --- Rewrite source comments with an LLM  -*- lexical-binding: t; -*-

;; Author: czarnyszum
;; Version: 0.1.0
;; Package-Requires: ((emacs "27.1") (szum-llm "0.1.0") (szum-prompt "0.1.0") (szum-transform "0.1.0"))
;; Keywords: tools, convenience
;; URL: https://github.com/czarnyszum/szum-emacs

;;; Commentary:

;; `szum-comments' rewrites the comments of the whole buffer: it fixes their
;; grammar and spelling and extends them with the explanation a reader needs.
;; Code is never touched.  `szum-comments-region' in the companion file does
;; the same for the active region.
;;
;; This file keeps the comment-specific parts: language detection, the
;; constitutions (system prompts), the per-language output conventions, the
;; comment scan and protection, and the record framing and reply protocol.
;; `szum-prompt' assembles the prompts; `szum-transform' runs the request,
;; applies the answer atomically and shows a result that must not be applied.

;;; Code:

(require 'newcomment)
(require 'seq)
(require 'subr-x)
(require 'szum-llm)
(require 'szum-prompt)
(require 'szum-transform)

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

(defun szum-comments--language-rule (&optional language)
  "Return the output convention for LANGUAGE, defaulting to the current buffer's."
  (let ((language (or language (szum-comments-language))))
    (or (cdr (assq language szum-comments--format-rules))
        (cdr (assq 'other szum-comments--format-rules)))))

(defun szum-comments-system-prompt (&optional language)
  "Return the system prompt for LANGUAGE, defaulting to the current buffer's."
  (szum-prompt-system szum-comments-constitution
                      (szum-comments--language-rule language)))

(defun szum-comments--context (&optional language)
  "Return the context lines of a whole-span request in LANGUAGE."
  (let* ((language (or language (szum-comments-language)))
         (name (if (eq language 'other)
                   "the language of the file"
                 (capitalize (symbol-name language)))))
    (list (format "Language: %s" name)
          "Rewrite the comments in the following source.")))

(defun szum-comments--whole-span-task (source instructions)
  "Return the task plist for rewriting SOURCE as one span.

INSTRUCTIONS is the optional additional-instructions string; the language
and its output convention come from the current buffer.  The task carries no
:apply, so the runner replaces the span with the normalised reply, the same
plain-rewrite path as `szum-text'."
  (let ((plan (szum-prompt-plan
               :constitution szum-comments-constitution
               :conventions (szum-comments--language-rule)
               :instructions instructions
               :context (szum-comments--context)
               :body source)))
    (list :system (plist-get plan :system)
          :user (plist-get plan :user))))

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

(defun szum-comments--request-records (comments)
  "Return the rendered records for COMMENTS.

COMMENTS is the list returned by `szum-comments--scan-comments'; ids are
assigned in order from 1.  Each record carries the comment exactly as
written, then up to two lines of following code in the current buffer,
framed by `--' and `=='."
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
     comments "")))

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

(defun szum-comments--occurrences (needle haystack)
  "Return the number of non-overlapping occurrences of NEEDLE in HAYSTACK."
  (let ((start 0)
        (count 0))
    (while (string-match (regexp-quote needle) haystack start)
      (setq count (1+ count)
            start (match-end 0)))
    count))

(defun szum-comments--reply-opens (comment)
  "Return the prefixes that mark a reply line as a comment for COMMENT.

They are the comment's own opener, the trimmed `comment-start', and (in
Haskell) a block-comment opener."
  (let ((open (and comment (plist-get comment :open)))
        (fallback (and comment-start (string-trim comment-start))))
    (append (and open (not (string-empty-p open)) (list open))
            (and fallback (not (string-empty-p fallback)) (list fallback))
            (and (eq (szum-comments-language) 'haskell) (list "{-")))))

(defun szum-comments--reply-line-opens (comment)
  "Return the prefixes every line of a line-comment reply for COMMENT needs.

This is `szum-comments--reply-opens' without the Haskell block opener: a reply
that parses as line comments must keep using a line comment on every line."
  (let ((open (and comment (plist-get comment :open)))
        (fallback (and comment-start (string-trim comment-start))))
    (append (and open (not (string-empty-p open)) (list open))
            (and fallback (not (string-empty-p fallback)) (list fallback)))))

(defun szum-comments--starts-like-comment-p (line opens)
  "Return non-nil when LINE, after its indentation, starts with one of OPENS."
  (let ((body (string-trim-left line)))
    (seq-some (lambda (open) (string-prefix-p open body)) opens)))

(defun szum-comments--reply-style (text)
  "Return the comment style TEXT starts in the buffer's syntax.

One of `line', `block', `unterminated', or nil when TEXT does not start a
comment.  TEXT is parsed in a temporary buffer with the current syntax table,
plus a sentinel newline that terminates a line comment, so `comment-end' is
not consulted: a language whose block comments exist only in the syntax table
is still recognized."
  (let ((table (syntax-table)))
    (with-temp-buffer
      (set-syntax-table table)
      (insert (or text "") "\n")
      (goto-char (point-min))
      (skip-chars-forward " \t\n\r\f\v")
      (cond
       ((eobp) nil)
       ((forward-comment 1) (if (eq (char-before) ?\n) 'line 'block))
       ((nth 4 (syntax-ppss (point-max))) 'unterminated)
       (t nil)))))

(defun szum-comments--one-complete-comment-p (text)
  "Return non-nil when TEXT is exactly one complete block comment.

TEXT is parsed in the buffer's syntax with a sentinel newline.  It must open a
comment at its first non-blank character, that comment must close, and nothing
but whitespace may follow it.  A missing closer or a second comment or any
bare text therefore fails."
  (let ((table (syntax-table)))
    (with-temp-buffer
      (set-syntax-table table)
      (insert (or text "") "\n")
      (goto-char (point-min))
      (skip-chars-forward " \t\n\r\f\v")
      (when (and (not (eobp))
                 (forward-comment 1))
        (skip-chars-forward " \t\n\r\f\v")
        (and (eobp)
             (not (nth 4 (syntax-ppss (point-max)))))))))

(defun szum-comments--check-line-reply (id text comment)
  "Signal unless every non-blank line of TEXT is a line comment for COMMENT."
  (let ((opens (szum-comments--reply-line-opens comment)))
    (dolist (line (cdr (split-string text "\n")))
      (unless (or (string-empty-p (string-trim line))
                  (szum-comments--starts-like-comment-p line opens))
        (error "reply block @%d has a line that is not a comment: %S"
               id (string-trim line))))))

(defun szum-comments--validate-reply (comments parsed)
  "Return validated (COMMENT . TEXT) pairs for PARSED.

COMMENTS is the numbered list sent in the request.  Every block must still be
one comment in the shape the buffer uses: its first line must start with the
comment's own opener, with `comment-start', or (in Haskell) with `{-`, and the
rest of the block is checked in the style its own text parses as:
a block comment must be exactly one complete comment in the buffer's syntax
\(starts with the opener, ends with its closing delimiter, and that delimiter
occurs once), while a line-comment reply must start every non-blank line with
a line-comment delimiter.  A line of bare code is refused in both styles.  A
block that fails signals an error so the caller can show the whole reply and
apply nothing."
  (let* ((end (and comment-end (string-trim comment-end)))
         (seen nil)
         (validated nil))
    (dolist (entry parsed)
      (let* ((id (car entry))
             (text (string-trim (cdr entry)))
             (comment (and (> id 0)
                           (<= id (length comments))
                           (nth (1- id) comments)))
             (opens (szum-comments--reply-opens comment)))
        (when (memq id seen)
          (error "reply repeats block @%d" id))
        (push id seen)
        (unless (szum-comments--starts-like-comment-p text opens)
          (error "reply block @%d does not start like a comment" id))
        (pcase (szum-comments--reply-style text)
          ('block
           (unless (szum-comments--one-complete-comment-p text)
             (error "reply block @%d is not one complete comment" id)))
          ('unterminated
           (error "reply block @%d is not one complete comment" id))
          ('line
           (szum-comments--check-line-reply id text comment))
          (_
           ;; The syntax table cannot classify TEXT (a mode may install its
           ;; comment syntax with `syntax-propertize'): fall back to the
           ;; `comment-end' rule, then to the line rule.
           (if (and end (not (string-empty-p end)))
               (unless (and (string-suffix-p end text)
                            (= 1 (szum-comments--occurrences end text)))
                 (error "reply block @%d is not one complete comment" id))
             (szum-comments--check-line-reply id text comment))))
        (when comment
          (push (cons comment text) validated))))
    (nreverse validated)))

(defun szum-comments--records-task (buffer comments instructions)
  "Return the task plist for rewriting COMMENTS in BUFFER.

INSTRUCTIONS is the optional additional-instructions string.  The :apply
function parses and validates the reply, then replaces the comment spans
atomically through `szum-transform-replace-spans'; trailing whitespace is
stripped because the newline after a comment lies outside its span."
  (let ((plan (szum-prompt-plan
               :constitution szum-comments-comment-constitution
               :conventions (szum-comments--language-rule)
               :instructions instructions
               :body (szum-comments--request-records comments))))
    (list :system (plist-get plan :system)
          :user (plist-get plan :user)
          :apply
          (lambda (reply)
            (let* ((parsed (szum-comments--parse-reply reply))
                   (validated (szum-comments--validate-reply comments parsed)))
              (unless validated
                (error "the reply contains no comment blocks"))
              (szum-transform-replace-spans
               buffer
               (mapcar
                (lambda (pair)
                  (let ((comment (car pair)))
                    (list (copy-marker (plist-get comment :start))
                          (copy-marker (plist-get comment :end))
                          (string-trim-right (cdr pair)))))
                validated)))))))

(defun szum-comments--run (span command model reasoning)
  "Rewrite the comments in SPAN, reporting as COMMAND.

SPAN is the cons of markers returned by `szum-transform-span-markers',
resolved before the instructions prompt so it follows the text when the user
edits while that prompt is open.  MODEL and REASONING are the request's model
and level; REASONING nil sends none.  Prompt for optional additional
instructions, build the task for the whole span or for the scanned comments,
and hand it with its request budget to `szum-transform-run'.  A mode without
comment syntax falls back to the whole-span request; a span with no comments
that may be sent reports that and returns without a request."
  (let ((instructions (szum-prompt-read-instructions)))
    (if (null comment-start)
        (szum-comments--dispatch
         span
         (szum-comments--whole-span-task
          (buffer-substring-no-properties (car span) (cdr span))
          instructions)
         model command reasoning)
      (let ((comments
             (seq-remove
              (lambda (comment)
                (szum-comments--protected-comment-p
                 (plist-get comment :text)))
              (szum-comments--scan-comments
               (marker-position (car span))
               (marker-position (cdr span))))))
        (if comments
            (szum-comments--dispatch
             span
             (szum-comments--records-task (current-buffer) comments
                                          instructions)
             model command reasoning)
          (message "%s: no comments found" command))))))

(defun szum-comments--dispatch (span task model command reasoning)
  "Run TASK for SPAN as COMMAND using MODEL, REASONING and the response budget.

REASONING nil sends no reasoning.  The system prompt counts against the
model's context window, so the budget is granted only after the prompt plan is
built.  `szum-llm-request-budget' signals `user-error' before any request when
the span cannot fit."
  (let* ((spec (szum-llm-with-reasoning (szum-llm-model-spec model) reasoning))
         (spec (szum-llm-request-budget
                spec
                (plist-get task :user)
                nil
                (plist-get task :system))))
    (szum-transform-run
     (car span) (cdr span)
     (append (list :command command :spec spec) task))))

;;;###autoload
(defun szum-comments (model &optional reasoning span)
  "Rewrite and extend the comments in the whole buffer with an LLM.

Comments get correct grammar and spelling plus the extra explanation a
reader needs; code is left untouched.  MODEL is a model id from
`szum-llm-models'.  REASONING is the level to request, or nil for none;
interactively both are prompted, the level from the model's advertised levels.
SPAN is the target as the cons of markers from
`szum-transform-span-markers'; the interactive form captures it before the
prompts, and a programmatic call without it resolves the span immediately.
Prompts for optional additional instructions.  Only the accessible portion of
the buffer is used, so narrowing restricts the rewrite.

An answer cut off at the token budget, or stopped for any reason other than
normal completion, is shown in `*szum-transform result*' instead of being
applied, so a partial answer cannot truncate the buffer."
  (interactive
   (let ((span (szum-transform-span-markers)))
     (let* ((model (szum-llm-select-model))
            (reasoning
             (szum-llm-select-reasoning (szum-llm-model-spec model) t)))
       (list model reasoning span))))
  (let ((span (or span (szum-transform-span-markers))))
    (szum-comments--run span "szum-comments" model reasoning)))

;;;###autoload
(defun szum-comments-cancel ()
  "Abandon the request running in the current buffer.

The answer is ignored if it arrives later."
  (interactive)
  (szum-transform-cancel))

(provide 'szum-comments)
;;; szum-comments.el ends here
