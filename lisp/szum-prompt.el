;;; szum-prompt.el --- Assemble prompts for the szum plugins  -*- lexical-binding: t; -*-

;; Author: czarnyszum
;; Version: 0.1.0
;; Package-Requires: ((emacs "27.1"))
;; Keywords: tools, convenience
;; URL: https://github.com/czarnyszum/szum-emacs

;;; Commentary:

;; Prompt assembly shared by the szum plugins.  A request prompt has two
;; parts: a system prompt built from a constitution and conventions, and one
;; user message built from optional instructions, context lines and the
;; payload.  This file knows nothing about buffers, models or the wire.

;;; Code:

(require 'cl-lib)
(require 'subr-x)

(defvar szum-prompt-instructions-history nil
  "Previous additional-instruction strings, most recent first.

Shared by every plugin, so \\[previous-history-element] recalls instructions
across commands.")

(defun szum-prompt--flatten (value)
  "Return VALUE as a flat list of strings; nil and non-strings are dropped."
  (cond ((stringp value) (list value))
        ((consp value) (apply #'append (mapcar #'szum-prompt--flatten value)))
        (t nil)))

(defun szum-prompt-join (blocks)
  "Return BLOCKS joined by a blank line.

BLOCKS is a list whose elements are strings or nil, possibly nested; a string
that is blank after `string-trim' is dropped.  Return nil when no block
survives.  The separator is exactly \"\\n\\n\"; each block is trimmed at both
ends first."
  (let (parts)
    (dolist (block (szum-prompt--flatten blocks)
                   (and parts
                        (mapconcat #'identity (nreverse parts) "\n\n")))
      (let ((trimmed (string-trim block)))
        (unless (string-empty-p trimmed)
          (push trimmed parts))))))

(defun szum-prompt-system (constitution &optional conventions)
  "Return the system prompt assembled from CONSTITUTION and CONVENTIONS.

Both are strings or lists of strings; CONVENTIONS follows CONSTITUTION as
further paragraphs.  Every block is separated by one blank line, and blank
blocks disappear.  Signal `user-error' when the result would be empty."
  (or (szum-prompt-join (list constitution conventions))
      (user-error "szum-prompt: empty system prompt")))

(defun szum-prompt-instructions-block (instructions)
  "Return INSTRUCTIONS wrapped as the canonical user-message preamble.

INSTRUCTIONS is trimmed; nil or blank input yields nil.  The result is the
one-line heading followed by the instructions, with no surrounding blank
lines.  This is the only place in the package set that spells the heading."
  (let ((trimmed (and (stringp instructions) (string-trim instructions))))
    (when (and trimmed (not (string-empty-p trimmed)))
      (format "Additional instructions from the user:\n%s" trimmed))))

(defun szum-prompt-user (instructions context body)
  "Return the user message for INSTRUCTIONS, CONTEXT and BODY.

INSTRUCTIONS is optional free-form user text (nil or blank means absent).
CONTEXT is a string or a list of strings; each non-blank one becomes its own
paragraph.  BODY is the payload, a non-blank string, and comes last.  Blocks
are separated by one blank line.  Signal `user-error' \"there is no text to
rewrite\" when BODY is nil or blank; a blank body means the user selected
nothing to act on, so that message is user-facing and carries no module
prefix."
  (unless (and (stringp body) (not (string-empty-p (string-trim body))))
    (user-error "there is no text to rewrite"))
  (szum-prompt-join
   (append (list (szum-prompt-instructions-block instructions))
           (szum-prompt--flatten context)
           (list body))))

(cl-defun szum-prompt-plan (&key constitution conventions instructions context body)
  "Return a prompt plan (:system SYSTEM :user USER) assembled from parts.

CONSTITUTION and CONVENTIONS feed `szum-prompt-system'; INSTRUCTIONS, CONTEXT
and BODY feed `szum-prompt-user'.  BODY is required; a missing or blank BODY
signals `user-error'.  The returned plist is fresh and owned by the caller."
  (list :system (szum-prompt-system constitution conventions)
        :user (szum-prompt-user instructions context body)))

(defun szum-prompt-read-instructions (&optional prompt)
  "Read optional additional instructions; return a trimmed string or nil.

PROMPT defaults to \"Additional instructions (RET for none): \".  Input that
is blank after trimming returns nil.  Non-empty input is recorded in
`szum-prompt-instructions-history' by `read-string'."
  (let ((text (read-string (or prompt "Additional instructions (RET for none): ")
                           nil 'szum-prompt-instructions-history)))
    (when (and text (not (string-empty-p (string-trim text))))
      (string-trim text))))

(provide 'szum-prompt)
;;; szum-prompt.el ends here
