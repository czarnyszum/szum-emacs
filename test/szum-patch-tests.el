;;; szum-patch-tests.el --- Tests for szum-patch  -*- lexical-binding: t; -*-

;;; Commentary:

;; Regression tests for two defects fixed in the reply protocol of
;; `szum-patch'.  A final empty context line is written as one space in a hunk
;; body, and trimming it away shortens the matched pattern; and a begin hunk
;; on a fragment that starts mid-line must insert on its own line instead of
;; gluing its text onto the line before the fragment.
;;
;; Each test builds a real pinboard in a temporary workspace, renders it with
;; `szum-draft-build', applies a reply with `szum-patch-apply-reply' and checks
;; the resulting buffer text.  No HTTP transport is involved, so the suite
;; runs offline.

;;; Code:

(require 'ert)
(require 'szum-draft)
(require 'szum-patch)
(require 'szum-pinboard)

(defun szum-patch-tests--text (buffer)
  "Return the whole text of BUFFER."
  (with-current-buffer buffer
    (buffer-substring-no-properties (point-min) (point-max))))

(defun szum-patch-tests--cleanup (workspace buffers)
  "Kill BUFFERS, forget the pinboard cache and delete WORKSPACE."
  (dolist (buffer buffers)
    (when (buffer-live-p buffer)
      (with-current-buffer buffer
        (set-buffer-modified-p nil))
      (kill-buffer buffer)))
  (szum-pinboard-clear-cache)
  (ignore-errors (delete-directory workspace t)))

(defun szum-patch-tests--with-fixture (content position text function)
  "Call FUNCTION with BUFFER, BOARD, RENDER and PIN for a goal pin over CONTENT.

The pin covers TEXT at POSITION in CONTENT, or the whole CONTENT from position
1 when POSITION and TEXT are nil.  The file lives in a fresh temporary
workspace; its pinboard file, the visited buffer and the workspace are removed
afterwards."
  (let* ((workspace (file-name-as-directory
                     (make-temp-file "szum-patch-tests-" t)))
         (file (expand-file-name "fragment.txt" workspace))
         (buffer nil))
    (unwind-protect
        (progn
          (with-temp-file file
            (insert content))
          (setq buffer (find-file-noselect file))
          (let* ((board (with-current-buffer buffer
                          (szum-pinboard-current)))
                 (begin (with-current-buffer buffer
                          (or position (point-min))))
                 (end (with-current-buffer buffer
                        (if text
                            (+ begin (length text))
                          (point-max)))))
            (with-current-buffer buffer
              (szum-pinboard-add board 'goal (buffer-file-name) begin end))
            (funcall function buffer board (szum-draft-build board)
                     (car (last (szum-pinboard-pins board))))))
      (szum-patch-tests--cleanup workspace (list buffer)))))

;;; Tests

(ert-deftest szum-patch-tests-final-empty-context-line ()
  "A reply's final empty context line is part of the hunk, not trimmed away.

The fragment offers two runs that start with `a', so the reply without its
final one-space body line is ambiguous and must be refused without edits.  With
that line the pattern is unique and applies to the second run."
  (szum-patch-tests--with-fixture
   "a\nb\na\n\n" nil nil
   (lambda (buffer _board render pin)
     (let ((id (plist-get pin :id)))
       (should-error
        (szum-patch-apply-reply
         (format "@@ szum hunk %d\n a\n+extra\n" id) render)
        :type 'error)
       (should (equal (szum-patch-tests--text buffer) "a\nb\na\n\n"))
       (szum-patch-apply-reply
        (format "@@ szum hunk %d\n a\n+extra\n \n" id) render)
       (should (equal (szum-patch-tests--text buffer)
                      "a\nb\na\nextra\n\n"))))))

(ert-deftest szum-patch-tests-begin-hunk-on-mid-line-pin ()
  "A begin hunk inserts on its own line even when its fragment starts mid-line.

The text before the fragment keeps its own line, and a fragment that already
starts at the beginning of a line gains no blank line before the inserted
text."
  (szum-patch-tests--with-fixture
   "x = foo\n" 5 "foo"
   (lambda (buffer _board render pin)
     (szum-patch-apply-reply
      (format "@@ szum hunk %d begin\n+zero\n" (plist-get pin :id)) render)
     (should (equal (szum-patch-tests--text buffer) "x = \nzero\nfoo\n"))
     (should (equal (split-string (szum-patch-tests--text buffer) "\n")
                    '("x = " "zero" "foo" "")))))
  (szum-patch-tests--with-fixture
   "alpha\nbeta\n" nil nil
   (lambda (buffer _board render pin)
     (szum-patch-apply-reply
      (format "@@ szum hunk %d begin\n+zero\n" (plist-get pin :id)) render)
     (should (equal (szum-patch-tests--text buffer) "zero\nalpha\nbeta\n")))))

(provide 'szum-patch-tests)
;;; szum-patch-tests.el ends here
