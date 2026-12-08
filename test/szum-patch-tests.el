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

(defun szum-patch-tests--with-pins (files function)
  "Call FUNCTION with BUFFERS, BOARD, RENDER and PINS for a temporary workspace.

FILES is a list of (NAME CONTENT REGIONS).  NAME is written with CONTENT in
the workspace; each (BEG END) in REGIONS becomes a goal pin of that buffer,
and nil REGIONS pins the whole file.  FUNCTION receives the visited buffers in
FILES order, the pinboard, the render built from it and the pins in insertion
order.  The buffers, the pinboard cache and the workspace are removed
afterwards."
  (let* ((workspace (file-name-as-directory
                     (make-temp-file "szum-patch-tests-" t)))
         (buffers nil)
         (board nil))
    (unwind-protect
        (progn
          (dolist (spec files)
            (let* ((file (expand-file-name (nth 0 spec) workspace))
                   (regions (nth 2 spec)))
              (with-temp-file file
                (insert (nth 1 spec)))
              (let ((buffer (find-file-noselect file)))
                (push buffer buffers)
                (with-current-buffer buffer
                  (setq board (or board (szum-pinboard-current)))
                  (dolist (region (or regions
                                      (list (list (point-min) (point-max)))))
                    (szum-pinboard-add board 'goal (buffer-file-name)
                                       (nth 0 region) (nth 1 region)))))))
          (setq buffers (nreverse buffers))
          (funcall function buffers board (szum-draft-build board)
                   (szum-pinboard-pins board)))
      (szum-patch-tests--cleanup workspace buffers))))

(ert-deftest szum-patch-tests-target-set-restricts-goals ()
  "A reply may edit only the goals the request names.

With two goal pins and TARGETS naming one, a reply that edits both goals is a
protocol violation and refuses the whole reply, leaving both buffers unchanged;
a reply that edits only the named goal applies."
  (szum-patch-tests--with-pins
   '(("first.txt" "alpha\n" nil)
     ("second.txt" "beta\n" nil))
   (lambda (buffers _board render pins)
     (let* ((first (nth 0 buffers))
            (second (nth 1 buffers))
            (first-id (plist-get (nth 0 pins) :id))
            (second-id (plist-get (nth 1 pins) :id)))
       (should-error
        (szum-patch-apply-reply
         (format (concat "@@ szum hunk %d\n-alpha\n+ALPHA\n"
                         "@@ szum hunk %d\n-beta\n+BETA\n")
                 first-id second-id)
         render (list first-id))
        :type 'error)
       (should (equal (szum-patch-tests--text first) "alpha\n"))
       (should (equal (szum-patch-tests--text second) "beta\n"))
       (should-not (buffer-modified-p first))
       (should-not (buffer-modified-p second))
       (szum-patch-apply-reply
        (format "@@ szum hunk %d\n-alpha\n+ALPHA\n" first-id)
        render (list first-id))
       (should (equal (szum-patch-tests--text first) "ALPHA\n"))
       (should (equal (szum-patch-tests--text second) "beta\n"))))))

(ert-deftest szum-patch-tests-adjacent-pin-insertions-refused ()
  "Equal-position insertions from two goals refuse the whole reply.

An end hunk on a goal ends exactly where the next goal begins, so a begin hunk
on that next goal inserts at the same position.  The order of the two
insertions would depend on hunk numbers and one goal's re-read span would
absorb the other goal's text, so the reply is refused before any edit."
  (szum-patch-tests--with-pins
   '(("adjacent.txt" "alpha\nbeta\n" ((1 7) (7 12))))
   (lambda (buffers _board render pins)
     (let ((buffer (car buffers))
           (first-id (plist-get (nth 0 pins) :id))
           (second-id (plist-get (nth 1 pins) :id)))
       (should-error
        (szum-patch-apply-reply
         (format (concat "@@ szum hunk %d end\n+tail\n"
                         "@@ szum hunk %d begin\n+head\n")
                 first-id second-id)
         render)
        :type 'error)
       (should (equal (szum-patch-tests--text buffer) "alpha\nbeta\n"))
       (should-not (buffer-modified-p buffer))))))

(ert-deftest szum-patch-tests-trailing-space-pin-resolved ()
  "A goal stored with a trailing space the buffer no longer has still applies.

The trailing whitespace is not code, so the applier adopts the buffer's span
and text at the remembered position, and the pin's :text is refreshed to what
the buffer holds."
  (szum-patch-tests--with-fixture
   "alpha\nbeta \n" 1 "alpha\nbeta "
   (lambda (buffer board render pin)
     ;; The user saved the line without its trailing space after pinning.
     (with-current-buffer buffer
       (goto-char 11)
       (delete-char 1))
     (szum-patch-apply-reply
      (format "@@ szum hunk %d\n-beta\n+gamma\n" (plist-get pin :id)) render)
     (should (equal (szum-patch-tests--text buffer) "alpha\ngamma\n"))
     (let ((saved (szum-pinboard-find board (plist-get pin :id))))
       (should (equal (plist-get saved :pos) 1))
       (should (equal (plist-get saved :text) "alpha\ngamma"))))))

(ert-deftest szum-patch-tests-drifted-pin-reanchored ()
  "A goal whose text moved down because a line was inserted above still applies.

The resolver finds the text again near the remembered position, the hunks are
matched against the buffer's span, and the pin is refreshed to its new :pos
and text."
  (szum-patch-tests--with-fixture
   "alpha\nbeta\n" nil nil
   (lambda (buffer board render pin)
     (with-current-buffer buffer
       (goto-char (point-min))
       (insert "prefix line\n"))
     (szum-patch-apply-reply
      (format "@@ szum hunk %d\n-beta\n+gamma\n" (plist-get pin :id)) render)
     (should (equal (szum-patch-tests--text buffer)
                    "prefix line\nalpha\ngamma\n"))
     (let ((saved (szum-pinboard-find board (plist-get pin :id))))
       (should (equal (plist-get saved :pos) 13))
       (should (equal (plist-get saved :text) "alpha\ngamma\n"))))))

(ert-deftest szum-patch-tests-changed-goal-body-still-stale ()
  "A goal whose body really changed is refused as stale, not re-anchored.

The pinned hole marker is gone and the difference is not trailing whitespace,
so the reply is refused: the buffer keeps the user's text and the pin keeps its
remembered position and text."
  (szum-patch-tests--with-fixture
   "f = szum-hole\n" nil nil
   (lambda (buffer board render pin)
     (with-current-buffer buffer
       (goto-char (point-min))
       (search-forward "szum-hole")
       (replace-match "undefined")
       (set-buffer-modified-p nil))
     (should-error
      (szum-patch-apply-reply
       (format "@@ szum hunk %d\n-f = szum-hole\n+f = 0\n"
               (plist-get pin :id))
       render)
      :type 'error)
     (should (equal (szum-patch-tests--text buffer) "f = undefined\n"))
     (should-not (buffer-modified-p buffer))
     (let ((saved (szum-pinboard-find board (plist-get pin :id))))
       (should (equal (plist-get saved :pos) 1))
       (should (equal (plist-get saved :text) "f = szum-hole\n"))))))

(provide 'szum-patch-tests)
;;; szum-patch-tests.el ends here
