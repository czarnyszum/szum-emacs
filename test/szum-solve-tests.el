;;; szum-solve-tests.el --- End-to-end tests for szum-solve  -*- lexical-binding: t; -*-

;;; Commentary:

;; End-to-end tests for the `solve' instrument, with the HTTP transport
;; stubbed so no network access is needed.  They cover target selection and
;; numbering, prompt assembly, ordering and line-alignment refusals, solve
;; results applied to pins and buffers, goal-to-context conversion, and
;; `szum-send' revalidation.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'subr-x)
(require 'szum-instruments)
(require 'szum-specs)
(require 'szum-test-helpers)

;;; Fixtures

(defvar szum-solve-tests--workspace nil
  "Temporary workspace directory of the test in progress, with a trailing slash.")

(defvar szum-solve-tests--callbacks nil
  "Success callbacks captured by `szum-solve-tests--capturing-transport'.")

(defun szum-solve-tests--file (&optional name)
  "Return the absolute name of the fixture file NAME, main.el by default."
  (expand-file-name (or name "main.el") szum-solve-tests--workspace))

(defun szum-solve-tests--open (&optional name raw)
  "Visit the fixture file NAME, main.el by default, and return its buffer.
With RAW non-nil, read the file without decoding CRLF terminators."
  (let ((file (szum-solve-tests--file name)))
    (if raw
        (let ((coding-system-for-read 'no-conversion))
          (find-file-noselect file))
      (find-file-noselect file))))

(defun szum-solve-tests--line-bounds (line)
  "Return (BEG . END) of LINE, 1-based, in the current buffer."
  (save-excursion
    (goto-char (point-min))
    (forward-line (1- line))
    (cons (line-beginning-position) (line-end-position))))

(defun szum-solve-tests--region-bounds (from to)
  "Return (BEG . END) spanning lines FROM through TO in the current buffer."
  (save-excursion
    (goto-char (point-min))
    (forward-line (1- from))
    (let ((beg (point)))
      (goto-char (point-min))
      (forward-line (1- to))
      (cons beg (line-end-position)))))

(defun szum-solve-tests--add-pin (kind line)
  "Add a KIND pin for LINE of the current buffer and return the pin."
  (let ((bounds (szum-solve-tests--line-bounds line)))
    (szum-pinboard-add kind (car bounds) (cdr bounds))))

(defun szum-solve-tests--add-region-pin (kind from to)
  "Add a KIND pin for lines FROM through TO and return the pin."
  (let ((bounds (szum-solve-tests--region-bounds from to)))
    (szum-pinboard-add kind (car bounds) (cdr bounds))))

(defun szum-solve-tests--cleanup (workspace)
  "Remove the buffers and files a test created in WORKSPACE."
  (szum-test-reset)
  (setq szum-solve-tests--callbacks nil)
  (szum-test-clean-result-buffer)
  (dolist (name '("*szum draft*" "*szum consult*"))
    (let ((buffer (get-buffer name)))
      (when buffer (kill-buffer buffer))))
  (dolist (buffer (buffer-list))
    (let ((file (buffer-file-name buffer)))
      (when (and file (string-prefix-p workspace file))
        (with-current-buffer buffer
          (set-buffer-modified-p nil))
        (kill-buffer buffer))))
  (szum-pinboard--reset)
  (when (file-directory-p workspace)
    (delete-directory workspace t)))

(defmacro szum-solve-tests--with-workspace (files &rest body)
  "Run BODY in a temporary directory holding FILES.
FILES is a list of (NAME . CONTENT) pairs."
  (declare (indent 1))
  `(let ((szum-solve-tests--workspace
          (file-name-as-directory
           (make-temp-file "szum-solve-test-" t))))
     (unwind-protect
         (progn
           (dolist (file ,files)
             (with-temp-file
                 (expand-file-name (car file) szum-solve-tests--workspace)
               (insert (cdr file))))
           ,@body)
       (szum-solve-tests--cleanup szum-solve-tests--workspace))))

(defmacro szum-solve-tests--with-transport (transport &rest body)
  "Run BODY with the HTTP transport stub TRANSPORT and a fake secret."
  (declare (indent 1))
  `(progn
     (szum-test-reset)
     (setq szum-solve-tests--callbacks nil)
     (cl-letf (((symbol-function 'szum-llm-require-secret)
                (lambda (_name) "test-key"))
               (szum-llm-http-function ,transport))
       ,@body)))

(defun szum-solve-tests--capturing-transport ()
  "Return a transport that records requests and defers every reply.

Each success callback is pushed onto `szum-solve-tests--callbacks' instead of
being called, so a test can inspect the request and deliver a reply later."
  (lambda (_url _headers body on-success _on-error)
    (setq szum-test-transport-count (1+ szum-test-transport-count))
    (setq szum-test-requests
          (append szum-test-requests
                  (list (szum-llm-parse-json
                         (decode-coding-string body 'utf-8)))))
    (push on-success szum-solve-tests--callbacks)))

(defun szum-solve-tests--deliver (reply)
  "Deliver REPLY to the newest captured success callback."
  (funcall (car szum-solve-tests--callbacks)
           200 (szum-test-response-body 'anthropic reply)))

(defun szum-solve-tests--system (request)
  "Return the system prompt of REQUEST."
  (or (alist-get 'system request)
      (alist-get 'content (car (alist-get 'messages request)))))

(defun szum-solve-tests--user (request)
  "Return the user message of REQUEST for either wire format."
  (alist-get 'content (car (last (alist-get 'messages request)))))

(defun szum-solve-tests--draft ()
  "Return the draft buffer a request created, or nil."
  (get-buffer "*szum draft*"))

(defun szum-solve-tests--result-text ()
  "Return the text of the shared result buffer, or nil when absent."
  (let ((buffer (get-buffer "*szum-transform result*")))
    (and buffer
         (with-current-buffer buffer
           (buffer-string)))))

(defun szum-solve-tests--should-report (expected)
  "Assert the last message reports EXPECTED solve clauses."
  (should (equal (or szum-test-last-message "")
                 (concat "szum-solve: " expected))))

(defun szum-solve-tests--buffer-text (buffer)
  "Return the whole text of BUFFER."
  (with-current-buffer buffer
    (buffer-substring-no-properties (point-min) (point-max))))

(defun szum-solve-tests--file-text (file)
  "Return the current text of FILE on disk."
  (with-temp-buffer
    (insert-file-contents file)
    (buffer-string)))

;;; Constitution and prompt cleanup

(ert-deftest szum-solve-test-constitution-and-prompt-cleanup ()
  ;; The shared draft preamble drops the text-reply headers paragraph and the
  ;; refine/fill wording moved into the edit grammar; solve concatenates the
  ;; shared draft format with its own addendum; the hole marker is szumHole.
  (should (equal szum-instruments-solve-constitution
                 (concat szum-instruments--draft-format
                         "\n\n"
                         szum-instruments--solve-grammar)))
  (should-not (string-match-p "Text reply headers"
                              szum-instruments--draft-format))
  (should-not (string-match-p "largest line a goal edit may address"
                              szum-instruments--draft-format))
  (should (string-match-p "gives the fragment's line count"
                          szum-instruments--draft-format))
  (should (string-match-p "Context fragments are READ-ONLY"
                          szum-instruments--draft-format))
  (should (string-match-p "Text reply headers use the same shape"
                          szum-instruments--edit-grammar))
  (should (string-match-p "\"edits\" is an array of edits"
                          szum-instruments--edit-grammar))
  (should (string-match-p "replace and insert need at least one line"
                          szum-instruments--edit-grammar))
  (let ((text szum-instruments-solve-constitution))
    (should (string-match-p
             "Solve request: generate code for the numbered goals in the user message"
             text))
    (should (string-match-p "Goal blocks\\." text))
    (should (string-match-p "Targets\\." text))
    (should (string-match-p "\"results\"" text))
    (should (string-match-p "\"decompose\"" text))
    (should (string-match-p "\"szumDenial\"" text))
    (should (string-match-p "A missing, duplicate, extra or\\s-+unknown target"
                            text))
    ;; Trailing blank separators and the whole-pin behavior.
    (should (string-match-p "In a marked\\s-+pin" text))
    (should (string-match-p "separators left in place" text))
    (should (string-match-p
             "through the last non-blank line and leave them" text))
    (should (string-match-p "inserts a blank line" text))
    (should (string-match-p "\"Fix: <fix>\" line" text))
    (should (string-match-p "before them" text))
    (should (string-match-p "On a whole-pin target" text))
    (should (string-match-p "appends the denial" text))
    (should-not (string-match-p "Replace the entire target block" text))
    (should-not (string-match-p
                 "The tool leaves the original text and appends" text))
    ;; Reason and fix are non-blank, and output lines cannot be markers.
    (should (string-match-p "single-line strings, non-blank when present"
                            text))
    (should-not (string-match-p "non-empty" text))
    (should (string-match-p "specs, reason or fix" text))
    ;; In one pin, code targets must precede decompose targets.
    (should (string-match-p "Results may be in any order" text))
    (should (string-match-p "by target line order" text))
    (should (string-match-p "every\\s-+\"code\"" text))
    (should (string-match-p "target must precede every \"decompose\" target"
                            text))
    (should (string-match-p "refuses the whole reply" text))
    (should (string-match-p "Answer every target" text))
    (should (string-match-p "solve the pin in separate requests" text))
    (should-not (string-match-p "even last" text))
    (should-not (string-match-p "\"edits\"" text)))
  (should (string-match-p "szumHole"
                          szum-instruments-refine-constitution))
  (should-not (string-match-p "szum-hole"
                              szum-instruments-refine-constitution))
  (should (eq (szum-instruments--constitution-for 'refine)
              szum-instruments-refine-constitution))
  (should (eq (szum-instruments--constitution-for 'fill)
              szum-instruments-fill-constitution))
  (should (eq (szum-instruments--constitution-for 'consult)
              szum-instruments-consult-constitution))
  (should (eq (szum-instruments--constitution-for 'solve)
              szum-instruments-solve-constitution))
  (should-error (szum-instruments--constitution-for 'unknown)
                :type 'user-error)
  (should (equal (cdr (assq 'solve szum-instruments--expansion-factors))
                 2.0)))

;;; Target list construction

(ert-deftest szum-solve-test-target-list-orders-pins-and-skips-denied ()
  ;; Targets number active goals in ascending pin id order and line order;
  ;; a markerless pin contributes one whole target and denied blocks are
  ;; skipped.
  (szum-solve-tests--with-workspace
      '(("main.el" . "whole goal\npreamble\nszumSpec\nalpha\nszumSpec\nbeta\nszumDenial\nszumSpec\ngamma\n"))
    (let ((buffer (szum-solve-tests--open)))
      (unwind-protect
          (with-current-buffer buffer
            (let* ((whole (szum-solve-tests--add-pin 'goal 1))
                   (marked (szum-solve-tests--add-region-pin 'goal 2 9))
                   (whole-id (szum-pin-id whole))
                   (marked-id (szum-pin-id marked))
                   (render (szum-draft-build 'solve (list whole-id marked-id)))
                   (targets (szum-instruments--solve-targets
                             render (list marked-id whole-id))))
              (should (equal targets
                             (list (list :number 1 :pin whole-id
                                         :line nil :kind 'whole)
                                   (list :number 2 :pin marked-id
                                         :line 2 :kind 'spec)
                                   (list :number 3 :pin marked-id
                                         :line 7 :kind 'spec))))
              (should (equal (szum-instruments--request-body
                              'solve
                              (list whole-id marked-id)
                              targets)
                             (format "Request: solve.\nTargets:\n1. pin %d, whole pin\n2. pin %d, szumSpec line 2\n3. pin %d, szumSpec line 7"
                                     whole-id marked-id marked-id)))))
        (set-buffer-modified-p nil)))))

;;; Whole-pin solve

(ert-deftest szum-solve-test-prompt-and-whole-pin-code ()
  ;; A markerless goal pin is one whole-pin target; a code result replaces it,
  ;; converts the pin to context, refreshes the draft and reports the result.
  (szum-solve-tests--with-workspace
      '(("main.el" . "CONTEXT read-only\nDEFINE goal body\n"))
    (let ((buffer (szum-solve-tests--open))
          (file (szum-solve-tests--file)))
      (unwind-protect
          (with-current-buffer buffer
            (let* ((context (szum-solve-tests--add-pin 'context 1))
                   (goal (szum-solve-tests--add-pin 'goal 2))
                   (goal-id (szum-pin-id goal)))
              (should (eq (szum-pin-kind context) 'context))
              (szum-solve-tests--with-transport
               (szum-solve-tests--capturing-transport)
               (szum-test-with-messages
                 (szum-instruments-send 'solve goal-id "opus-5.5" "high"))
               (should (= 1 szum-test-transport-count))
               (let* ((request (car (last szum-test-requests)))
                      (user (szum-solve-tests--user request)))
                 (should (equal (szum-solve-tests--system request)
                                szum-instruments-solve-constitution))
                 (should (string-suffix-p
                          (format "Request: solve.\nTargets:\n1. pin %d, whole pin"
                                  goal-id)
                          user))
                 (should (string-match-p "CONTEXT read-only" user))
                 (should (string-match-p "DEFINE goal body" user)))
               (let ((draft (szum-solve-tests--draft)))
                 (should draft)
                 (should (equal (buffer-local-value 'szum-draft--request draft)
                                (cons 'solve (list goal-id))))
                 (should (equal (buffer-local-value 'szum-draft--model draft)
                                "opus-5.5"))
                 (should (equal (buffer-local-value 'szum-draft--reasoning draft)
                                "high"))
                 (szum-test-with-messages
                   (szum-solve-tests--deliver
                    "{\"results\":[{\"goal\":1,\"action\":\"code\",\"lines\":[\"DEFINE solved body\"]}]}")
                   (should (equal (buffer-string)
                                  "CONTEXT read-only\nDEFINE solved body\n"))
                   (should (eq (szum-pin-kind (szum-pinboard-find goal-id))
                               'context))
                   (should (equal (szum-solve-tests--file-text file)
                                  "CONTEXT read-only\nDEFINE goal body\n"))
                   (with-current-buffer draft
                     (should (string-match-p
                              (format "@@ szum pin %d context" goal-id)
                              (buffer-string)))
                     (should-not (string-match-p
                                  (format "@@ szum pin %d goal" goal-id)
                                  (buffer-string)))
                     (should (string-match-p "DEFINE solved body"
                                             (buffer-string))))
                   (szum-solve-tests--should-report "solved 1")))))
        (set-buffer-modified-p nil))))))

;;; Decompose and deny

(ert-deftest szum-solve-test-decompose-keeps-goal-pin ()
  ;; A marked goal pin contributes its active szumSpec blocks as targets; a
  ;; decompose result replaces a block with new child spec blocks and the pin
  ;; stays a goal.
  (szum-solve-tests--with-workspace
      '(("main.el" . "preamble\nszumSpec\ngoal one\n"))
    (let ((buffer (szum-solve-tests--open)))
      (unwind-protect
          (with-current-buffer buffer
            (let* ((goal (szum-solve-tests--add-region-pin 'goal 1 3))
                   (goal-id (szum-pin-id goal)))
              (szum-solve-tests--with-transport
               (szum-solve-tests--capturing-transport)
               (szum-test-with-messages
                 (szum-instruments-send 'solve goal-id "opus-5.5" "high"))
               (let ((user (szum-solve-tests--user
                            (car (last szum-test-requests)))))
                 (should (string-suffix-p
                          (format "Request: solve.\nTargets:\n1. pin %d, szumSpec line 2"
                                  goal-id)
                          user)))
               (szum-test-with-messages
                 (szum-solve-tests--deliver
                  "{\"results\":[{\"goal\":1,\"action\":\"decompose\",\"specs\":[[\"child one\"],[\"child two\"]]}]}")
                 (should (eq (szum-pin-kind (szum-pinboard-find goal-id))
                             'goal))
                 (let* ((text (buffer-string))
                        (blocks (szum-spec-active-blocks text)))
                   (should (string-prefix-p "preamble" text))
                   (should-not (string-match-p "goal one" text))
                   (should (string-match-p "child one" text))
                   (should (string-match-p "child two" text))
                   (should (= 2 (length blocks)))
                   (should (equal (mapcar (lambda (block)
                                            (plist-get block :kind))
                                          blocks)
                                  '(spec spec)))
                   (should (= 2 (plist-get (car blocks) :line)))
                   (should (> (plist-get (cadr blocks) :line)
                              (plist-get (car blocks) :line))))
                 (let ((draft (szum-solve-tests--draft)))
                   (with-current-buffer draft
                     (should (string-match-p
                              (format "@@ szum pin %d goal" goal-id)
                              (buffer-string)))
                     (should (string-match-p "child one" (buffer-string)))
                     (should (string-match-p "child two" (buffer-string)))))
                 (szum-solve-tests--should-report
                  "decomposed 1 into 2 subgoals")))))
        (set-buffer-modified-p nil)))))

(ert-deftest szum-solve-test-deny-preserves-text-and-converts ()
  ;; A deny result keeps the target block's original text, appends a
  ;; szumDenial marker, and converts the pin to context because no active goal
  ;; remains.
  (szum-solve-tests--with-workspace
      '(("main.el" . "DEFINE goal body\n"))
    (let ((buffer (szum-solve-tests--open)))
      (unwind-protect
          (with-current-buffer buffer
            (let* ((goal (szum-solve-tests--add-pin 'goal 1))
                   (goal-id (szum-pin-id goal)))
              (szum-solve-tests--with-transport
               (szum-solve-tests--capturing-transport)
               (szum-instruments-send 'solve goal-id "opus-5.5" "high")
               (szum-test-with-messages
                 (szum-solve-tests--deliver
                  "{\"results\":[{\"goal\":1,\"action\":\"deny\",\"reason\":\"conflicts with the context\",\"fix\":\"drop the context pin\"}]}")
                 (let ((text (buffer-string)))
                   (should (string-prefix-p "DEFINE goal body" text))
                   (should (member "szumDenial" (split-string text "\n")))
                   (should (string-match-p "conflicts with the context" text))
                   (should (string-match-p "Fix: drop the context pin" text))
                   (should-not (szum-spec-active-blocks
                                (szum-pin-text (szum-pinboard-find goal-id)))))
                 (should (eq (szum-pin-kind (szum-pinboard-find goal-id))
                             'context))
                 (let ((draft (szum-solve-tests--draft)))
                   (with-current-buffer draft
                     (should (string-match-p
                              (format "@@ szum pin %d context" goal-id)
                              (buffer-string)))
                     (should (string-match-p "DEFINE goal body"
                                             (buffer-string)))))
                 (szum-solve-tests--should-report "denied 1")))))
        (set-buffer-modified-p nil)))))

;;; Mixed and multi-buffer requests

(ert-deftest szum-solve-test-mixed-targets-keeps-active-children ()
  ;; One pin with two active blocks receives both a code and a decompose
  ;; result, given out of order; the code block disappears, the decomposed
  ;; blocks remain active and the pin stays a goal.
  (szum-solve-tests--with-workspace
      '(("main.el" . "preamble\nszumSpec\ngoal one\nszumSpec\ngoal two\n"))
    (let ((buffer (szum-solve-tests--open)))
      (unwind-protect
          (with-current-buffer buffer
            (let* ((goal (szum-solve-tests--add-region-pin 'goal 1 5))
                   (goal-id (szum-pin-id goal)))
              (szum-solve-tests--with-transport
               (szum-solve-tests--capturing-transport)
               (szum-instruments-send 'solve goal-id "opus-5.5" "high")
               (let ((user (szum-solve-tests--user
                            (car (last szum-test-requests)))))
                 (should (string-suffix-p
                          (format "Request: solve.\nTargets:\n1. pin %d, szumSpec line 2\n2. pin %d, szumSpec line 4"
                                  goal-id goal-id)
                          user)))
               (szum-test-with-messages
                 (szum-solve-tests--deliver
                  "{\"results\":[{\"goal\":2,\"action\":\"decompose\",\"specs\":[[\"second a\"],[\"second b\"]]},{\"goal\":1,\"action\":\"code\",\"lines\":[\"first code\"]}]}")
                 (should (eq (szum-pin-kind (szum-pinboard-find goal-id))
                             'goal))
                 (let* ((text (buffer-string))
                        (blocks (szum-spec-active-blocks text)))
                   (should (string-prefix-p "preamble" text))
                   (should-not (string-match-p "goal one" text))
                   (should-not (string-match-p "goal two" text))
                   (should (string-match-p "first code" text))
                   (should (string-match-p "second a" text))
                   (should (string-match-p "second b" text))
                   (should (= 2 (length blocks)))
                   (should (equal (mapcar (lambda (block)
                                            (plist-get block :kind))
                                          blocks)
                                  '(spec spec))))
                 (let ((draft (szum-solve-tests--draft)))
                   (with-current-buffer draft
                     (should (string-match-p
                              (format "@@ szum pin %d goal" goal-id)
                              (buffer-string)))
                     (should (string-match-p "first code" (buffer-string)))
                     (should (string-match-p "second a" (buffer-string)))))
                 (szum-solve-tests--should-report
                  "solved 1, decomposed 1 into 2 subgoals")))))
        (set-buffer-modified-p nil)))))

(ert-deftest szum-solve-test-code-after-decompose-refused-whole ()
  ;; A code result for a target after a decomposed target in the same pin
  ;; refuses the whole reply: no partial edits, the pin stays a goal, and the
  ;; message reports the ordering error.
  (szum-solve-tests--with-workspace
      '(("main.el" . "preamble\nszumSpec\ngoal one\nszumSpec\ngoal two\n"))
    (let ((buffer (szum-solve-tests--open)))
      (unwind-protect
          (with-current-buffer buffer
            (let* ((goal (szum-solve-tests--add-region-pin 'goal 1 5))
                   (goal-id (szum-pin-id goal))
                   (before (buffer-string)))
              (szum-solve-tests--with-transport
               (szum-solve-tests--capturing-transport)
               (szum-instruments-send 'solve goal-id "opus-5.5" "high")
               (szum-test-with-messages
                 (szum-solve-tests--deliver
                  "{\"results\":[{\"goal\":1,\"action\":\"decompose\",\"specs\":[[\"first a\"],[\"first b\"]]},{\"goal\":2,\"action\":\"code\",\"lines\":[\"second code\"]}]}")
                 (should (equal (buffer-string) before))
                 (should (eq (szum-pin-kind (szum-pinboard-find goal-id))
                             'goal))
                 (should (= 2 (length (szum-spec-active-blocks
                                       (buffer-string)))))
                 (let ((message (or szum-test-last-message "")))
                   (should (string-match-p "could not apply" message))
                   (should (string-match-p "szum-patch:" message))
                   (should (string-match-p "code" message))
                   (should (string-match-p "decompose" message)))
                 (let ((result (szum-solve-tests--result-text)))
                   (should result)
                   (should (string-match-p "first a" result))
                   (should (string-match-p "second code" result)))
                 (let ((draft (szum-solve-tests--draft)))
                   (should draft)
                   (with-current-buffer draft
                     (should (string-match-p "goal one" (buffer-string)))
                     (should (string-match-p "goal two" (buffer-string))))))))
        (set-buffer-modified-p nil))))))

(ert-deftest szum-solve-test-multiple-pins-buffers-and-numbering ()
  ;; Targets are numbered across pins in ascending id order and blocks in line
  ;; order; results apply to their own buffers, a denied block stays in place,
  ;; and each pin converts to context only when no active goal remains.
  (szum-solve-tests--with-workspace
      '(("main.el" . "CONTEXT read-only\nDEFINE goal body\n")
        ("other.el" . "preamble\nszumSpec\nalpha goal\nszumSpec\nbeta goal\nszumDenial\nszumSpec\ngamma goal\n"))
    (let ((main (szum-solve-tests--open "main.el"))
          (other (szum-solve-tests--open "other.el"))
          (main-file (szum-solve-tests--file "main.el"))
          (other-file (szum-solve-tests--file "other.el")))
      (unwind-protect
          (progn
            (let (goal-id main-goal-id)
              (with-current-buffer main
                (szum-solve-tests--add-pin 'context 1)
                (setq main-goal-id (szum-pin-id
                                    (szum-solve-tests--add-pin 'goal 2))))
              (with-current-buffer other
                (setq goal-id (szum-pin-id
                               (szum-solve-tests--add-region-pin 'goal 1 8))))
              (szum-solve-tests--with-transport
               (szum-solve-tests--capturing-transport)
               (with-current-buffer main
                 (szum-instruments-send 'solve (list goal-id main-goal-id)
                                        "opus-5.5" "high"))
               (let ((user (szum-solve-tests--user
                            (car (last szum-test-requests)))))
                 (should (string-suffix-p
                          (format "Request: solve.\nTargets:\n1. pin %d, whole pin\n2. pin %d, szumSpec line 2\n3. pin %d, szumSpec line 7"
                                  main-goal-id goal-id goal-id)
                          user)))
               (szum-test-with-messages
                 (szum-solve-tests--deliver
                  (format "{\"results\":[{\"goal\":1,\"action\":\"code\",\"lines\":[\"DEFINE main solved\"]},{\"goal\":2,\"action\":\"decompose\",\"specs\":[[\"alpha a\"],[\"alpha b\"]]},{\"goal\":3,\"action\":\"deny\",\"reason\":\"gamma conflicts\",\"fix\":\"drop gamma\"}]}"))
                 (should (equal (szum-solve-tests--buffer-text main)
                                "CONTEXT read-only\nDEFINE main solved\n"))
                 (let ((other-text (szum-solve-tests--buffer-text other)))
                   (should (string-prefix-p "preamble" other-text))
                   (should-not (string-match-p "alpha goal" other-text))
                   (should (string-match-p "gamma goal" other-text))
                   (should (string-match-p "alpha a" other-text))
                   (should (string-match-p "alpha b" other-text))
                   (should (string-match-p "beta goal" other-text))
                   (should (>= (cl-count-if
                                (lambda (line) (string= line "szumDenial"))
                                (split-string other-text "\n"))
                               2)))
                 (should (eq (szum-pin-kind (szum-pinboard-find main-goal-id))
                             'context))
                 (should (eq (szum-pin-kind (szum-pinboard-find goal-id))
                             'goal))
                 (let ((other-text (szum-solve-tests--buffer-text other)))
                   (should (= 2 (length (szum-spec-active-blocks other-text)))))
                 (should (equal (szum-solve-tests--file-text main-file)
                                "CONTEXT read-only\nDEFINE goal body\n"))
                 (should (equal (szum-solve-tests--file-text other-file)
                                "preamble\nszumSpec\nalpha goal\nszumSpec\nbeta goal\nszumDenial\nszumSpec\ngamma goal\n"))
                 (let ((draft (szum-solve-tests--draft)))
                   (with-current-buffer draft
                     (should (string-match-p
                              (format "@@ szum pin %d context" main-goal-id)
                              (buffer-string)))
                     (should (string-match-p
                              (format "@@ szum pin %d goal" goal-id)
                              (buffer-string)))
                     (should (string-match-p "DEFINE main solved"
                                             (buffer-string)))
                     (should (string-match-p "alpha a" (buffer-string)))))
                 (szum-solve-tests--should-report
                  "solved 1, decomposed 1 into 2 subgoals, denied 1"))))
            (set-buffer-modified-p nil))
        (dolist (buffer (list main other))
          (when (buffer-live-p buffer)
            (with-current-buffer buffer (set-buffer-modified-p nil))))))))

;;; Target selection and validation

(ert-deftest szum-solve-test-cu-skips-goals-without-active-goals ()
  ;; C-u names every goal pin then keeps only pins with an active goal,
  ;; messaging each skipped pin; only the surviving pins are targets.
  (szum-solve-tests--with-workspace
      '(("main.el" . "whole active\nszumSpec\ndenied goal\nszumDenial\npreamble\nszumSpec\nanother active\ndenied whole\nszumDenial\n"))
    (let ((buffer (szum-solve-tests--open)))
      (unwind-protect
          (with-current-buffer buffer
            (let* ((active (szum-solve-tests--add-region-pin 'goal 1 1))
                   (denied (szum-solve-tests--add-region-pin 'goal 2 4))
                   (marked (szum-solve-tests--add-region-pin 'goal 5 7))
                   (denied-whole (szum-solve-tests--add-region-pin 'goal 8 9))
                   (active-id (szum-pin-id active))
                   (denied-id (szum-pin-id denied))
                   (marked-id (szum-pin-id marked))
                   (denied-whole-id (szum-pin-id denied-whole)))
              (szum-solve-tests--with-transport
               (szum-solve-tests--capturing-transport)
               (cl-letf (((symbol-function 'szum-llm-select-model)
                          (lambda (&optional _prompt) "deepseek-flash")))
                 (szum-test-with-messages
                   (let ((current-prefix-arg '(4)))
                     (call-interactively #'szum-solve))))
               (should (= 1 szum-test-transport-count))
               (let ((user (szum-solve-tests--user
                            (car (last szum-test-requests)))))
                 (should (string-suffix-p
                          (format "Request: solve.\nTargets:\n1. pin %d, whole pin\n2. pin %d, szumSpec line 2"
                                  active-id marked-id)
                          user)))
               (dolist (skipped (list denied-id denied-whole-id))
                 (should (cl-some
                          (lambda (message)
                            (string-match-p
                             (format "szum-solve: skipping goal pin %d: no active goals"
                                     skipped)
                             message))
                          szum-test-messages)))
               (let ((draft (szum-solve-tests--draft)))
                 (should draft)
                 (should (equal (buffer-local-value 'szum-draft--request draft)
                                (cons 'solve (list active-id marked-id))))
                 (with-current-buffer draft
                   (szum-transform-cancel))))))
        (set-buffer-modified-p nil)))))

(ert-deftest szum-solve-test-cu-cu-selects-multiple-pins ()
  ;; Two prefix arguments select pins with completion; the chosen pins are
  ;; sorted by id and numbered as targets.
  (szum-solve-tests--with-workspace
      '(("main.el" . "GOAL one\nGOAL two\n"))
    (let ((buffer (szum-solve-tests--open)))
      (unwind-protect
          (with-current-buffer buffer
            (let* ((one (szum-solve-tests--add-pin 'goal 1))
                   (two (szum-solve-tests--add-pin 'goal 2))
                   (one-id (szum-pin-id one))
                   (two-id (szum-pin-id two)))
              (szum-solve-tests--with-transport
               (szum-solve-tests--capturing-transport)
               (cl-letf (((symbol-function 'szum-llm-select-model)
                          (lambda (&optional _prompt) "deepseek-flash"))
                         ((symbol-function 'completing-read-multiple)
                          (lambda (&rest _)
                            (mapcar
                             (lambda (id)
                               (replace-regexp-in-string
                                "," ";"
                                (szum-pinboard-description
                                 (szum-pinboard-find id))))
                             (list two-id one-id)))))
                 (let ((current-prefix-arg '(16)))
                   (call-interactively #'szum-solve)))
               (should (= 1 szum-test-transport-count))
               (let ((user (szum-solve-tests--user
                            (car (last szum-test-requests)))))
                 (should (string-suffix-p
                          (format "Request: solve.\nTargets:\n1. pin %d, whole pin\n2. pin %d, whole pin"
                                  one-id two-id)
                          user)))
               (let ((draft (szum-solve-tests--draft)))
                 (should draft)
                 (should (equal (buffer-local-value 'szum-draft--request draft)
                                (cons 'solve (list one-id two-id))))
                 (with-current-buffer draft
                   (szum-transform-cancel))))))
        (set-buffer-modified-p nil)))))

(ert-deftest szum-solve-test-cu-cu-refuses-inactive-pin ()
  ;; C-u C-u still validates every selected goal pin: selecting an inactive
  ;; goal pin alongside an active one refuses the request before any send.
  (szum-solve-tests--with-workspace
      '(("main.el" . "active goal\ndead goal\nszumDenial\n"))
    (let ((buffer (szum-solve-tests--open)))
      (unwind-protect
          (with-current-buffer buffer
            (let* ((active (szum-solve-tests--add-pin 'goal 1))
                   (inactive (szum-solve-tests--add-region-pin 'goal 2 3))
                   (active-id (szum-pin-id active))
                   (inactive-id (szum-pin-id inactive))
                   (before (buffer-string)))
              (szum-solve-tests--with-transport
               (szum-solve-tests--capturing-transport)
               (cl-letf (((symbol-function 'szum-llm-select-model)
                          (lambda (&optional _prompt) "deepseek-flash"))
                         ((symbol-function 'completing-read-multiple)
                          (lambda (&rest _)
                            (mapcar
                             (lambda (id)
                               (replace-regexp-in-string
                                "," ";"
                                (szum-pinboard-description
                                 (szum-pinboard-find id))))
                             (list active-id inactive-id)))))
                 (let ((error
                        (let ((current-prefix-arg '(16)))
                          (should-error (call-interactively #'szum-solve)
                                        :type 'user-error))))
                   (should (equal (cadr error)
                                  (format "szum-instruments: pin %d (goal) main.el:2-3 has no active goal"
                                          inactive-id))))
                 (should (= 0 szum-test-transport-count))
                 (should-not (szum-solve-tests--draft))
                 (should (equal (buffer-string) before))))))
        (set-buffer-modified-p nil)))))

(ert-deftest szum-solve-test-interactive-at-point-selects-pin ()
  ;; Without a prefix the interactive command resolves the goal pin at point
  ;; before prompting for the model.
  (szum-solve-tests--with-workspace
      '(("main.el" . "GOAL one\nGOAL two\n"))
    (let ((buffer (szum-solve-tests--open)))
      (unwind-protect
          (with-current-buffer buffer
            (szum-solve-tests--add-pin 'goal 1)
            (let* ((two (szum-solve-tests--add-pin 'goal 2))
                   (two-id (szum-pin-id two)))
              (goto-char (szum-pin-start two))
              (szum-solve-tests--with-transport
               (szum-solve-tests--capturing-transport)
               (cl-letf (((symbol-function 'szum-llm-select-model)
                          (lambda (&optional _prompt) "deepseek-flash")))
                 (call-interactively #'szum-solve))
               (should (= 1 szum-test-transport-count))
               (let ((user (szum-solve-tests--user
                            (car (last szum-test-requests)))))
                 (should (string-suffix-p
                          (format "Request: solve.\nTargets:\n1. pin %d, whole pin"
                                  two-id)
                          user)))
               (let ((draft (szum-solve-tests--draft)))
                 (should draft)
                 (should (equal (buffer-local-value 'szum-draft--request draft)
                                (cons 'solve (list two-id))))
                 (with-current-buffer draft
                   (szum-transform-cancel))))))
        (set-buffer-modified-p nil)))))

(ert-deftest szum-solve-test-no-active-goal-refused ()
  ;; A selected pin with no active goal signals a user-error naming it before
  ;; any draft is created or request sent; C-u with no active goal signals too.
  (szum-solve-tests--with-workspace
      '(("main.el" . "dead goal\nszumDenial\n"))
    (let ((buffer (szum-solve-tests--open)))
      (unwind-protect
          (with-current-buffer buffer
            (let ((goal (szum-solve-tests--add-region-pin 'goal 1 2)))
              (szum-solve-tests--with-transport
               (szum-solve-tests--capturing-transport)
               (let ((error (should-error
                             (szum-solve (szum-pin-id goal) "deepseek-flash")
                             :type 'user-error)))
                 (should (equal (cadr error)
                                (format "szum-instruments: pin %d (goal) main.el:1-2 has no active goal"
                                        (szum-pin-id goal)))))
               (should (= 0 szum-test-transport-count))
               (should-not (szum-solve-tests--draft))
               (cl-letf (((symbol-function 'szum-llm-select-model)
                          (lambda (&optional _prompt) "deepseek-flash")))
                 (let ((error
                        (szum-test-with-messages
                          (let ((current-prefix-arg '(4)))
                            (should-error (call-interactively #'szum-solve)
                                          :type 'user-error)))))
                   (should (equal (cadr error)
                                  "szum-solve: no goal pin with an active goal"))
                   (should (cl-some
                            (lambda (message)
                              (string-match-p
                               "szum-solve: skipping goal pin .*: no active goals"
                               message))
                             szum-test-messages)))))))
        (set-buffer-modified-p nil)))))

(ert-deftest szum-solve-test-mid-line-pin-refused ()
  ;; A solve target pin must span whole lines: a pin starting or ending
  ;; mid-line is refused before any request and leaves the buffer untouched.
  (szum-solve-tests--with-workspace
      '(("main.el" . "abcdefghij\nklmnopqrst\n"))
    (let ((buffer (szum-solve-tests--open)))
      (unwind-protect
          (with-current-buffer buffer
            (let* ((before (buffer-string))
                   (line1-end (save-excursion
                                (goto-char (point-min))
                                (line-end-position)))
                   (line2-start (save-excursion
                                  (goto-char (point-min))
                                  (forward-line 1)
                                  (point)))
                   (line2-end (save-excursion
                                (goto-char (point-min))
                                (forward-line 1)
                                (line-end-position)))
                   (mid-start (szum-pinboard-add
                               'goal (+ (point-min) 2) line1-end))
                   (mid-end (szum-pinboard-add
                             'goal line2-start (- line2-end 2))))
              (szum-solve-tests--with-transport
               (szum-solve-tests--capturing-transport)
               (let ((error (should-error
                             (szum-solve (szum-pin-id mid-start)
                                         "deepseek-flash")
                             :type 'user-error)))
                 (should (equal (cadr error)
                                (format "szum-instruments: pin %d (goal) main.el:1-1 must span whole lines to be solved"
                                        (szum-pin-id mid-start)))))
               (let ((error (should-error
                             (szum-solve (szum-pin-id mid-end)
                                         "deepseek-flash")
                             :type 'user-error)))
                 (should (equal (cadr error)
                                (format "szum-instruments: pin %d (goal) main.el:2-2 must span whole lines to be solved"
                                        (szum-pin-id mid-end)))))
               (should (= 0 szum-test-transport-count))
               (should-not (szum-solve-tests--draft))
               (should (equal (buffer-string) before)))))
        (set-buffer-modified-p nil))))
  ;; A raw CRLF pin ending after CR but before LF is also misaligned.
  (szum-solve-tests--with-workspace
      '(("main.el" . "goal one\r\nrest\r\n"))
    (let ((buffer (szum-solve-tests--open "main.el" t)))
      (unwind-protect
          (with-current-buffer buffer
            (let* ((before (buffer-string))
                   (pin (szum-pinboard-add 'goal (point-min)
                                           (line-end-position))))
              (szum-solve-tests--with-transport
               (szum-solve-tests--capturing-transport)
               (let ((error (should-error
                             (szum-solve (szum-pin-id pin) "deepseek-flash")
                             :type 'user-error)))
                 (should (string-match-p "must span whole lines to be solved"
                                         (cadr error))))
               (should (= 0 szum-test-transport-count))
               (should-not (szum-solve-tests--draft))
               (should (equal (buffer-string) before)))))
        (set-buffer-modified-p nil)))))

(ert-deftest szum-solve-test-line-end-and-eof-pins-accepted ()
  ;; Pins ending before the line terminator or at EOF span whole lines and are
  ;; accepted as solve targets.
  (szum-solve-tests--with-workspace
      '(("main.el" . "one\ntwo"))
    (let ((buffer (szum-solve-tests--open)))
      (unwind-protect
          (with-current-buffer buffer
            (let* ((first (szum-pinboard-add
                           'goal (point-min)
                           (save-excursion
                             (goto-char (point-min))
                             (line-end-position))))
                   (second (szum-pinboard-add
                            'goal
                            (save-excursion
                              (goto-char (point-min))
                              (forward-line 1)
                              (point))
                            (point-max))))
              (szum-solve-tests--with-transport
               (szum-solve-tests--capturing-transport)
               (szum-instruments-send
                'solve (list (szum-pin-id first) (szum-pin-id second))
                "deepseek-flash")
               (should (= 1 szum-test-transport-count))
               (let ((user (szum-solve-tests--user
                            (car (last szum-test-requests)))))
                 (should (string-suffix-p
                          (format "Request: solve.\nTargets:\n1. pin %d, whole pin\n2. pin %d, whole pin"
                                  (szum-pin-id first) (szum-pin-id second))
                          user)))
               (let ((draft (szum-solve-tests--draft)))
                 (should draft)
                 (with-current-buffer draft
                   (szum-transform-cancel))))))
        (set-buffer-modified-p nil)))))

(ert-deftest szum-solve-test-read-only-target-refused ()
  ;; A read-only goal buffer refuses a solve before rendering or sending.
  (szum-solve-tests--with-workspace
      '(("main.el" . "goal body\n"))
    (let ((buffer (szum-solve-tests--open)))
      (unwind-protect
          (with-current-buffer buffer
            (let ((goal (szum-solve-tests--add-pin 'goal 1)))
              (setq buffer-read-only t)
              (szum-solve-tests--with-transport
               (szum-solve-tests--capturing-transport)
               (let ((error (should-error
                             (szum-solve (szum-pin-id goal) "deepseek-flash")
                             :type 'user-error)))
                 (should (equal (cadr error)
                                (format "szum-instruments: pin %d (goal) main.el:1-1 is read-only"
                                        (szum-pin-id goal)))))
               (should (= 0 szum-test-transport-count))
               (should-not (szum-solve-tests--draft)))))
        (set-buffer-modified-p nil)))))

;;; Re-send revalidation

(ert-deftest szum-solve-test-send-revalidates-current-goals ()
  ;; `szum-send' re-prepares and re-runs the stored solve request; after the
  ;; first send is cancelled and a new goal block is added, the retry numbers
  ;; both active blocks.  Once every goal is solved and the pin becomes
  ;; context, another `szum-send' signals a user-error.
  (szum-solve-tests--with-workspace
      '(("main.el" . "preamble\nszumSpec\ngoal one\n"))
    (let ((buffer (szum-solve-tests--open)))
      (unwind-protect
          (with-current-buffer buffer
            (let* ((goal (szum-pinboard-add 'goal (point-min) (point-max)))
                   (goal-id (szum-pin-id goal)))
              (szum-solve-tests--with-transport
               (szum-solve-tests--capturing-transport)
               (szum-instruments-send 'solve goal-id "opus-5.5" "high")
               (should (= 1 szum-test-transport-count))
               (let ((draft (szum-solve-tests--draft)))
                 (should (equal (buffer-local-value 'szum-draft--request draft)
                                (cons 'solve (list goal-id))))
                 (with-current-buffer draft
                   (szum-transform-cancel)))
               ;; Add a second active goal block, then retry with `szum-send'.
               (goto-char (point-max))
               (insert "szumSpec\ngoal two\n")
               (szum-send)
               (should (= 2 szum-test-transport-count))
               (let ((user (szum-solve-tests--user
                            (car (last szum-test-requests)))))
                 (should (string-suffix-p
                          (format "Request: solve.\nTargets:\n1. pin %d, szumSpec line 2\n2. pin %d, szumSpec line 4"
                                  goal-id goal-id)
                          user)))
               ;; Solve both goals with code; no active goal remains.
               (szum-test-with-messages
                 (szum-solve-tests--deliver
                  "{\"results\":[{\"goal\":1,\"action\":\"code\",\"lines\":[\"first solved\"]},{\"goal\":2,\"action\":\"code\",\"lines\":[\"second solved\"]}]}")
                 (should (eq (szum-pin-kind (szum-pinboard-find goal-id))
                             'context))
                 (should-not (string-match-p "szumSpec" (buffer-string)))
                 (should (string-match-p "first solved" (buffer-string)))
                 (should (string-match-p "second solved" (buffer-string)))
                 (szum-solve-tests--should-report "solved 2"))
               ;; The stored solve request can no longer resolve its pin.
               (let ((error (should-error (szum-send) :type 'user-error)))
                 (should (string-match-p
                          "only goal pins take a request"
                          (cadr error))))
               (should (= 2 szum-test-transport-count)))))
        (set-buffer-modified-p nil)))))

(provide 'szum-solve-tests)
;;; szum-solve-tests.el ends here
