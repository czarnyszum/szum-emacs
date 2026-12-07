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
;; the constitution (system prompt), the per-language output conventions and
;; the request/replace machinery.

;;; Code:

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
  "System prompt (constitution) sent with every szum-comments request.

Treat it as the product specification for the editor: it fixes what the
model may change (comment text only) and what it may not (code), and it
makes the model return source rather than commentary.  The per-language
output conventions in `szum-comments--format-rules' are appended after it."
  :type 'string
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

(defun szum-comments--read-instructions ()
  "Read optional free-form instructions; return nil when left blank."
  (let ((text (read-string "Additional instructions (RET for none): ")))
    (and text
         (not (string-empty-p (string-trim text)))
         (string-trim text))))

(defvar-local szum-comments--pending nil
  "Non-nil while a request for this buffer is in flight.")

(defun szum-comments--transform (beg end command)
  "Rewrite the comments between BEG and END, reporting as COMMAND.

The request runs asynchronously; the text is replaced only if the buffer has
not changed in the meantime."
  (when szum-comments--pending
    (user-error "%s: a request is already running in this buffer" command))
  (when buffer-read-only
    (user-error "%s: buffer is read-only" command))
  (let ((source (buffer-substring-no-properties beg end)))
    (when (string-blank-p source)
      (user-error "%s: nothing to rewrite" command))
    (let* ((buffer (current-buffer))
           (tick (buffer-chars-modified-tick))
           (start (copy-marker beg))
           (end (copy-marker end t))
           (language (szum-comments-language))
           (model (szum-llm-select-model))
           (spec (szum-llm-model-spec model))
           (instructions (szum-comments--read-instructions))
           (system (szum-comments-system-prompt language))
           (user (szum-comments-user-message source instructions language)))
      (setq szum-comments--pending t)
      (message "%s: asking %s..." command (plist-get spec :label))
      (szum-llm-complete
       spec system user
       (lambda (result)
         (when (buffer-live-p buffer)
           (with-current-buffer buffer
             (setq szum-comments--pending nil)
             (if (/= tick (buffer-chars-modified-tick))
                 (message "%s: buffer changed while waiting; result discarded"
                          command)
               (let* ((rewritten (szum-llm-strip-fences result))
                      (final (if (and (string-suffix-p "\n" source)
                                      (not (string-suffix-p "\n" rewritten)))
                                 (concat rewritten "\n")
                               rewritten))
                      (inhibit-read-only t))
                 (undo-boundary)
                 (goto-char start)
                 (delete-region start end)
                 (insert final)
                 (undo-boundary))
               (message "%s: done" command)))))
       (lambda (error-message)
         (when (buffer-live-p buffer)
           (with-current-buffer buffer
             (setq szum-comments--pending nil)))
         (message "%s failed: %s" command error-message))))))

;;;###autoload
(defun szum-comments ()
  "Rewrite and extend the comments in the whole buffer with an LLM.

Comments get correct grammar and spelling plus the extra explanation a
reader needs; code is left untouched.  Prompts for a model and for optional
additional instructions."
  (interactive)
  (szum-comments--transform (point-min) (point-max) "szum-comments"))

(provide 'szum-comments)
;;; szum-comments.el ends here
