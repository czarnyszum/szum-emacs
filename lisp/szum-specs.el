;;; szum-specs.el --- Scan szumSpec goals and szumDenial blocks  -*- lexical-binding: t; -*-

;; Author: czarnyszum
;; Version: 0.1.0
;; Package-Requires: ((emacs "27.1"))
;; Keywords: tools, convenience

;;; Commentary:

;; A solve request turns a pinned fragment into goals.  A goal is marked by a
;; physical line whose content, after removing its LF or CRLF terminator, is
;; exactly "szumSpec"; every line until the next such marker (or the end of the
;; fragment) belongs to that goal.  A line whose content is exactly
;; "szumDenial" inside a goal's extent marks the goal denied rather than
;; active.  A fragment with no goal marker is one whole-fragment goal.
;;
;; This file is a pure textual scanner: it never parses a language and never
;; reads a buffer.  Callers use the returned line ranges to validate replies
;; and build replacements.  Markers are matched whole-line at column 0, so an
;; indented token or marker text with trailing characters is ordinary text.

;;; Code:

(defconst szum-spec-marker "szumSpec"
  "Exact line content that starts a goal block in a marked fragment.")

(defconst szum-spec-denial-marker "szumDenial"
  "Exact line content that marks a goal block denied.")

(defun szum-spec-forbidden-line-p (line)
  "Return non-nil when LINE is exactly a goal or denial marker.
Leading or trailing whitespace, extra text, or different case makes LINE
ordinary text."
  (and (stringp line)
       (or (string= line szum-spec-marker)
           (string= line szum-spec-denial-marker))))

(defun szum-specs--lines (text)
  "Return the lines of TEXT with LF or CRLF terminators removed.
A final terminator starts no extra line.  Return nil for nil or empty TEXT."
  (when (and (stringp text) (> (length text) 0))
    (let ((position 0)
          (size (length text))
          (lines nil))
      (while (< position size)
        (let ((newline (string-match "\n" text position)))
          (if (null newline)
              (progn
                (push (substring text position) lines)
                (setq position size))
            (let* ((crlf (and (> newline position)
                              (eq (aref text (1- newline)) ?\r)))
                   (end (if crlf (1- newline) newline)))
              (push (substring text position end) lines)
              (setq position (1+ newline))))))
      (nreverse lines))))

(defun szum-specs--blank-line-p (line)
  "Return non-nil when LINE contains only spaces, tabs or carriage returns."
  (string-match-p "\\`[ \t\r]*\\'" line))

(defun szum-specs--denied-p (lines start end)
  "Return t when LINES from START through END contain a denial marker.
START and END are 0-based vector indices and both are included."
  (let ((index start)
        (denied nil))
    (while (and (<= index end) (not denied))
      (when (string= (aref lines index) szum-spec-denial-marker)
        (setq denied t))
      (setq index (1+ index)))
    denied))

(defun szum-specs--last-nonblank (lines start end)
  "Return the last non-blank 0-based index in LINES from START through END.
Return START when every line after START is blank."
  (let ((index end))
    (while (and (> index start)
                (szum-specs--blank-line-p (aref lines index)))
      (setq index (1- index)))
    index))

(defun szum-spec-blocks (text)
  "Return the goal blocks of TEXT in line order.

TEXT is split on LF or CRLF terminators; a marker line's content must be
exactly \"szumSpec\" at column 0.  Empty or nil TEXT has no blocks.

A non-empty TEXT with no \"szumSpec\" line is one `whole' goal spanning every
line, trailing blank lines included.  Otherwise each \"szumSpec\" line starts
a `spec' goal running to the line before the next \"szumSpec\" line or to the
end of TEXT; the preamble before the first marker is not a block.

Each block is a plist with these keys:

  :kind       `whole' or `spec'
  :line       the 1-based marker line, or nil for a whole goal
  :from-line  first line of the block (1 for whole, marker line for spec)
  :to-line    last line of the block's replacement text: the last non-blank
              line for spec, or the last line for whole
  :end-line   last line of the block extent: the line before the next marker,
              or the last line of TEXT; trailing blank lines are included
  :denied     t when any line in the block extent is exactly \"szumDenial\"

For a spec block, trailing blank separator lines are inside `:end-line' but
excluded from `:to-line', which is never before `:from-line'."
  (let ((lines (vconcat (szum-specs--lines text))))
    (when (> (length lines) 0)
      (let ((total (length lines))
            (markers nil)
            (index 0))
        (while (< index total)
          (when (string= (aref lines index) szum-spec-marker)
            (push index markers))
          (setq index (1+ index)))
        (if (null markers)
            (list (list :kind 'whole
                        :line nil
                        :from-line 1
                        :to-line total
                        :end-line total
                        :denied (szum-specs--denied-p lines 0 (1- total))))
          (let ((blocks nil))
            (setq markers (nreverse markers))
            (while markers
              (let* ((start (car markers))
                     (next (car (cdr markers)))
                     (last (if next (1- next) (1- total)))
                     (to (szum-specs--last-nonblank lines start last)))
                (push (list :kind 'spec
                            :line (1+ start)
                            :from-line (1+ start)
                            :to-line (1+ to)
                            :end-line (1+ last)
                            :denied (szum-specs--denied-p lines start last))
                      blocks))
              (setq markers (cdr markers)))
            (nreverse blocks)))))))

(defun szum-spec-active-blocks (text)
  "Return the blocks of TEXT whose `:denied' is nil, in line order."
  (let (active)
    (dolist (block (szum-spec-blocks text))
      (unless (plist-get block :denied)
        (push block active)))
    (nreverse active)))

(defun szum-spec-marked-p (text)
  "Return non-nil when TEXT contains a line whose content is exactly
\"szumSpec\"."
  (and (member szum-spec-marker (szum-specs--lines text)) t))

(provide 'szum-specs)
;;; szum-specs.el ends here
