;;; szum-patch-tests.el --- Tests for szum-patch  -*- lexical-binding: t; -*-

;;; Commentary:

;; Regression tests for the delta applier of `szum-patch'.  One table drives
;; one success per verb, the same edits as JSON with and without a fence, a
;; JSON blank line, a malformed JSON reply, the text fallback, the range and
;; conflict refusals, the reply checks, the gutter false positive and a
;; two-edit batch.
;;
;; Each case builds live pins in a temporary file, renders them with
;; `szum-draft-build', applies a reply with `szum-patch-apply-reply', and
;; checks the resulting buffer text.  No HTTP transport is involved, so the
;; suite runs offline.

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
  "Kill BUFFERS, reset the pins and delete WORKSPACE."
  (dolist (buffer buffers)
    (when (buffer-live-p buffer)
      (with-current-buffer buffer
        (set-buffer-modified-p nil))
      (kill-buffer buffer)))
  (szum-pinboard--reset)
  (ignore-errors (delete-directory workspace t)))

(defun szum-patch-tests--run-delta (content pins reply targets)
  "Apply delta REPLY to a temporary file holding CONTENT.
PINS is a list of (KIND BEG END); nil BEG and END pin the whole file.  Return
(ERROR . BUFFER-TEXT), ERROR being the error string or nil."
  (let* ((workspace (file-name-as-directory
                     (make-temp-file "szum-patch-tests-" t)))
         (file (expand-file-name "delta.txt" workspace))
         (buffer nil)
         (result nil))
    (unwind-protect
        (progn
          (with-temp-file file
            (insert content))
          (setq buffer (find-file-noselect file))
          (with-current-buffer buffer
            (dolist (spec pins)
              (szum-pinboard-add (nth 0 spec)
                                 (or (nth 1 spec) (point-min))
                                 (or (nth 2 spec) (point-max))))
            (let ((render (szum-draft-build)))
              (setq result
                    (condition-case err
                        (progn
                          (szum-patch-apply-reply reply render targets)
                          (cons nil (buffer-substring-no-properties
                                     (point-min) (point-max))))
                      (error
                       (cons (error-message-string err)
                             (buffer-substring-no-properties
                              (point-min) (point-max))))))))
          result)
      (szum-patch-tests--cleanup workspace (list buffer)))))

(defconst szum-patch-tests--delta-cases
  '((replace-single
     "1\n2\n3\n4\n" ((goal nil nil))
     "@@ szum pin 1 replace 2\nTWO\n@@ szum end\n" (1) nil
     "1\nTWO\n3\n4\n")
    (json-replace
     "1\n2\n3\n4\n" ((goal nil nil))
     "{\"edits\":[{\"pin\":1,\"verb\":\"replace\",\"from\":2,\"lines\":[\"TWO\"]}]}\n"
     (1) nil
     "1\nTWO\n3\n4\n")
    (json-fenced
     "1\n2\n3\n4\n" ((goal nil nil))
     "```json\n{\"edits\":[{\"pin\":1,\"verb\":\"replace\",\"from\":2,\"lines\":[\"TWO\"]}]}\n```\n"
     (1) nil
     "1\nTWO\n3\n4\n")
    (json-fenced-trailing-prose
     "1\n2\n3\n4\n" ((goal nil nil))
     "```json\n{\"edits\":[{\"pin\":1,\"verb\":\"replace\",\"from\":2,\"lines\":[\"TWO\"]}]}\n```\nThanks!\n"
     (1) nil
     "1\nTWO\n3\n4\n")
    (json-empty-string-line
     "1\n2\n3\n4\n" ((goal nil nil))
     "{\"edits\":[{\"pin\":1,\"verb\":\"replace\",\"from\":2,\"lines\":[\"A\",\"\",\"B\"]}]}\n"
     (1) nil
     "1\nA\n\nB\n3\n4\n")
    (json-malformed
     "1\n2\n3\n4\n" ((goal nil nil))
     "{\"edits\":[{\"pin\":1,\"verb\":\"replace\",\"from\":2,\"lines\":[\"TWO\"]}"
     (1) "reply is JSON but does not parse"
     "1\n2\n3\n4\n")
    (text-fallback
     "1\n2\n3\n4\n" ((goal nil nil))
     "@@ szum pin 1 replace 2\nTWO\n@@ szum end\n" (1) nil
     "1\nTWO\n3\n4\n")
    (insert-before
     "1\n2\n3\n4\n" ((goal nil nil))
     "@@ szum pin 1 insert 0\nZERO\n@@ szum end\n" (1) nil
     "ZERO\n1\n2\n3\n4\n")
    (insert-after
     "1\n2\n3\n4\n" ((goal nil nil))
     "@@ szum pin 1 insert 2\nMID\n@@ szum end\n" (1) nil
     "1\n2\nMID\n3\n4\n")
    (insert-append
     "1\n2\n3\n4\n" ((goal nil nil))
     "@@ szum pin 1 insert 4\nFIVE\n@@ szum end\n" (1) nil
     "1\n2\n3\n4\nFIVE\n")
    (delete-range
     "1\n2\n3\n4\n" ((goal nil nil))
     "@@ szum pin 1 delete 2-3\n@@ szum end\n" (1) nil
     "1\n4\n")
    (range-bounds
     "1\n2\n3\n4\n" ((goal nil nil))
     "@@ szum pin 1 replace 3-5\nX\n@@ szum end\n" (1)
     "addresses line 3-5 of pin 1 (goal).*has 4 lines"
     "1\n2\n3\n4\n")
    (overlap
     "1\n2\n3\n4\n" ((goal nil nil))
     "@@ szum pin 1 replace 2-3\nX\nY\n@@ szum pin 1 delete 3\n@@ szum end\n" (1)
     "overlaps the edit at reply line 1 for pin 1"
     "1\n2\n3\n4\n")
    (context-pin
     "CONTEXT\nGOAL\n" ((context 1 8) (goal 9 13))
     "@@ szum pin 1 replace 1\nX\n@@ szum end\n" (2)
     "edits pin 1 (context), which is context and read-only"
     "CONTEXT\nGOAL\n")
    (missing-end
     "1\n2\n3\n4\n" ((goal nil nil))
     "@@ szum pin 1 replace 2\nX\n" (1)
     "does not end with the line"
     "1\n2\n3\n4\n")
    (gutter-echo
     "1\n2\n3\n4\n" ((goal nil nil))
     "@@ szum pin 1 replace 2-3\n2|X\n3|Y\n@@ szum end\n" (1)
     "repeats the draft.s line numbers"
     "1\n2\n3\n4\n")
    (table-false-positive
     "1\n2\n3\n4\n" ((goal nil nil))
     "@@ szum pin 1 replace 2-3\n| a | b |\n| c | d |\n@@ szum end\n" (1) nil
     "1\n| a | b |\n| c | d |\n4\n")
    (batch-longer-earlier
     "1\n2\n3\n4\n5\n" ((goal nil nil))
     "@@ szum pin 1 replace 2-3\ntwo-a\ntwo-b\ntwo-c\n@@ szum pin 1 replace 4\nfour\n@@ szum end\n" (1) nil
     "1\ntwo-a\ntwo-b\ntwo-c\nfour\n5\n")
    (bare-fallback
     "1\n2\n3\n4\n" ((goal nil nil))
     "@@ szum 1 replace 2\nTWO\n@@ szum end\n" (1) nil
     "1\nTWO\n3\n4\n")
    (replace-last-no-terminator
     "1\n2\n3" ((goal nil nil))
     "@@ szum pin 1 replace 3\nTHREE\n@@ szum end\n" (1) nil
     "1\n2\nTHREE")
    (delete-last
     "1\n2\n3\n" ((goal nil nil))
     "@@ szum pin 1 delete 3\n@@ szum end\n" (1) nil
     "1\n2\n")))

(ert-deftest szum-patch-tests-delta-applier-table ()
  "The delta applier: one success per verb, bounds, conflicts, parse, batch."
  (dolist (case szum-patch-tests--delta-cases)
    (let* ((name (nth 0 case))
           (content (nth 1 case))
           (pins (nth 2 case))
           (reply (nth 3 case))
           (targets (nth 4 case))
           (error-regexp (nth 5 case))
           (expected (nth 6 case))
           (result (szum-patch-tests--run-delta content pins reply targets))
           (error (car result))
           (text (cdr result)))
      (if error-regexp
          (progn
            (should (stringp error))
            (should (string-match-p error-regexp (or error "")))
            (should (equal text content)))
        (should-not error)
        (should (equal text expected))))))

(provide 'szum-patch-tests)
;;; szum-patch-tests.el ends here
