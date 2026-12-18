;;; szum-patch-solve-tests.el --- Tests for the solve protocol in szum-patch  -*- lexical-binding: t; -*-

;;; Commentary:

;; Offline tests for the solve path of `szum-patch-apply-reply'.  They cover
;; JSON parsing (duplicate keys, prose and fence tolerance), schema validation,
;; target matching/completeness, whole-line pin boundaries, render kinds,
;; copied gutters, code/decompose ordering, atomic code, decompose and deny
;; edits, goal-to-context conversion, reporting and the unchanged refusal paths.
;; Pins are created in temporary files and renders come from `szum-draft-build';
;; no transport is involved.

;;; Code:

(require 'ert)
(require 'json)
(require 'seq)
(require 'subr-x)
(require 'szum-draft)
(require 'szum-patch)
(require 'szum-pinboard)
(require 'szum-specs)

;;; Fixtures and helpers

(defvar szum-patch-solve-tests--workspace nil
  "Temporary workspace directory of the test in progress, with a trailing slash.")

(defun szum-patch-solve-tests--cleanup (workspace)
  "Remove the buffers, pins and files a test created in WORKSPACE."
  (szum-pinboard--reset)
  (let ((draft (get-buffer "*szum draft*")))
    (when draft
      (with-current-buffer draft
        (set-buffer-modified-p nil))
      (kill-buffer draft)))
  (dolist (buffer (buffer-list))
    (let ((file (buffer-file-name buffer)))
      (when (and file (string-prefix-p workspace file))
        (with-current-buffer buffer
          (setq buffer-read-only nil)
          (set-buffer-modified-p nil))
        (kill-buffer buffer))))
  (when (file-directory-p workspace)
    (delete-directory workspace t)))

(defmacro szum-patch-solve-tests--with-workspace (files &rest body)
  "Run BODY in a temporary workspace holding FILES.
FILES is a list of (NAME . CONTENT) pairs."
  (declare (indent 1))
  `(let ((szum-patch-solve-tests--workspace
          (file-name-as-directory (make-temp-file "szum-patch-solve-" t))))
     (unwind-protect
         (progn
           (dolist (file ,files)
             (with-temp-file
                 (expand-file-name (car file)
                                   szum-patch-solve-tests--workspace)
               (insert (cdr file))))
           ,@body)
       (szum-patch-solve-tests--cleanup
        szum-patch-solve-tests--workspace))))

(defun szum-patch-solve-tests--open (name &optional raw)
  "Visit workspace file NAME and return its buffer.
With RAW non-nil, read the file without decoding CRLF terminators."
  (let ((file (expand-file-name name szum-patch-solve-tests--workspace)))
    (if raw
        (let ((coding-system-for-read 'no-conversion))
          (find-file-noselect file))
      (find-file-noselect file))))

(defun szum-patch-solve-tests--pin-whole (buffer)
  "Pin the whole of BUFFER as a goal and return the pin."
  (with-current-buffer buffer
    (szum-pinboard-add 'goal (point-min) (point-max))))

(defun szum-patch-solve-tests--text (buffer)
  "Return the whole text of BUFFER."
  (with-current-buffer buffer
    (buffer-substring-no-properties (point-min) (point-max))))

(defun szum-patch-solve-tests--targets (render ids)
  "Return solve targets for RENDER over goal pin IDS.
Behaves like the instrument: ascending pin id, active blocks in line order,
whole pin only when no `szumSpec' marker is present."
  (let ((number 0)
        (result nil))
    (dolist (id (sort (copy-sequence ids) #'<))
      (let* ((fragment (seq-find (lambda (fragment)
                                   (equal (plist-get fragment :pin) id))
                                 (szum-draft-render-fragments render)))
             (text (or (plist-get fragment :text) "")))
        (if (szum-spec-marked-p text)
            (dolist (block (szum-spec-active-blocks text))
              (setq number (1+ number))
              (push (list :number number
                          :pin id
                          :line (plist-get block :line)
                          :kind 'spec)
                    result))
          (when (szum-spec-active-blocks text)
            (setq number (1+ number))
            (push (list :number number :pin id :line nil :kind 'whole)
                  result)))))
    (nreverse result)))

(defun szum-patch-solve-tests--code (goal lines)
  "Return a code result object for GOAL and LINES."
  (list (cons 'goal goal)
        (cons 'action "code")
        (cons 'lines (vconcat lines))))

(defun szum-patch-solve-tests--decompose (goal specs)
  "Return a decompose result object for GOAL and SPECS."
  (list (cons 'goal goal)
        (cons 'action "decompose")
        (cons 'specs (vconcat (mapcar #'vconcat specs)))))

(defun szum-patch-solve-tests--deny (goal reason &optional fix)
  "Return a deny result object for GOAL, REASON and optional FIX."
  (append (list (cons 'goal goal)
                (cons 'action "deny")
                (cons 'reason reason))
          (when fix (list (cons 'fix fix)))))

(defun szum-patch-solve-tests--reply (&rest results)
  "Encode RESULTS as a solve reply object."
  (json-encode (list (cons 'results results))))

(defmacro szum-patch-solve-tests--with-pin (text &rest body)
  "Run BODY with BUFFER, PIN, RENDER and TARGETS for a whole-file goal TEXT."
  (declare (indent 1))
  `(szum-patch-solve-tests--with-workspace (list (cons "main.txt" ,text))
     (let* ((buffer (szum-patch-solve-tests--open "main.txt"))
            (pin (szum-patch-solve-tests--pin-whole buffer))
            (render (szum-draft-build))
            (targets (szum-patch-solve-tests--targets
                      render (list (szum-pin-id pin)))))
       (ignore buffer pin render targets)
       ,@body)))

(defun szum-patch-solve-tests--error (reply render targets)
  "Apply solve REPLY and return the error message, or nil on success."
  (condition-case err
      (progn
        (szum-patch-apply-reply reply render targets 'solve)
        nil)
    (error (error-message-string err))))

(defun szum-patch-solve-tests--refused (reply render targets buffer regexp)
  "Assert solve REPLY fails with message matching REGEXP and edits nothing."
  (let ((before (szum-patch-solve-tests--text buffer))
        (error (szum-patch-solve-tests--error reply render targets)))
    (should (stringp error))
    (should (string-match-p regexp error))
    (should (equal (szum-patch-solve-tests--text buffer) before))))

;;; Code replacement and conversion

(ert-deftest szum-patch-solve-tests-code-replaces-whole-pin ()
  "A whole-pin code result replaces all lines and converts the pin to context."
  (szum-patch-solve-tests--with-pin "goal body\n"
    (let ((report (szum-patch-apply-reply
                   (szum-patch-solve-tests--reply
                    (szum-patch-solve-tests--code
                     1 '("(defun f () 1)" "(defun g () 2)")))
                   render targets 'solve)))
      (should (equal report "solved 1"))
      (should (equal (szum-patch-solve-tests--text buffer)
                     "(defun f () 1)\n(defun g () 2)\n"))
      (should (eq (szum-pin-kind pin) 'context))
      (should (equal (szum-pin-text pin)
                     "(defun f () 1)\n(defun g () 2)\n")))))

(ert-deftest szum-patch-solve-tests-code-preserves-no-final-terminator ()
  "A whole-pin code result preserves a missing final newline."
  (szum-patch-solve-tests--with-pin "goal body"
    (should (equal (szum-patch-apply-reply
                    (szum-patch-solve-tests--reply
                     (szum-patch-solve-tests--code 1 '("a" "b")))
                    render targets 'solve)
                   "solved 1"))
    (should (equal (szum-patch-solve-tests--text buffer) "a\nb"))
    (should (eq (szum-pin-kind pin) 'context))))

(ert-deftest szum-patch-solve-tests-marked-edits-keep-no-final-terminator ()
  "Marked code and decompose edits preserve a missing final newline."
  (szum-patch-solve-tests--with-pin "szumSpec\nold body"
    (should (equal (szum-patch-apply-reply
                    (szum-patch-solve-tests--reply
                     (szum-patch-solve-tests--code 1 '("new")))
                    render targets 'solve)
                   "solved 1"))
    (should (equal (szum-patch-solve-tests--text buffer) "new"))
    (should (eq (szum-pin-kind pin) 'context)))
  (szum-patch-solve-tests--with-pin "szumSpec\nold body"
    (should (equal (szum-patch-apply-reply
                    (szum-patch-solve-tests--reply
                     (szum-patch-solve-tests--decompose
                      1 '(("first child") ("second child"))))
                    render targets 'solve)
                   "decomposed 1 into 2 subgoals"))
    (should (equal (szum-patch-solve-tests--text buffer)
                   "szumSpec\nfirst child\n\nszumSpec\nsecond child"))
    (should (eq (szum-pin-kind pin) 'goal))))

(ert-deftest szum-patch-solve-tests-trailing-empty-line-at-unterminated-eof ()
  "Document the line-model limit for a trailing empty result line at EOF.
With no final terminator in the target, a trailing empty string cannot be a
separate line: `mapconcat' leaves a terminator after the previous line, which
the repo line tables read as one terminated line rather than two lines.  The
policy is to keep that behavior; a terminated target preserves the blank
line."
  (szum-patch-solve-tests--with-pin "goal body"
    (should (equal (szum-patch-apply-reply
                    (szum-patch-solve-tests--reply
                     (szum-patch-solve-tests--code 1 '("a" "")))
                    render targets 'solve)
                   "solved 1"))
    (should (equal (szum-patch-solve-tests--text buffer) "a\n")))
  (szum-patch-solve-tests--with-pin "goal body\n"
    (should (equal (szum-patch-apply-reply
                    (szum-patch-solve-tests--reply
                     (szum-patch-solve-tests--code 1 '("a" "")))
                    render targets 'solve)
                   "solved 1"))
    (should (equal (szum-patch-solve-tests--text buffer) "a\n\n")))
  (szum-patch-solve-tests--with-pin "goal body"
    (should (equal (szum-patch-apply-reply
                    (szum-patch-solve-tests--reply
                     (szum-patch-solve-tests--decompose
                      1 '(("one") ("two" ""))))
                    render targets 'solve)
                   "decomposed 1 into 2 subgoals"))
    (should (equal (szum-patch-solve-tests--text buffer)
                   "szumSpec\none\n\nszumSpec\ntwo\n"))))

(ert-deftest szum-patch-solve-tests-code-and-deny-preserve-crlf ()
  "Code and deny edits keep CRLF terminators present in the snapshot."
  (szum-patch-solve-tests--with-workspace '(("main.txt" . "goal body\r\n"))
    (let* ((buffer (szum-patch-solve-tests--open "main.txt" t))
           (pin (szum-patch-solve-tests--pin-whole buffer))
           (render (szum-draft-build))
           (targets (szum-patch-solve-tests--targets
                     render (list (szum-pin-id pin)))))
      (should (equal (szum-patch-apply-reply
                      (szum-patch-solve-tests--reply
                       (szum-patch-solve-tests--code 1 '("a" "b")))
                      render targets 'solve)
                     "solved 1"))
      (should (equal (szum-patch-solve-tests--text buffer)
                     "a\r\nb\r\n"))
      (should (eq (szum-pin-kind pin) 'context))))
  (szum-patch-solve-tests--with-workspace '(("main.txt" . "goal body\r\n"))
    (let* ((buffer (szum-patch-solve-tests--open "main.txt" t))
           (pin (szum-patch-solve-tests--pin-whole buffer))
           (render (szum-draft-build))
           (targets (szum-patch-solve-tests--targets
                     render (list (szum-pin-id pin)))))
      (should (equal (szum-patch-apply-reply
                      (szum-patch-solve-tests--reply
                       (szum-patch-solve-tests--deny 1 "why" "do it"))
                      render targets 'solve)
                     "denied 1"))
      (should (equal (szum-patch-solve-tests--text buffer)
                     "goal body\r\n\r\nszumDenial\r\nwhy\r\nFix: do it\r\n"))
      (should (eq (szum-pin-kind pin) 'context)))))

(ert-deftest szum-patch-solve-tests-marked-code-keeps-preamble-and-denied-block ()
  "A marked code edit keeps preamble, separators and an untouched denied block."
  (szum-patch-solve-tests--with-pin
      "(ns demo)\nszumSpec\nold goal\n\nszumSpec\nkeep this\nszumDenial\nbecause\n"
    (should (equal (szum-patch-apply-reply
                    (szum-patch-solve-tests--reply
                     (szum-patch-solve-tests--code 1 '("(defun f () 1)")))
                    render targets 'solve)
                   "solved 1"))
    (should (equal (szum-patch-solve-tests--text buffer)
                   (concat "(ns demo)\n"
                           "(defun f () 1)\n"
                           "\n"
                           "szumSpec\nkeep this\nszumDenial\nbecause\n")))
    ;; The remaining marker belongs to the denied block, so no active goal is
    ;; left and the pin becomes context.
    (should (eq (szum-pin-kind pin) 'context))))

(ert-deftest szum-patch-solve-tests-marked-code-preserves-trailing-blank ()
  "A marked code edit leaves trailing blank separators outside its range."
  (szum-patch-solve-tests--with-pin "pre\nszumSpec\nold body\n\n"
    (should (equal (szum-patch-apply-reply
                    (szum-patch-solve-tests--reply
                     (szum-patch-solve-tests--code 1 '("new")))
                    render targets 'solve)
                   "solved 1"))
    (should (equal (szum-patch-solve-tests--text buffer)
                   "pre\nnew\n\n"))
    (should (eq (szum-pin-kind pin) 'context))))

;;; Decompose

(ert-deftest szum-patch-solve-tests-decompose-renders-multiline-specs ()
  "Decompose writes headers itself, keeps multiline bodies and stays a goal."
  (szum-patch-solve-tests--with-pin "preamble\nszumSpec\nold body\n\n"
    (let ((specs '(("(define (helper x)" "  (+ x 1))")
                   ("first line" "" "third line"))))
      (should (equal (szum-patch-apply-reply
                      (szum-patch-solve-tests--reply
                       (szum-patch-solve-tests--decompose 1 specs))
                      render targets 'solve)
                     "decomposed 1 into 2 subgoals"))
      (should (equal (szum-patch-solve-tests--text buffer)
                     (concat "preamble\n"
                             "szumSpec\n"
                             "(define (helper x)\n"
                             "  (+ x 1))\n"
                             "\n"
                             "szumSpec\n"
                             "first line\n"
                             "\n"
                             "third line\n"
                             "\n")))
      (should (eq (szum-pin-kind pin) 'goal))
      (let ((blocks (szum-spec-active-blocks
                     (szum-patch-solve-tests--text buffer))))
        (should (equal (mapcar (lambda (block) (plist-get block :line))
                               blocks)
                       '(2 6)))
        (should (equal (mapcar (lambda (block) (plist-get block :to-line))
                               blocks)
                       '(4 9)))))))

(ert-deftest szum-patch-solve-tests-decompose-whole-pin-accepts-five-specs ()
  "A whole-pin decompose accepts the maximum of five child specs."
  (szum-patch-solve-tests--with-pin "goal body\n"
    (let* ((specs '(("one") ("two") ("three") ("four") ("five")))
           (report (szum-patch-apply-reply
                    (szum-patch-solve-tests--reply
                     (szum-patch-solve-tests--decompose 1 specs))
                    render targets 'solve)))
      (should (equal report "decomposed 1 into 5 subgoals"))
      (should (equal (szum-patch-solve-tests--text buffer)
                     (concat "szumSpec\none\n\n"
                             "szumSpec\ntwo\n\n"
                             "szumSpec\nthree\n\n"
                             "szumSpec\nfour\n\n"
                             "szumSpec\nfive\n")))
      (should (eq (szum-pin-kind pin) 'goal))
      (should (= 5 (length (szum-spec-active-blocks
                            (szum-patch-solve-tests--text buffer))))))))

;;; Deny

(ert-deftest szum-patch-solve-tests-deny-appends-exact-block-and-converts ()
  "Deny preserves the text, appends the block and converts a whole pin."
  (szum-patch-solve-tests--with-pin "goal body\n"
    (should (equal (szum-patch-apply-reply
                    (szum-patch-solve-tests--reply
                     (szum-patch-solve-tests--deny 1 "missing API" "add it"))
                    render targets 'solve)
                   "denied 1"))
    (should (equal (szum-patch-solve-tests--text buffer)
                   "goal body\n\nszumDenial\nmissing API\nFix: add it\n"))
    (should (eq (szum-pin-kind pin) 'context))
    (let ((block (car (szum-spec-blocks
                       (szum-patch-solve-tests--text buffer)))))
      (should (eq (plist-get block :kind) 'whole))
      (should (plist-get block :denied)))))

(ert-deftest szum-patch-solve-tests-deny-without-fix-and-no-final-newline ()
  "Deny without a fix preserves a missing final newline too."
  (szum-patch-solve-tests--with-pin "goal body"
    (should (equal (szum-patch-apply-reply
                    (szum-patch-solve-tests--reply
                     (szum-patch-solve-tests--deny 1 "why"))
                    render targets 'solve)
                   "denied 1"))
    (should (equal (szum-patch-solve-tests--text buffer)
                   "goal body\n\nszumDenial\nwhy"))
    (should (eq (szum-pin-kind pin) 'context))))

(ert-deftest szum-patch-solve-tests-marked-deny-inserts-before-trailing-blanks ()
  "A marked deny goes before trailing blank separators and keeps other goals."
  (szum-patch-solve-tests--with-pin
      "pre\nszumSpec\nbody a\n\n\nszumSpec\nbody b\n"
    (should (equal (szum-patch-apply-reply
                    (szum-patch-solve-tests--reply
                     (szum-patch-solve-tests--deny 1 "why")
                     (szum-patch-solve-tests--decompose 2 '(("c1") ("c2"))))
                    render targets 'solve)
                   "decomposed 1 into 2 subgoals, denied 1"))
    (should (equal (szum-patch-solve-tests--text buffer)
                   (concat "pre\n"
                           "szumSpec\n"
                           "body a\n"
                           "\n"
                           "szumDenial\n"
                           "why\n"
                           "\n"
                           "\n"
                           "szumSpec\n"
                           "c1\n"
                           "\n"
                           "szumSpec\n"
                           "c2\n")))
    ;; The denied block and the two active child blocks leave active goals.
    (should (eq (szum-pin-kind pin) 'goal))
    (should (equal (mapcar (lambda (block) (plist-get block :line))
                           (szum-spec-active-blocks
                            (szum-patch-solve-tests--text buffer)))
                   '(9 12)))))

;;; Mixed outcomes, buffers and ordering

(ert-deftest szum-patch-solve-tests-mixed-outcomes-in-one-pin ()
  "Code, decompose and deny combine in one pin with a mixed report."
  (szum-patch-solve-tests--with-pin
      "preamble\nszumSpec\ncode goal\n\nszumSpec\nbig goal\n\nszumSpec\nblocked goal\n"
    (should (equal (szum-patch-apply-reply
                    (szum-patch-solve-tests--reply
                     (szum-patch-solve-tests--deny 3 "contradiction")
                     (szum-patch-solve-tests--decompose 2 '(("part one") ("part two")))
                     (szum-patch-solve-tests--code 1 '("(defun c () 1)")))
                    render targets 'solve)
                   "solved 1, decomposed 1 into 2 subgoals, denied 1"))
    (should (equal (szum-patch-solve-tests--text buffer)
                   (concat "preamble\n"
                           "(defun c () 1)\n"
                           "\n"
                           "szumSpec\npart one\n"
                           "\n"
                           "szumSpec\npart two\n"
                           "\n"
                           "szumSpec\nblocked goal\n"
                           "\n"
                           "szumDenial\ncontradiction\n")))
    (should (eq (szum-pin-kind pin) 'goal))
    (should (equal (mapcar (lambda (block) (plist-get block :line))
                           (szum-spec-active-blocks
                            (szum-patch-solve-tests--text buffer)))
                   '(4 7)))))

(ert-deftest szum-patch-solve-tests-mixed-pins-and-buffers ()
  "A solve reply can edit several pins in several buffers."
  (szum-patch-solve-tests--with-workspace
      '(("one.txt" . "one goal\n")
        ("two.txt" . "two goal\n"))
    (let* ((one (szum-patch-solve-tests--open "one.txt"))
           (two (szum-patch-solve-tests--open "two.txt"))
           (pin-one (szum-patch-solve-tests--pin-whole one))
           (pin-two (szum-patch-solve-tests--pin-whole two))
           (render (szum-draft-build))
           (targets (szum-patch-solve-tests--targets
                     render (list (szum-pin-id pin-one)
                                  (szum-pin-id pin-two)))))
      (should (= 2 (length targets)))
      (should (equal (szum-patch-apply-reply
                      (szum-patch-solve-tests--reply
                       (szum-patch-solve-tests--decompose 2 '(("s1") ("s2")))
                       (szum-patch-solve-tests--code 1 '("one code")))
                      render targets 'solve)
                     "solved 1, decomposed 1 into 2 subgoals"))
      (should (equal (szum-patch-solve-tests--text one) "one code\n"))
      (should (eq (szum-pin-kind pin-one) 'context))
      (should (equal (szum-patch-solve-tests--text two)
                     "szumSpec\ns1\n\nszumSpec\ns2\n"))
      (should (eq (szum-pin-kind pin-two) 'goal)))))

(ert-deftest szum-patch-solve-tests-mixed-pins-in-one-buffer ()
  "Two pins in one buffer apply in one batch."
  (szum-patch-solve-tests--with-workspace
      '(("main.txt" . "one goal\n\nseparator\n\ntwo goal\n"))
    (let* ((buffer (szum-patch-solve-tests--open "main.txt"))
           (pin-one (with-current-buffer buffer
                      (goto-char (point-min))
                      (szum-pinboard-add 'goal (point)
                                         (progn (forward-line 1) (point)))))
           (pin-two (with-current-buffer buffer
                      (goto-char (point-min))
                      (forward-line 4)
                      (szum-pinboard-add 'goal (point)
                                         (progn (forward-line 1) (point)))))
           (render (szum-draft-build))
           (targets (szum-patch-solve-tests--targets
                     render (list (szum-pin-id pin-one)
                                  (szum-pin-id pin-two)))))
      (should (equal (szum-patch-apply-reply
                      (szum-patch-solve-tests--reply
                       (szum-patch-solve-tests--code 1 '("one code"))
                       (szum-patch-solve-tests--code 2 '("two code")))
                      render targets 'solve)
                     "solved 2"))
      (should (equal (szum-patch-solve-tests--text buffer)
                     "one code\n\nseparator\n\ntwo code\n"))
      (should (eq (szum-pin-kind pin-one) 'context))
      (should (eq (szum-pin-kind pin-two) 'context)))))

(ert-deftest szum-patch-solve-tests-adjacent-deny-then-code-ordering ()
  "A deny insertion before a following code replacement lands after its text."
  (szum-patch-solve-tests--with-pin "szumSpec\nbody A\nszumSpec\nbody B\n"
    (should (equal (szum-patch-apply-reply
                    (szum-patch-solve-tests--reply
                     (szum-patch-solve-tests--code 2 '("B code"))
                     (szum-patch-solve-tests--deny 1 "nope"))
                    render targets 'solve)
                   "solved 1, denied 1"))
    (should (equal (szum-patch-solve-tests--text buffer)
                   "szumSpec\nbody A\n\nszumDenial\nnope\nB code\n"))
    (should (eq (szum-pin-kind pin) 'context))))

(ert-deftest szum-patch-solve-tests-adjacent-code-then-deny-ordering ()
  "A code replacement before a following deny keeps the denied block."
  (szum-patch-solve-tests--with-pin "szumSpec\nbody A\nszumSpec\nbody B\n"
    (should (equal (szum-patch-apply-reply
                    (szum-patch-solve-tests--reply
                     (szum-patch-solve-tests--code 1 '("A code"))
                     (szum-patch-solve-tests--deny 2 "why"))
                    render targets 'solve)
                   "solved 1, denied 1"))
    (should (equal (szum-patch-solve-tests--text buffer)
                   "A code\nszumSpec\nbody B\n\nszumDenial\nwhy\n"))
    (should (eq (szum-pin-kind pin) 'context))))

(ert-deftest szum-patch-solve-tests-decompose-then-code-refused ()
  "A code target after a decompose target in one pin refuses the whole reply."
  (szum-patch-solve-tests--with-pin "szumSpec\nA body\n\nszumSpec\nB body\n"
    (let ((before (szum-patch-solve-tests--text buffer))
          (error (szum-patch-solve-tests--error
                  (szum-patch-solve-tests--reply
                   (szum-patch-solve-tests--decompose
                    1 '(("A one") ("A two")))
                   (szum-patch-solve-tests--code 2 '("B code")))
                  render targets)))
      (should (equal error
                     (format "szum-patch: pin %d (goal): a \"code\" result cannot follow a \"decompose\" target in the same pin"
                             (szum-pin-id pin))))
      (should (equal (szum-patch-solve-tests--text buffer) before))
      (should (eq (szum-pin-kind pin) 'goal)))))

(ert-deftest szum-patch-solve-tests-code-then-decompose-accepted ()
  "A code target before a decompose target in one pin is allowed."
  (szum-patch-solve-tests--with-pin "szumSpec\nA body\n\nszumSpec\nB body\n"
    (should (equal (szum-patch-apply-reply
                    (szum-patch-solve-tests--reply
                     (szum-patch-solve-tests--code 1 '("A code"))
                     (szum-patch-solve-tests--decompose
                      2 '(("B one") ("B two"))))
                    render targets 'solve)
                   "solved 1, decomposed 1 into 2 subgoals"))
    (should (equal (szum-patch-solve-tests--text buffer)
                   "A code\n\nszumSpec\nB one\n\nszumSpec\nB two\n"))
    (should (eq (szum-pin-kind pin) 'goal))))

(ert-deftest szum-patch-solve-tests-decompose-then-deny-accepted ()
  "A deny target after a decompose target in one pin is allowed."
  (szum-patch-solve-tests--with-pin "szumSpec\nA body\n\nszumSpec\nB body\n"
    (should (equal (szum-patch-apply-reply
                    (szum-patch-solve-tests--reply
                     (szum-patch-solve-tests--decompose
                      1 '(("A one") ("A two")))
                     (szum-patch-solve-tests--deny 2 "nope"))
                    render targets 'solve)
                   "decomposed 1 into 2 subgoals, denied 1"))
    (should (equal (szum-patch-solve-tests--text buffer)
                   (concat "szumSpec\nA one\n\nszumSpec\nA two\n"
                           "\nszumSpec\nB body\n\nszumDenial\nnope\n")))
    (should (eq (szum-pin-kind pin) 'goal))))

(ert-deftest szum-patch-solve-tests-code-decompose-code-refused ()
  "A later code target after a decompose target refuses the whole reply."
  (szum-patch-solve-tests--with-pin
      "szumSpec\nA body\n\nszumSpec\nB body\n\nszumSpec\nC body\n"
    (let ((before (szum-patch-solve-tests--text buffer))
          (error (szum-patch-solve-tests--error
                  (szum-patch-solve-tests--reply
                   (szum-patch-solve-tests--code 1 '("A code"))
                   (szum-patch-solve-tests--decompose
                    2 '(("B one") ("B two")))
                   (szum-patch-solve-tests--code 3 '("C code")))
                  render targets)))
      (should (equal error
                     (format "szum-patch: pin %d (goal): a \"code\" result cannot follow a \"decompose\" target in the same pin"
                             (szum-pin-id pin))))
      (should (equal (szum-patch-solve-tests--text buffer) before))
      (should (eq (szum-pin-kind pin) 'goal)))))

;;; Reporting

(ert-deftest szum-patch-solve-tests-report-counts-and-subgoal-total ()
  "The report joins solved, decomposed and denied counts in order."
  (szum-patch-solve-tests--with-pin
      (concat "szumSpec\none\nszumSpec\ntwo\nszumSpec\nthree\n"
              "szumSpec\nfour\nszumSpec\nfive\nszumSpec\nsix\n")
    (should (equal (szum-patch-apply-reply
                    (szum-patch-solve-tests--reply
                     (szum-patch-solve-tests--code 1 '("a"))
                     (szum-patch-solve-tests--code 2 '("b"))
                     (szum-patch-solve-tests--decompose 3 '(("x1") ("x2")))
                     (szum-patch-solve-tests--decompose
                      4 '(("y1") ("y2") ("y3")))
                     (szum-patch-solve-tests--deny 5 "r5")
                     (szum-patch-solve-tests--deny 6 "r6"))
                    render targets 'solve)
                   "solved 2, decomposed 2 into 5 subgoals, denied 2"))))

;;; Target validation and refusal paths

(ert-deftest szum-patch-solve-tests-stale-snapshot-refused ()
  "A target pin edited after the render is refused as stale."
  (szum-patch-solve-tests--with-pin "goal body\n"
    (with-current-buffer buffer
      (goto-char (1+ (szum-pin-start pin)))
      (insert "X"))
    (let ((before (szum-patch-solve-tests--text buffer))
          (error (szum-patch-solve-tests--error
                  (szum-patch-solve-tests--reply
                   (szum-patch-solve-tests--code 1 '("new")))
                  render targets)))
      (should (stringp error))
      (should (string-match-p "changed after the request was sent" error))
      (should (equal (szum-patch-solve-tests--text buffer) before))
      (should (eq (szum-pin-kind pin) 'goal)))))

(ert-deftest szum-patch-solve-tests-multi-target-stale-second-pin-refused ()
  "A stale second target pin refuses the whole reply before editing the first."
  (szum-patch-solve-tests--with-workspace
      '(("one.txt" . "one goal\n")
        ("two.txt" . "two goal\n"))
    (let* ((one (szum-patch-solve-tests--open "one.txt"))
           (two (szum-patch-solve-tests--open "two.txt"))
           (pin-one (szum-patch-solve-tests--pin-whole one))
           (pin-two (szum-patch-solve-tests--pin-whole two))
           (render (szum-draft-build))
           (targets (szum-patch-solve-tests--targets
                     render (list (szum-pin-id pin-one)
                                  (szum-pin-id pin-two)))))
      (with-current-buffer two
        (goto-char (1+ (szum-pin-start pin-two)))
        (insert "X"))
      (let ((before-one (szum-patch-solve-tests--text one))
            (before-two (szum-patch-solve-tests--text two))
            (error (szum-patch-solve-tests--error
                    (szum-patch-solve-tests--reply
                     (szum-patch-solve-tests--code 1 '("one code"))
                     (szum-patch-solve-tests--code 2 '("two code")))
                    render targets)))
        (should (stringp error))
        (should (string-match-p "changed after the request was sent" error))
        (should (equal (szum-patch-solve-tests--text one) before-one))
        (should (equal (szum-patch-solve-tests--text two) before-two))
        (should (eq (szum-pin-kind pin-one) 'goal))
        (should (eq (szum-pin-kind pin-two) 'goal))))))

(ert-deftest szum-patch-solve-tests-multi-target-killed-second-pin-refused ()
  "A killed second target buffer refuses the whole reply before editing the first."
  (szum-patch-solve-tests--with-workspace
      '(("one.txt" . "one goal\n")
        ("two.txt" . "two goal\n"))
    (let* ((one (szum-patch-solve-tests--open "one.txt"))
           (two (szum-patch-solve-tests--open "two.txt"))
           (pin-one (szum-patch-solve-tests--pin-whole one))
           (pin-two (szum-patch-solve-tests--pin-whole two))
           (render (szum-draft-build))
           (targets (szum-patch-solve-tests--targets
                     render (list (szum-pin-id pin-one)
                                  (szum-pin-id pin-two)))))
      (kill-buffer two)
      (let ((before-one (szum-patch-solve-tests--text one))
            (error (szum-patch-solve-tests--error
                    (szum-patch-solve-tests--reply
                     (szum-patch-solve-tests--code 1 '("one code"))
                     (szum-patch-solve-tests--code 2 '("two code")))
                    render targets)))
        (should (stringp error))
        (should (string-match-p "target buffer was killed" error))
        (should (equal (szum-patch-solve-tests--text one) before-one))
        (should (eq (szum-pin-kind pin-one) 'goal))
        (ignore pin-two)))))

(ert-deftest szum-patch-solve-tests-read-only-buffer-refused ()
  "A read-only target buffer refuses the whole reply before any edit."
  (szum-patch-solve-tests--with-pin "goal body\n"
    (with-current-buffer buffer
      (setq buffer-read-only t))
    (szum-patch-solve-tests--refused
     (szum-patch-solve-tests--reply
      (szum-patch-solve-tests--code 1 '("new")))
     render targets buffer "read-only")
    (should (eq (szum-pin-kind pin) 'goal))))

(ert-deftest szum-patch-solve-tests-neighbour-conflict-refused ()
  "A target touching another pin after the render is refused before edits."
  (szum-patch-solve-tests--with-workspace
      '(("main.txt" . "goal one\nX\ngoal two\n"))
    (let* ((buffer (szum-patch-solve-tests--open "main.txt"))
           (pin-one (with-current-buffer buffer
                      (goto-char (point-min))
                      (szum-pinboard-add 'goal (point)
                                         (progn (forward-line 1) (point)))))
           (pin-two (with-current-buffer buffer
                      (goto-char (point-min))
                      (forward-line 2)
                      (szum-pinboard-add 'goal (point)
                                         (progn (forward-line 1) (point)))))
           (render (szum-draft-build))
           (targets (list (list :number 1
                                :pin (szum-pin-id pin-one)
                                :line nil :kind 'whole)
                          (list :number 2
                                :pin (szum-pin-id pin-two)
                                :line nil :kind 'whole))))
      (with-current-buffer buffer
        (goto-char (point-min))
        (forward-line 1)
        (delete-char 2))
      (let ((before (szum-patch-solve-tests--text buffer))
            (error (szum-patch-solve-tests--error
                    (szum-patch-solve-tests--reply
                     (szum-patch-solve-tests--code 1 '("A"))
                     (szum-patch-solve-tests--code 2 '("B")))
                    render targets)))
        (should (stringp error))
        (should (string-match-p "overlaps or touches" error))
        (should (equal (szum-patch-solve-tests--text buffer) before))
        (should (eq (szum-pin-kind pin-one) 'goal))
        (should (eq (szum-pin-kind pin-two) 'goal))))))

;;; Pin boundaries, render kinds and copied gutters

(ert-deftest szum-patch-solve-tests-mid-line-whole-pin-refused ()
  "A whole-pin target that starts or ends mid-line is refused untouched."
  (szum-patch-solve-tests--with-workspace
      '(("main.txt" . "prefix goal body suffix\n"))
    (let* ((buffer (szum-patch-solve-tests--open "main.txt"))
           (pin (with-current-buffer buffer
                  (goto-char (point-min))
                  (search-forward "goal")
                  (let ((beg (match-beginning 0)))
                    (goto-char beg)
                    (search-forward "body")
                    (szum-pinboard-add 'goal beg (match-end 0)))))
           (render (szum-draft-build))
           (targets (szum-patch-solve-tests--targets
                     render (list (szum-pin-id pin))))
           (before (szum-patch-solve-tests--text buffer))
           (error (szum-patch-solve-tests--error
                   (szum-patch-solve-tests--reply
                    (szum-patch-solve-tests--code 1 '("new")))
                   render targets)))
      (should (equal error
                     (format "szum-patch: solve target pin %d (goal) %s must span whole lines"
                             (szum-pin-id pin)
                             (szum-pinboard-location pin))))
      (should (equal (szum-patch-solve-tests--text buffer) before))
      (should (eq (szum-pin-kind pin) 'goal))))
  ;; A raw CRLF pin ending after CR but before LF is mid-line.
  (szum-patch-solve-tests--with-workspace
      '(("main.txt" . "goal one\r\nrest\r\n"))
    (let* ((buffer (szum-patch-solve-tests--open "main.txt" t))
           (pin (with-current-buffer buffer
                  (szum-pinboard-add 'goal (point-min)
                                     (line-end-position))))
           (render (szum-draft-build))
           (targets (szum-patch-solve-tests--targets
                     render (list (szum-pin-id pin))))
           (before (szum-patch-solve-tests--text buffer))
           (error (szum-patch-solve-tests--error
                   (szum-patch-solve-tests--reply
                    (szum-patch-solve-tests--code 1 '("new")))
                   render targets)))
      (should (equal error
                     (format "szum-patch: solve target pin %d (goal) %s must span whole lines"
                             (szum-pin-id pin)
                             (szum-pinboard-location pin))))
      (should (equal (szum-patch-solve-tests--text buffer) before))
      (should (eq (szum-pin-kind pin) 'goal)))))

(ert-deftest szum-patch-solve-tests-mid-line-marked-pin-refused ()
  "A marked target that starts or ends mid-line is refused untouched."
  ;; The pin text is marker-aligned, but its buffer start is mid-line.
  (szum-patch-solve-tests--with-workspace
      '(("main.txt" . "x szumSpec\nbody\n"))
    (let* ((buffer (szum-patch-solve-tests--open "main.txt"))
           (pin (with-current-buffer buffer
                  (goto-char (point-min))
                  (search-forward "szumSpec")
                  (szum-pinboard-add 'goal (match-beginning 0) (point-max))))
           (render (szum-draft-build))
           (targets (szum-patch-solve-tests--targets
                     render (list (szum-pin-id pin))))
           (before (szum-patch-solve-tests--text buffer))
           (error (szum-patch-solve-tests--error
                   (szum-patch-solve-tests--reply
                    (szum-patch-solve-tests--code 1 '("new")))
                   render targets)))
      (should (equal error
                     (format "szum-patch: solve target pin %d (goal) %s must span whole lines"
                             (szum-pin-id pin)
                             (szum-pinboard-location pin))))
      (should (equal (szum-patch-solve-tests--text buffer) before))
      (should (eq (szum-pin-kind pin) 'goal))))
  ;; The pin starts at a line start but ends mid-line.
  (szum-patch-solve-tests--with-workspace
      '(("main.txt" . "szumSpec\nbody suffix\n"))
    (let* ((buffer (szum-patch-solve-tests--open "main.txt"))
           (pin (with-current-buffer buffer
                  (goto-char (point-min))
                  (search-forward "body")
                  (szum-pinboard-add 'goal (point-min) (match-end 0))))
           (render (szum-draft-build))
           (targets (szum-patch-solve-tests--targets
                     render (list (szum-pin-id pin))))
           (before (szum-patch-solve-tests--text buffer))
           (error (szum-patch-solve-tests--error
                   (szum-patch-solve-tests--reply
                    (szum-patch-solve-tests--code 1 '("new")))
                   render targets)))
      (should (equal error
                     (format "szum-patch: solve target pin %d (goal) %s must span whole lines"
                             (szum-pin-id pin)
                             (szum-pinboard-location pin))))
      (should (equal (szum-patch-solve-tests--text buffer) before))
      (should (eq (szum-pin-kind pin) 'goal)))))

(ert-deftest szum-patch-solve-tests-line-end-and-eof-pins-accepted ()
  "Pins ending before a line terminator or at EOF span whole lines."
  ;; Whole pin ending before the newline.
  (szum-patch-solve-tests--with-workspace
      '(("main.txt" . "goal one\nrest\n"))
    (let* ((buffer (szum-patch-solve-tests--open "main.txt"))
           (pin (with-current-buffer buffer
                  (goto-char (point-min))
                  (szum-pinboard-add
                   'goal (point) (line-end-position))))
           (render (szum-draft-build))
           (targets (szum-patch-solve-tests--targets
                     render (list (szum-pin-id pin)))))
      (should (equal (szum-patch-apply-reply
                      (szum-patch-solve-tests--reply
                       (szum-patch-solve-tests--code 1 '("one code")))
                      render targets 'solve)
                     "solved 1"))
      (should (equal (szum-patch-solve-tests--text buffer)
                     "one code\nrest\n"))
      (should (eq (szum-pin-kind pin) 'context))))
  ;; Marked pin ending before the newline after its last body line.
  (szum-patch-solve-tests--with-workspace
      '(("main.txt" . "szumSpec\nbody\nnext\n"))
    (let* ((buffer (szum-patch-solve-tests--open "main.txt"))
           (pin (with-current-buffer buffer
                  (goto-char (point-min))
                  (forward-line 1)
                  (szum-pinboard-add
                   'goal (point-min) (line-end-position))))
           (render (szum-draft-build))
           (targets (szum-patch-solve-tests--targets
                     render (list (szum-pin-id pin)))))
      (should (equal (szum-patch-apply-reply
                      (szum-patch-solve-tests--reply
                       (szum-patch-solve-tests--code 1 '("new")))
                      render targets 'solve)
                     "solved 1"))
      (should (equal (szum-patch-solve-tests--text buffer)
                     "new\nnext\n"))
      (should (eq (szum-pin-kind pin) 'context))))
  ;; Whole pin ending at EOF without a final terminator.
  (szum-patch-solve-tests--with-workspace
      '(("main.txt" . "goal eof"))
    (let* ((buffer (szum-patch-solve-tests--open "main.txt"))
           (pin (szum-patch-solve-tests--pin-whole buffer))
           (render (szum-draft-build))
           (targets (szum-patch-solve-tests--targets
                     render (list (szum-pin-id pin)))))
      (should (equal (szum-patch-apply-reply
                      (szum-patch-solve-tests--reply
                       (szum-patch-solve-tests--code 1 '("eof code")))
                      render targets 'solve)
                     "solved 1"))
      (should (equal (szum-patch-solve-tests--text buffer) "eof code"))
      (should (eq (szum-pin-kind pin) 'context)))))

(ert-deftest szum-patch-solve-tests-render-kind-goal-required ()
  "A target rendered as context cannot be solved after becoming a goal."
  (szum-patch-solve-tests--with-workspace
      '(("main.txt" . "goal body\n"))
    (let* ((buffer (szum-patch-solve-tests--open "main.txt"))
           (pin (with-current-buffer buffer
                  (szum-pinboard-add 'context (point-min) (point-max))))
           (render (szum-draft-build))
           (targets (list (list :number 1 :pin (szum-pin-id pin)
                                :line nil :kind 'whole))))
      (with-current-buffer buffer
        (szum-pinboard-set-kind pin 'goal))
      (let ((before (szum-patch-solve-tests--text buffer))
            (error (szum-patch-solve-tests--error
                    (szum-patch-solve-tests--reply
                     (szum-patch-solve-tests--code 1 '("new")))
                    render targets)))
        (should (equal error
                       (format "szum-patch: solve target pin %d was rendered as context, not a goal"
                               (szum-pin-id pin))))
        (should (equal (szum-patch-solve-tests--text buffer) before))
        (should (eq (szum-pin-kind pin) 'goal))))))

(ert-deftest szum-patch-solve-tests-copied-draft-gutters-refused ()
  "Code and spec bodies repeating draft gutters are refused as a whole."
  ;; Code lines starting at the target block's first line.
  (szum-patch-solve-tests--with-pin "szumSpec\nold body\n"
    (let ((before (szum-patch-solve-tests--text buffer))
          (error (szum-patch-solve-tests--error
                  (szum-patch-solve-tests--reply
                   (szum-patch-solve-tests--code
                    1 '("1|first line" "2|second line")))
                  render targets)))
      (should (stringp error))
      (should (string-match-p "repeats the draft.s line numbers" error))
      (should (equal (szum-patch-solve-tests--text buffer) before))
      (should (eq (szum-pin-kind pin) 'goal))))
  ;; A spec body starting at the target block's first body line.
  (szum-patch-solve-tests--with-pin "szumSpec\nold body\n"
    (let ((before (szum-patch-solve-tests--text buffer))
          (error (szum-patch-solve-tests--error
                  (szum-patch-solve-tests--reply
                   (szum-patch-solve-tests--decompose
                    1 '(("2|first child line" "3|second child line")
                        ("4|other child"))))
                  render targets)))
      (should (stringp error))
      (should (string-match-p "repeats the draft.s line numbers" error))
      (should (equal (szum-patch-solve-tests--text buffer) before))
      (should (eq (szum-pin-kind pin) 'goal)))))

(ert-deftest szum-patch-solve-tests-target-shape-must-match-active-goals ()
  "Whole, spec and denied targets must match the pin's active goal blocks."
  ;; Whole target on a marked pin.
  (szum-patch-solve-tests--with-pin "szumSpec\nbody\n"
    (let ((bad-targets (list (list :number 1 :pin (szum-pin-id pin)
                                   :line nil :kind 'whole))))
      (szum-patch-solve-tests--refused
       (szum-patch-solve-tests--reply
        (szum-patch-solve-tests--code 1 '("x")))
       render bad-targets buffer "has szumSpec blocks")))
  ;; Spec target on a markerless pin.
  (szum-patch-solve-tests--with-pin "goal body\n"
    (let ((bad-targets (list (list :number 1 :pin (szum-pin-id pin)
                                   :line 1 :kind 'spec))))
      (szum-patch-solve-tests--refused
       (szum-patch-solve-tests--reply
        (szum-patch-solve-tests--code 1 '("x")))
       render bad-targets buffer "no szumSpec line")))
  ;; Denied block is not a target.
  (szum-patch-solve-tests--with-pin
      "szumSpec\ndead\nszumDenial\nbad\nszumSpec\nlive\n"
    (let ((bad-targets (list (list :number 1 :pin (szum-pin-id pin)
                                   :line 1 :kind 'spec)
                             (list :number 2 :pin (szum-pin-id pin)
                                   :line 5 :kind 'spec))))
      (szum-patch-solve-tests--refused
       (szum-patch-solve-tests--reply
        (szum-patch-solve-tests--code 1 '("x"))
        (szum-patch-solve-tests--code 2 '("y")))
       render bad-targets buffer "which is denied")))
  ;; Every active block in the pin must be targeted.
  (szum-patch-solve-tests--with-pin "szumSpec\nbody a\n\nszumSpec\nbody b\n"
    (let ((bad-targets (list (list :number 1 :pin (szum-pin-id pin)
                                   :line 1 :kind 'spec))))
      (szum-patch-solve-tests--refused
       (szum-patch-solve-tests--reply
        (szum-patch-solve-tests--code 1 '("x")))
       render bad-targets buffer "missing solve target"))))

(ert-deftest szum-patch-solve-tests-target-list-duplicates-and-numbers-refused ()
  "Duplicate, mixed and misnumbered targets are refused."
  (szum-patch-solve-tests--with-pin "szumSpec\nbody\n"
    (let ((pin-id (szum-pin-id pin)))
      (szum-patch-solve-tests--refused
       (szum-patch-solve-tests--reply
        (szum-patch-solve-tests--code 1 '("x"))
        (szum-patch-solve-tests--code 2 '("y")))
       render (list (list :number 1 :pin pin-id :line 1 :kind 'spec)
                    (list :number 2 :pin pin-id :line 1 :kind 'spec))
       buffer "duplicate solve target")
      (szum-patch-solve-tests--refused
       (szum-patch-solve-tests--reply
        (szum-patch-solve-tests--code 1 '("x")))
       render (list (list :number 1 :pin pin-id :line 1 :kind 'spec)
                    (list :number 2 :pin pin-id :line nil :kind 'whole))
       buffer "mix whole-pin")
      (szum-patch-solve-tests--refused
       (szum-patch-solve-tests--reply
        (szum-patch-solve-tests--code 2 '("x")))
       render (list (list :number 2 :pin pin-id :line 1 :kind 'spec))
       buffer "1\\.\\.1")
      (szum-patch-solve-tests--refused
       (szum-patch-solve-tests--reply
        (szum-patch-solve-tests--code 1 '("x")))
       render (list (list :number 1 :pin pin-id :line 0 :kind 'spec))
       buffer "positive integer"))))

(ert-deftest szum-patch-solve-tests-target-pin-must-exist-and-be-goal ()
  "A target missing from the render, board or a live goal is refused."
  ;; Pin not in the render record.
  (szum-patch-solve-tests--with-pin "goal body\n"
    (szum-patch-solve-tests--refused
     (szum-patch-solve-tests--reply
      (szum-patch-solve-tests--code 1 '("x")))
     render (list (list :number 1 :pin 99 :line nil :kind 'whole))
     buffer "did not render"))
  ;; Pin removed after the render.
  (szum-patch-solve-tests--with-pin "goal body\n"
    (szum-pinboard-remove pin)
    (szum-patch-solve-tests--refused
     (szum-patch-solve-tests--reply
      (szum-patch-solve-tests--code 1 '("x")))
     render targets buffer "no longer on the pinboard"))
  ;; Pin converted to context after the render.
  (szum-patch-solve-tests--with-pin "goal body\n"
    (szum-pinboard-set-kind pin 'context)
    (szum-patch-solve-tests--refused
     (szum-patch-solve-tests--reply
      (szum-patch-solve-tests--code 1 '("x")))
     render targets buffer "is not a goal"))
  ;; Target buffer killed after the render.
  (szum-patch-solve-tests--with-workspace '(("main.txt" . "goal body\n"))
    (let* ((buffer (szum-patch-solve-tests--open "main.txt"))
           (pin (szum-patch-solve-tests--pin-whole buffer))
           (render (szum-draft-build))
           (targets (szum-patch-solve-tests--targets
                     render (list (szum-pin-id pin)))))
      (let ((text (szum-patch-solve-tests--text buffer)))
        (kill-buffer buffer)
        (let ((error (szum-patch-solve-tests--error
                      (szum-patch-solve-tests--reply
                       (szum-patch-solve-tests--code 1 '("x")))
                      render targets)))
          (should (stringp error))
          (should (string-match-p "target buffer was killed" error))
          (ignore text))))))

(ert-deftest szum-patch-solve-tests-result-completeness-refused ()
  "Missing, duplicate and unknown goal results are refused."
  (szum-patch-solve-tests--with-pin
      "szumSpec\nbody a\n\nszumSpec\nbody b\n"
    (let ((reply-missing (szum-patch-solve-tests--reply
                          (szum-patch-solve-tests--code 1 '("x"))))
          (reply-extra (szum-patch-solve-tests--reply
                        (szum-patch-solve-tests--code 1 '("x"))
                        (szum-patch-solve-tests--code 2 '("y"))
                        (szum-patch-solve-tests--code 3 '("z"))))
          (reply-duplicate (szum-patch-solve-tests--reply
                            (szum-patch-solve-tests--code 1 '("x"))
                            (szum-patch-solve-tests--code 1 '("y")))))
      (szum-patch-solve-tests--refused reply-missing render targets
                                       buffer "missing result for goal 2")
      (szum-patch-solve-tests--refused reply-extra render targets
                                       buffer "unknown goal 3")
      (szum-patch-solve-tests--refused reply-duplicate render targets
                                       buffer "duplicate result for goal 1"))))

;;; Parsing and schema validation

(ert-deftest szum-patch-solve-tests-json-schema-refusals ()
  "Malformed JSON and every invalid schema shape refuse the whole reply."
  (szum-patch-solve-tests--with-pin "goal body\n"
    (let ((cases
           `(("" "empty")
             ("@@ szum pin 1 replace 1\nX\n@@ szum end\n" "not a JSON object")
             ("{\"results\":[{\"goal\":1,\"action\":\"code\",\"lines\":[\"x\"]}"
              "does not parse")
             ("{\"results\":[}" "does not parse")
             ("[{\"results\":[]}]" "must be a JSON object, not an array")
             ("Here:\n[{\"results\":[]}]" "must be a JSON object, not an array")
             ("[1, 2]" "must be a JSON object, not an array")
             ("[]" "must be a JSON object, not an array")
             ("{\"results\":[],\"results\":[{\"goal\":1,\"action\":\"code\",\"lines\":[\"x\"]}]}"
              "duplicate")
             ("{\"results\":[{\"goal\":1,\"goal\":2,\"action\":\"code\",\"lines\":[\"x\"]}]}"
              "duplicate")
             ("{\"results\":[{\"goal\":1,\"action\":\"code\",\"lines\":[\"x\"],\"lines\":[\"y\"]}]}"
              "duplicate")
             ("{\"edits\":[]}" "only a \"results\" array")
             ("{\"results\":[{\"goal\":1,\"action\":\"code\",\"lines\":[\"x\"]}],\"x\":1}"
              "only a \"results\" array")
             ("{\"results\":\"x\"}" "must be an array")
             ("{\"results\":null}" "no results\\|missing result")
             ("{\"results\":{\"goal\":1,\"action\":\"code\",\"lines\":[\"x\"]}}"
              "must be an array")
             ("{\"results\":[\"x\"]}" "not a JSON object")
             ("{\"results\":[]}" "no results\\|missing result")
             ("{}" "JSON object with a \"results\" array")
             ("{\"results\":[{\"action\":\"code\",\"lines\":[\"x\"]}]}"
              "no integer \"goal\"")
             ("{\"results\":[{\"goal\":\"1\",\"action\":\"code\",\"lines\":[\"x\"]}]}"
              "no integer \"goal\"")
             ("{\"results\":[{\"goal\":1,\"lines\":[\"x\"]}]}"
              "no string \"action\"")
             ("{\"results\":[{\"goal\":1,\"action\":\"nope\"}]}"
              "unknown action")
             ("{\"results\":[{\"goal\":1,\"action\":7}]}" "no string \"action\"")
             ("{\"results\":[{\"goal\":1,\"action\":\"code\",\"lines\":[\"x\"],\"specs\":[]}]}"
              "unknown field")
             ("{\"results\":[{\"goal\":1,\"action\":\"code\",\"reason\":\"r\"}]}"
              "unknown field")
             ("{\"results\":[{\"goal\":1,\"action\":\"code\"}]}"
              "\"lines\" is required")
             ("{\"results\":[{\"goal\":1,\"action\":\"code\",\"lines\":\"x\"}]}"
              "\"lines\" must be an array")
             ("{\"results\":[{\"goal\":1,\"action\":\"code\",\"lines\":[]}]}"
              "at least one non-blank")
             ("{\"results\":[{\"goal\":1,\"action\":\"code\",\"lines\":[\"\",\" \"]}]}"
              "at least one non-blank")
             ("{\"results\":[{\"goal\":1,\"action\":\"code\",\"lines\":[1]}]}"
              "must be a string")
             ("{\"results\":[{\"goal\":1,\"action\":\"code\",\"lines\":[\"a\\nb\"]}]}"
              "must not contain a newline")
             ("{\"results\":[{\"goal\":1,\"action\":\"code\",\"lines\":[\"szumSpec\"]}]}"
              "forbidden marker line")
             ("{\"results\":[{\"goal\":1,\"action\":\"code\",\"lines\":[\"szumDenial\"]}]}"
              "forbidden marker line")
             ("{\"results\":[{\"goal\":1,\"action\":\"decompose\",\"specs\":[[\"a\"]]}]}"
              "2 to 5 specs")
             ("{\"results\":[{\"goal\":1,\"action\":\"decompose\",\"specs\":[[\"a\"],[\"b\"],[\"c\"],[\"d\"],[\"e\"],[\"f\"]]}]}"
              "2 to 5 specs")
             ("{\"results\":[{\"goal\":1,\"action\":\"decompose\",\"specs\":\"x\"}]}"
              "\"specs\" must be an array")
             ("{\"results\":[{\"goal\":1,\"action\":\"decompose\",\"specs\":[[\"a\"],\"b\"]}]}"
              "must be an array of strings")
             ("{\"results\":[{\"goal\":1,\"action\":\"decompose\",\"specs\":[[\"a\"],[]]}]}"
              "at least one non-blank")
             ("{\"results\":[{\"goal\":1,\"action\":\"decompose\",\"specs\":[[\"a\"],[\"\"]]}]}"
              "at least one non-blank")
             ("{\"results\":[{\"goal\":1,\"action\":\"decompose\",\"specs\":[[\"a\"],[\"szumSpec\"]]}]}"
              "forbidden marker line")
             ("{\"results\":[{\"goal\":1,\"action\":\"deny\"}]}"
              "\"reason\" is required")
             ("{\"results\":[{\"goal\":1,\"action\":\"deny\",\"reason\":1}]}"
              "must be a string")
             ("{\"results\":[{\"goal\":1,\"action\":\"deny\",\"reason\":\"\"}]}"
              "must not be empty")
             ("{\"results\":[{\"goal\":1,\"action\":\"deny\",\"reason\":\"a\\nb\"}]}"
              "must not contain a newline")
             ("{\"results\":[{\"goal\":1,\"action\":\"deny\",\"reason\":\"szumDenial\"}]}"
              "forbidden marker line")
             ("{\"results\":[{\"goal\":1,\"action\":\"deny\",\"reason\":\"why\",\"fix\":\"\"}]}"
              "must not be empty")
             ("{\"results\":[{\"goal\":1,\"action\":\"deny\",\"reason\":\"why\",\"fix\":\"szumSpec\"}]}"
              "forbidden marker line")
             ("{\"results\":[{\"goal\":1,\"action\":\"deny\",\"reason\":\"why\",\"fix\":null}]}"
              "must be a string"))))
      (dolist (case cases)
        (let ((reply (nth 0 case))
              (regexp (nth 1 case)))
          (szum-patch-solve-tests--refused reply render targets buffer regexp)))
      (should (eq (szum-pin-kind pin) 'goal)))))

(ert-deftest szum-patch-solve-tests-accepts-prose-fence-and-marker-like-text ()
  "Prose, a fence, any result order and non-exact marker text are accepted."
  (szum-patch-solve-tests--with-pin "goal body\n"
    (let ((reply
           (concat "Here are the results:\n"
                   "```json\n"
                   (szum-patch-solve-tests--reply
                    (szum-patch-solve-tests--code
                     1 '(" szumSpec" "szumDenial with text")))
                   "\n```\n")))
      (should (equal (szum-patch-apply-reply reply render targets 'solve)
                     "solved 1"))
      (should (equal (szum-patch-solve-tests--text buffer)
                     " szumSpec\nszumDenial with text\n"))
      (should (eq (szum-pin-kind pin) 'context)))))

(ert-deftest szum-patch-solve-tests-text-header-before-json-refused ()
  "A text-protocol header before a JSON object refuses the solve reply."
  (szum-patch-solve-tests--with-pin "goal body\n"
    (let ((before (szum-patch-solve-tests--text buffer))
          (error (szum-patch-solve-tests--error
                  (concat "@@ szum pin 1 replace 1\n"
                          (szum-patch-solve-tests--reply
                           (szum-patch-solve-tests--code 1 '("new")))
                          "\n@@ szum end\n")
                  render targets)))
      (should (stringp error))
      (should (string-match-p "not a JSON object" error))
      (should (equal (szum-patch-solve-tests--text buffer) before))
      (should (eq (szum-pin-kind pin) 'goal))))
  ;; A structural line after prose but before the object is also refused.
  (szum-patch-solve-tests--with-pin "goal body\n"
    (let ((before (szum-patch-solve-tests--text buffer))
          (error (szum-patch-solve-tests--error
                  (concat "Here:\n@@ szum pin 1 replace 1\n"
                          (szum-patch-solve-tests--reply
                           (szum-patch-solve-tests--code 1 '("new"))))
                  render targets)))
      (should (stringp error))
      (should (string-match-p "not a JSON object" error))
      (should (equal (szum-patch-solve-tests--text buffer) before))
      (should (eq (szum-pin-kind pin) 'goal)))))

(ert-deftest szum-patch-solve-tests-fence-first-trailing-prose-accepted ()
  "A fence-first JSON reply with trailing prose still extracts the object."
  (szum-patch-solve-tests--with-pin "goal body\n"
    (let ((reply (concat "```json\n"
                         (szum-patch-solve-tests--reply
                          (szum-patch-solve-tests--code 1 '("new")))
                         "\n```\nThanks!\n")))
      (should (equal (szum-patch-apply-reply reply render targets 'solve)
                     "solved 1"))
      (should (equal (szum-patch-solve-tests--text buffer) "new\n"))
      (should (eq (szum-pin-kind pin) 'context)))))

(ert-deftest szum-patch-solve-tests-prose-brackets-accepted ()
  "Prose brackets before a JSON object are not mistaken for an array."
  (dolist (case '("[Summary] Here is the answer:\n"
                  "The results are [\n"
                  "Use [1, 2] as an example:\n"))
    (szum-patch-solve-tests--with-pin "goal body\n"
      (let ((reply (concat case
                           (szum-patch-solve-tests--reply
                            (szum-patch-solve-tests--code 1 '("new"))))))
        (should (equal (szum-patch-apply-reply reply render targets 'solve)
                       "solved 1"))
        (should (equal (szum-patch-solve-tests--text buffer) "new\n"))
        (should (eq (szum-pin-kind pin) 'context)))))
  ;; A real top-level array is still refused.
  (szum-patch-solve-tests--with-pin "goal body\n"
    (let ((before (szum-patch-solve-tests--text buffer))
          (error (szum-patch-solve-tests--error
                  (concat "[1, 2]\n"
                          (szum-patch-solve-tests--reply
                           (szum-patch-solve-tests--code 1 '("new"))))
                  render targets)))
      (should (stringp error))
      (should (string-match-p "must be a JSON object, not an array" error))
      (should (equal (szum-patch-solve-tests--text buffer) before))
      (should (eq (szum-pin-kind pin) 'goal)))))

(ert-deftest szum-patch-solve-tests-multibuffer-read-only-refused-up-front ()
  "A read-only second target buffer refuses before the first buffer is edited."
  (szum-patch-solve-tests--with-workspace
      '(("one.txt" . "one goal\n")
        ("two.txt" . "two goal\n"))
    (let* ((one (szum-patch-solve-tests--open "one.txt"))
           (two (szum-patch-solve-tests--open "two.txt"))
           (pin-one (szum-patch-solve-tests--pin-whole one))
           (pin-two (szum-patch-solve-tests--pin-whole two))
           (render (szum-draft-build))
           (targets (szum-patch-solve-tests--targets
                     render (list (szum-pin-id pin-one)
                                  (szum-pin-id pin-two)))))
      (with-current-buffer two
        (setq buffer-read-only t))
      (let ((error (szum-patch-solve-tests--error
                    (szum-patch-solve-tests--reply
                     (szum-patch-solve-tests--code 1 '("one code"))
                     (szum-patch-solve-tests--code 2 '("two code")))
                    render targets)))
        (should (stringp error))
        (should (string-match-p "read-only" error))
        (should (equal (szum-patch-solve-tests--text one) "one goal\n"))
        (should (equal (szum-patch-solve-tests--text two) "two goal\n"))
        (should (eq (szum-pin-kind pin-one) 'goal))
        (should (eq (szum-pin-kind pin-two) 'goal))))))

(ert-deftest szum-patch-solve-tests-target-list-shape-refused ()
  "Malformed target lists are refused before any edit."
  (szum-patch-solve-tests--with-pin "szumSpec\nbody a\n\nszumSpec\nbody b\n"
    (let* ((pin-id (szum-pin-id pin))
           (reply (szum-patch-solve-tests--reply
                   (szum-patch-solve-tests--code 1 '("x"))
                   (szum-patch-solve-tests--code 2 '("y"))))
           (cases
            (list
             (list nil "non-empty")
             (list '(not-a-plist) "property list")
             (list (list (list :pin pin-id :line 1 :kind 'spec))
                   "no integer :number")
             (list (list (list :number 1 :line 1 :kind 'spec))
                   "no integer :pin")
             (list (list (list :number 1 :pin pin-id :line 1 :kind 'other))
                   ":kind must be spec or whole")
             (list (list (list :number 1 :pin pin-id :line 1 :kind 'whole))
                   "nil :line")
             (list (list (list :number 1 :pin pin-id :line nil :kind 'spec))
                   "positive integer")
             (list (list (list :number 1 :pin pin-id :line 1 :kind 'spec)
                         (list :number 3 :pin pin-id :line 4 :kind 'spec))
                   "numbers must be unique")
             (list (list (list :number 1 :pin pin-id :line 1 :kind 'spec)
                         (list :number 1 :pin pin-id :line 4 :kind 'spec))
                   "numbers must be unique"))))
      (dolist (case cases)
        (szum-patch-solve-tests--refused reply render (nth 0 case)
                                         buffer (nth 1 case)))
      (should (eq (szum-pin-kind pin) 'goal)))))

(ert-deftest szum-patch-solve-tests-targets-map-by-number-not-order ()
  "Unsorted targets still map results by their numbers."
  (szum-patch-solve-tests--with-pin "szumSpec\nbody a\n\nszumSpec\nbody b\n"
    (let ((unsorted
           (list (list :number 2 :pin (szum-pin-id pin)
                       :line 4 :kind 'spec)
                 (list :number 1 :pin (szum-pin-id pin)
                       :line 1 :kind 'spec))))
      (should (equal (szum-patch-apply-reply
                      (szum-patch-solve-tests--reply
                       (szum-patch-solve-tests--code 1 '("A code"))
                       (szum-patch-solve-tests--code 2 '("B code")))
                      render unsorted 'solve)
                     "solved 2"))
      (should (equal (szum-patch-solve-tests--text buffer)
                     "A code\n\nB code\n"))
      (should (eq (szum-pin-kind pin) 'context)))))

(provide 'szum-patch-solve-tests)
;;; szum-patch-solve-tests.el ends here
