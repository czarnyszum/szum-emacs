;;; szum-holes.el --- Locate code holes without parsing  -*- lexical-binding: t; -*-

;; Author: czarnyszum
;; Version: 0.1.0
;; Package-Requires: ((emacs "27.1"))
;; Keywords: tools, convenience
;; URL: https://github.com/czarnyszum/szum-emacs

;;; Commentary:

;; A hole is a place in the goal fragment that the model is expected to fill.
;; `refine' writes the language-independent marker `szumHole', so a hole it
;; leaves behind is found in every language; `fill' also recognizes the
;; placeholder each language already uses, mapped from the major mode by
;; `szum-hole-tokens'.  The spelling is a hard rename from `szum-hole', so
;; buffers that still contain the old spelling no longer match.
;;
;; The scan is purely textual.  It never parses the language, so it also finds
;; a token inside a comment or a string literal; a token only has to be a
;; whole word, which keeps `szumHoles' from matching `szumHole'.  The result
;; is a list of plists, not buffer edits: the caller decides what to do with
;; the holes it finds and reports their descriptions in the request.
;;
;; Supporting another language is one `szum-hole-tokens' entry; a language
;; variant (a tree-sitter mode, say) is its own entry because the major mode,
;; not the file type, is the key.

;;; Code:

(require 'cl-lib)

(defgroup szum-holes nil
  "Locate code holes to fill with a large language model."
  :group 'tools
  :prefix "szum-holes-")

(defconst szum-hole-marker "szumHole"
  "Language-independent marker for a hole.

`refine' writes it into the goal fragment so that a later `fill' can find the
hole in any language, without a syntax parser.  Unlike a language token it may
carry a description: a string literal on the same line after the marker is
that hole's task, as in `-- szumHole \"reverse the list\"'.")

(defcustom szum-hole-tokens
  '((haskell-mode "undefined")
    (haskell-ts-mode "undefined")
    (literate-haskell-mode "undefined")
    (rust-mode "todo!()" "unimplemented!()")
    (rustic-mode "todo!()" "unimplemented!()")
    (rust-ts-mode "todo!()" "unimplemented!()")
    (python-mode "NotImplementedError")
    (python-ts-mode "NotImplementedError")
    (ruby-mode "raise NotImplementedError")
    (ruby-ts-mode "raise NotImplementedError"))
  "Placeholder tokens that mark a hole, per major mode.

Each entry is (MAJOR-MODE . TOKENS), where TOKENS is a list of strings copied
verbatim from the language, such as Haskell's `undefined' or Rust's
`todo!()'.  `szum-hole-marker' is always offered on top of these tokens, so a
mode that is absent still gets the language-independent marker.  Adding a
language is one entry; the key is the exact major mode symbol, so a variant
mode needs an entry of its own."
  :type '(alist :key-type symbol
                :value-type (repeat string))
  :group 'szum-holes)

(defun szum-hole-tokens-for (&optional buffer)
  "Return the hole tokens of BUFFER, defaulting to the current buffer.

The result is the marker first, then the tokens `szum-hole-tokens' declares
for the buffer's major mode.  A nil mode or a mode with no entry yields just
the marker, so `fill' still finds holes `refine' wrote."
  (let* ((buffer (or buffer (current-buffer)))
         (mode (with-current-buffer buffer major-mode)))
    (cons szum-hole-marker (copy-sequence (cdr (assq mode szum-hole-tokens))))))

(defconst szum-hole--word-char "[[:alnum:]_]"
  "Regexp matching a character that counts as part of a word.

A hole token adjacent to such a character is a different word, so a match
must be bounded by non-word characters or by the edges of the text.")

(defun szum-hole--bounded-p (text begin end)
  "Return non-nil when TEXT BEGIN..END is bounded by non-word characters."
  (and (or (= begin 0)
           (not (string-match-p
                 szum-hole--word-char
                 (char-to-string (aref text (1- begin))))))
       (or (= end (length text))
           (not (string-match-p
                 szum-hole--word-char
                 (char-to-string (aref text end)))))))

(defun szum-hole--occurrences (text token)
  "Return the bounded occurrences of TOKEN in TEXT as (BEGIN . END) pairs.

BEGIN and END are 0-based text offsets, END exclusive.  A zero-length token is
ignored: it could match everywhere and would never be a hole."
  (let ((regexp (regexp-quote token))
        (length (length token))
        (start 0)
        (matches nil))
    (when (> length 0)
      (while (and (<= (+ start length) (length text))
                  (string-match regexp text start))
        (let ((begin (match-beginning 0))
              (end (match-end 0)))
          (when (szum-hole--bounded-p text begin end)
            (push (cons begin end) matches))
          (setq start end))))
    (nreverse matches)))

(defun szum-hole--line-end (text from)
  "Return the offset of the newline ending the line of TEXT that starts before FROM.

FROM is a position in TEXT; the end of the text bounds the result."
  (or (string-match "\n" text from)
      (length text)))

(defun szum-hole--string-literal (text from)
  "Return the text between the first string literal after FROM on its line.

The literal is a double-quoted string; a backslash keeps the character after
it from ending the string, so an escaped quote does not close it.  Return nil
when the line has no complete string literal.  Surrounding quotes are not
part of the result, and escape sequences are kept as written."
  (let* ((end (szum-hole--line-end text from))
         (begin (and (< from end) (string-match "\"" text from))))
    (when (and begin (< begin end))
      (let ((position (1+ begin))
            (close nil))
        (while (and (< position end) (not close))
          (let ((character (aref text position)))
            (cond
             ((eq character ?\\)
              (setq position (+ position 2)))
             ((eq character ?\")
              (setq close position))
             (t
              (setq position (1+ position))))))
        (and close (substring text (1+ begin) close))))))

(defun szum-hole--description (text token end)
  "Return the description attached to a match of TOKEN ending at END in TEXT.

Only `szum-hole-marker' carries a description: the first string literal after
it on the same line.  Return nil for any other token."
  (when (string= token szum-hole-marker)
    (szum-hole--string-literal text end)))

(defun szum-hole-scan (text tokens)
  "Return the holes of TEXT found with TOKENS, ordered by position.

TOKENS is a list of token strings, typically the value returned by
`szum-hole-tokens-for'.  A token matches where TEXT has that exact string and
the characters immediately around it are not word constituents ([[:alnum:]_])
or one of them is an edge of TEXT, so `szumHoles' does not match
`szumHole'.  A `szum-hole-marker' match also carries the first string literal
after it on the same line as its :description; a language token never does.

Each result is a plist:

  :token        the matched token string
  :begin       0-based offset of the first character of the match
  :end         offset just after the match (exclusive)
  :description the marker's task string, or nil

The list is sorted by :begin, shortest match first on a tie, and exact
duplicate matches are removed, so a token declared twice yields one hole."
  (let (holes)
    (dolist (token tokens)
      (dolist (occurrence (szum-hole--occurrences text (or token "")))
        (push (list :token token
                    :begin (car occurrence)
                    :end (cdr occurrence)
                    :description (szum-hole--description
                                  text token (cdr occurrence)))
              holes)))
    (delete-dups
     (sort holes
           (lambda (a b)
             (let ((a-begin (plist-get a :begin))
                   (b-begin (plist-get b :begin)))
               (if (= a-begin b-begin)
                   (< (plist-get a :end) (plist-get b :end))
                 (< a-begin b-begin))))))))

(defun szum-hole-lines (text tokens)
  "Return the 1-based line numbers of TEXT that hold a hole, sorted, distinct."
  (let (lines)
    (dolist (hole (szum-hole-scan text tokens) (sort (delete-dups lines) #'<))
      (push (1+ (cl-count ?\n text :end (plist-get hole :begin))) lines))))

(provide 'szum-holes)
;;; szum-holes.el ends here
