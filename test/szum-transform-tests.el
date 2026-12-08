;;; szum-transform-tests.el --- Tests for szum-transform  -*- lexical-binding: t; -*-

;;; Commentary:

;; Covers the runner lifecycle, stale and cancelled answers, the acceptable
;; gate, the atomic apply paths, normalisation and result display.  All
;; requests go through a stubbed transport, so no network access is needed.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'json)
(require 'szum-transform)

(defun szum-transform-tests--spec ()
  "Return a resolved spec for a legacy-format test model."
  (szum-llm-model-spec "deepseek-v4-pro"))

(defun szum-transform-tests--body (reply &optional stop)
  "Return an Anthropic Messages response body carrying REPLY and STOP."
  (json-encode `(("content" . ((("type" . "text") ("text" . ,reply))))
                 ("stop_reason" . ,(or stop "end_turn")))))

(defun szum-transform-tests--transport (reply &optional stop)
  "Return a transport stub yielding REPLY with STOP, default end_turn."
  (lambda (_url _headers _body on-success _on-error)
    (funcall on-success 200 (szum-transform-tests--body reply stop))))

(defmacro szum-transform-tests--with-transport (transport &rest body)
  "Run BODY with the model-choice and secret prompts stubbed.

TRANSPORT becomes the value of `szum-llm-http-function'."
  (declare (indent 1))
  `(cl-letf (((symbol-function 'szum-llm-require-secret)
              (lambda (_name) "test-key"))
             (szum-llm-http-function ,transport))
     ,@body))

(defun szum-transform-tests--task (command &optional apply)
  "Return a minimal task for COMMAND, optionally with apply function APPLY."
  (append (list :command command
                :spec (szum-transform-tests--spec)
                :system "SYS"
                :user "USER")
          (when apply (list :apply apply))))

(defun szum-transform-tests--clean-result-buffer ()
  "Kill the shared result buffer so a test starts without one."
  (let ((buffer (get-buffer "*szum-transform result*")))
    (when buffer (kill-buffer buffer))))

(defun szum-transform-tests--undo-one-step ()
  "Undo one undo boundary, as a single `undo' command would.
`undo' itself cannot be driven reliably from batch tests."
  (setq buffer-undo-list (primitive-undo 1 buffer-undo-list)))

(defun szum-transform-tests--activate-region (beg end)
  "Make BEG..END the active region."
  (goto-char end)
  (set-mark beg)
  (activate-mark))

;;; Target resolution

(ert-deftest szum-transform-test-region-or-buffer-region ()
  (with-temp-buffer
    (insert "abcdef")
    (szum-transform-tests--activate-region 2 4)
    (should (equal (szum-transform-region-or-buffer) '(2 4)))
    (should (equal (szum-transform-region "test-command") '(2 4)))))

(ert-deftest szum-transform-test-region-or-buffer-no-region ()
  (with-temp-buffer
    (insert "abcdef")
    (deactivate-mark)
    (should (equal (szum-transform-region-or-buffer)
                   (list (point-min) (point-max))))
    (should-error (szum-transform-region "test-command") :type 'user-error)))

;;; Success paths

(ert-deftest szum-transform-test-default-apply-replaces-and-undoes ()
  (with-temp-buffer
    (buffer-enable-undo)
    (insert "hello\n")
    (undo-boundary)
    (let ((before (buffer-string)))
      (szum-transform-tests--with-transport
       (szum-transform-tests--transport "```\nHELLO\n```\n")
       (should-not
        (szum-transform-run (point-min) (point-max)
                            (szum-transform-tests--task "test-command"))))
      (should (equal (buffer-string) "HELLO\n"))
      (should-not szum-transform--pending)
      (szum-transform-tests--undo-one-step)
      (should (equal (buffer-string) before)))))

(ert-deftest szum-transform-test-task-source-shapes-reply ()
  (with-temp-buffer
    (insert "hello\n")
    (let ((task (szum-transform-tests--task "test-command")))
      (setq task (plist-put task :source "source"))
      (szum-transform-tests--with-transport
       (szum-transform-tests--transport "```\nHELLO\n```")
       (szum-transform-run (point-min) (point-max) task)))
    ;; The reply takes the trailing-newline shape of :source, not the buffer.
    (should (equal (buffer-string) "HELLO"))))

(ert-deftest szum-transform-test-region-apply-leaves-outside-text ()
  (with-temp-buffer
    (buffer-enable-undo)
    (insert "PREFIX hello SUFFIX")
    (undo-boundary)
    (let ((suffix (copy-marker 15)))
      (szum-transform-tests--with-transport
       (szum-transform-tests--transport "HI")
       (szum-transform-run 8 13 (szum-transform-tests--task "test-command")))
      (should (equal (buffer-string) "PREFIX HI SUFFIX"))
      ;; Markers after the span shift by the size difference.
      (should (= (marker-position suffix) 12))
      (should-not szum-transform--pending))))

(ert-deftest szum-transform-test-apply-preserves-edge-whitespace ()
  ;; A region starting with a space keeps that space.
  (with-temp-buffer
    (insert "Hello world.")
    (szum-transform-tests--with-transport
     (szum-transform-tests--transport "world")
     (szum-transform-run 6 12 (szum-transform-tests--task "test-command")))
    (should (equal (buffer-string) "Hello world.")))
  ;; Leading blank lines and the final newline of a whole buffer survive, and
  ;; a stray leading newline from the model does not double them.
  (with-temp-buffer
    (insert "\n\nHello there\n")
    (szum-transform-tests--with-transport
     (szum-transform-tests--transport "\nHello there.\n")
     (szum-transform-run (point-min) (point-max)
                         (szum-transform-tests--task "test-command")))
    (should (equal (buffer-string) "\n\nHello there.\n")))
  ;; The whole whitespace class survives byte for byte, form feed included.
  (dolist (whitespace '("\f" "\v" "\f\v\n" "\f \v"))
    (should (equal (szum-transform-normalise
                    "Hi there." (concat whitespace "Hello there\n"))
                   (concat whitespace "Hi there.\n"))))
  ;; The class must not come from the syntax table: in major modes where a
  ;; newline has comment-ender syntax, `[[:space:]]' would not match it.
  (with-temp-buffer
    (emacs-lisp-mode)
    (should (equal (szum-transform-normalise "Hi there."
                                             "\n\nHello there\n")
                   "\n\nHi there.\n"))))

(ert-deftest szum-transform-test-apply-function-receives-raw-reply ()
  (with-temp-buffer
    (insert "source")
    (let (received)
      (szum-transform-tests--with-transport
       (szum-transform-tests--transport "raw reply")
       (szum-transform-run (point-min) (point-max)
                           (szum-transform-tests--task
                            "test-command"
                            (lambda (text) (setq received text)))))
      (should (equal received "raw reply"))
      (should (equal (buffer-string) "source"))
      (should-not szum-transform--pending))))

(ert-deftest szum-transform-test-apply-error-shows-result ()
  (with-temp-buffer
    (insert "source")
    (szum-transform-tests--clean-result-buffer)
    (szum-transform-tests--with-transport
     (szum-transform-tests--transport "raw reply")
     (szum-transform-run
      (point-min) (point-max)
      (szum-transform-tests--task "test-command"
                                  (lambda (_text) (error "cannot apply")))))
    (should (equal (buffer-string) "source"))
    (should-not szum-transform--pending)
    (let ((result (get-buffer "*szum-transform result*")))
      (should result)
      (with-current-buffer result
        (should (equal (buffer-string) "raw reply"))
        (should (string-match-p "could not apply" header-line-format))))))

(ert-deftest szum-transform-test-stale-tick-discards ()
  (with-temp-buffer
    (insert "source")
    (let (last-message)
      (szum-transform-tests--with-transport
       (lambda (_url _headers _body on-success _on-error)
         (insert "X")
         (funcall on-success 200 (szum-transform-tests--body "NEW")))
       (cl-letf (((symbol-function 'message)
                  (lambda (format-string &rest args)
                    (setq last-message (apply #'format format-string args)))))
         (szum-transform-run (point-min) (point-max)
                             (szum-transform-tests--task "test-command"))))
      (should (equal (buffer-string) "sourceX"))
      (should-not szum-transform--pending)
      (should (string-match-p "buffer changed" last-message)))))

;;; The acceptable gate

(defun szum-transform-tests--assert-not-applied (stop reason)
  "Run a request answering with STOP; assert it is shown for REASON."
  (with-temp-buffer
    (insert "source")
    (szum-transform-tests--clean-result-buffer)
    (szum-transform-tests--with-transport
     (szum-transform-tests--transport "REPLY" stop)
     (szum-transform-run (point-min) (point-max)
                         (szum-transform-tests--task "test-command")))
    (should (equal (buffer-string) "source"))
    (should-not szum-transform--pending)
    (let ((result (get-buffer "*szum-transform result*")))
      (should result)
      (with-current-buffer result
        (should (equal (buffer-string) "REPLY"))
        (should (string-match-p reason header-line-format))))))

(ert-deftest szum-transform-test-unacceptable-replies-not-applied ()
  (dolist (case '(("max_tokens" . "truncated at :max-tokens")
                  ("refusal" . "model refused")
                  ("tool_use" . "stop reason tool_use")))
    (szum-transform-tests--assert-not-applied (car case) (cdr case))))

;;; Synchronous refusals

(ert-deftest szum-transform-test-error-callback-keeps-buffer ()
  (with-temp-buffer
    (insert "source")
    (let (last-message)
      (szum-transform-tests--with-transport
       (lambda (_url _headers _body _on-success on-error)
         (funcall on-error "boom"))
       (cl-letf (((symbol-function 'message)
                  (lambda (format-string &rest args)
                    (setq last-message (apply #'format format-string args)))))
         (szum-transform-run (point-min) (point-max)
                             (szum-transform-tests--task "test-command"))))
      (should (equal (buffer-string) "source"))
      (should-not szum-transform--pending)
      (should (string-match-p "failed: boom" last-message)))))

(ert-deftest szum-transform-test-concurrent-request-refused ()
  (with-temp-buffer
    (insert "source")
    (setq szum-transform--pending "szum-comments")
    (should-error (szum-transform-run (point-min) (point-max)
                                      (szum-transform-tests--task
                                       "test-command"))
                  :type 'user-error)))

(ert-deftest szum-transform-test-blank-span-refused ()
  (with-temp-buffer
    (insert "   \n")
    (let ((requested nil))
      (szum-transform-tests--with-transport
       (lambda (&rest _) (setq requested t))
       (should-error (szum-transform-run (point-min) (point-max)
                                         (szum-transform-tests--task
                                          "test-command"))
                     :type 'user-error))
      (should-not requested))))

(ert-deftest szum-transform-test-read-only-refused ()
  (with-temp-buffer
    (insert "source")
    (setq buffer-read-only t)
    (let ((requested nil))
      (szum-transform-tests--with-transport
       (lambda (&rest _) (setq requested t))
       (should-error (szum-transform-run (point-min) (point-max)
                                         (szum-transform-tests--task
                                          "test-command"))
                     :type 'user-error))
      (should-not requested)
      (setq buffer-read-only nil))))

(ert-deftest szum-transform-test-task-needs-a-command ()
  (with-temp-buffer
    (insert "source")
    (should-error (szum-transform-run (point-min) (point-max)
                                      (list :spec (szum-transform-tests--spec)))
                  :type 'user-error)))

(ert-deftest szum-transform-test-missing-secret-clears-pending ()
  (with-temp-buffer
    (insert "source")
    (cl-letf (((symbol-function 'szum-llm-require-secret)
               (lambda (_name) (user-error "no secret"))))
      (should-error (szum-transform-run (point-min) (point-max)
                                        (szum-transform-tests--task
                                         "test-command"))
                    :type 'user-error))
    (should-not szum-transform--pending)))

;;; Cancel

(ert-deftest szum-transform-test-cancel-then-result-ignored ()
  (with-temp-buffer
    (insert "source")
    (let (saved-success)
      (szum-transform-tests--with-transport
       (lambda (_url _headers _body on-success _on-error)
         (setq saved-success on-success))
       (szum-transform-run (point-min) (point-max)
                           (szum-transform-tests--task "test-command")))
      (should szum-transform--pending)
      (szum-transform-cancel)
      (should-not szum-transform--pending)
      (funcall saved-success 200 (szum-transform-tests--body "NEW"))
      (should (equal (buffer-string) "source"))
      (should-not szum-transform--pending))))

;;; Replace spans

(ert-deftest szum-transform-test-replace-spans-applies-reverse-order ()
  (with-temp-buffer
    (buffer-enable-undo)
    (insert "one two three")
    (undo-boundary)
    (let ((first (copy-marker 1))
          (second (copy-marker 5))
          (third (copy-marker 9)))
      (szum-transform-replace-spans
       (current-buffer)
       (list (list third (copy-marker 14) "THREE")
             (list first (copy-marker 4) "ONE")
             (list second (copy-marker 8) "TWO")))
      (should (equal (buffer-string) "ONE TWO THREE"))
      (szum-transform-tests--undo-one-step)
      (should (equal (buffer-string) "one two three")))))

(ert-deftest szum-transform-test-replace-spans-dead-marker-signals ()
  (with-temp-buffer
    (insert "abc")
    (let ((dead (copy-marker 2)))
      (set-marker dead nil)
      (should-error (szum-transform-replace-spans
                     (current-buffer)
                     (list (list dead (copy-marker 3) "X")))))
    (should (equal (buffer-string) "abc"))
    (should-error (szum-transform-replace-spans
                   (current-buffer)
                   (list (list 3 2 "X"))))))

(ert-deftest szum-transform-test-replace-span-rejects-invalid-span ()
  (with-temp-buffer
    (insert "abc")
    (should-error (szum-transform-replace-span (current-buffer) 3 2 "X"))
    (should (equal (buffer-string) "abc"))))

(ert-deftest szum-transform-test-large-span-replaces-wholesale ()
  (with-temp-buffer
    (buffer-enable-undo)
    (let ((source (make-string 20000 ?a))
          (reply (make-string 20000 ?b))
          (refined-calls 0))
      (insert source)
      (undo-boundary)
      (cl-letf (((symbol-function 'replace-buffer-contents)
                 (lambda (&rest _)
                   (setq refined-calls (1+ refined-calls)))))
        (szum-transform-replace-span (current-buffer)
                                     (point-min) (point-max) reply))
      (should (= 0 refined-calls))
      (should (equal (buffer-string) reply))
      (szum-transform-tests--undo-one-step)
      (should (equal (buffer-string) source)))))

(ert-deftest szum-transform-test-refined-diff-limit-boundary ()
  (let ((below (1- szum-transform--refined-diff-limit))
        (at szum-transform--refined-diff-limit))
    ;; Just below the limit: exactly one refined diff.
    (with-temp-buffer
      (insert (make-string below ?a))
      (let ((calls 0))
        (cl-letf* ((real (symbol-function 'replace-buffer-contents))
                   ((symbol-function 'replace-buffer-contents)
                    (lambda (source &rest arguments)
                      (setq calls (1+ calls))
                      (apply real source arguments))))
          (szum-transform-replace-span (current-buffer)
                                       (point-min) (point-max)
                                       (make-string below ?b)))
        (should (= 1 calls))
        (should (equal (buffer-string) (make-string below ?b)))))
    ;; At the limit the span is replaced wholesale, with no refined diff.
    (with-temp-buffer
      (insert (make-string at ?a))
      (let ((calls 0))
        (cl-letf (((symbol-function 'replace-buffer-contents)
                   (lambda (&rest _) (setq calls (1+ calls)))))
          (szum-transform-replace-span (current-buffer)
                                       (point-min) (point-max)
                                       (make-string at ?b)))
        (should (= 0 calls))
        (should (equal (buffer-string) (make-string at ?b)))))))

(ert-deftest szum-transform-test-replace-span-bounds-diff ()
  (with-temp-buffer
    (buffer-enable-undo)
    (insert "hello world")
    (undo-boundary)
    (let ((before (buffer-string))
          (calls nil))
      (cl-letf* ((real (symbol-function 'replace-buffer-contents))
                 ((symbol-function 'replace-buffer-contents)
                  (lambda (source &rest arguments)
                    (push (cons source arguments) calls)
                    (apply real source arguments))))
        (szum-transform-replace-span (current-buffer)
                                     (point-min) (point-max)
                                     "HELLO WORLD"))
      (should (equal (buffer-string) "HELLO WORLD"))
      (should (= 1 (length calls)))
      (should (bufferp (caar calls)))
      (if szum-transform--replace-bounded-p
          (should (equal (cdar calls)
                         (list szum-transform--replace-max-secs
                               szum-transform--replace-max-costs)))
        (should-not (cdar calls)))
      (szum-transform-tests--undo-one-step)
      (should (equal (buffer-string) before)))))

;;; Normalisation

(ert-deftest szum-transform-test-normalise-strips-plain-source-fence ()
  (should (equal (szum-transform-normalise "```rust\nfn f() {}\n```"
                                           "fn f() {}")
                 "fn f() {}"))
  (should (equal (szum-transform-normalise "~~~\nfn f() {}\n~~~" "fn f() {}\n")
                 "fn f() {}\n")))

(ert-deftest szum-transform-test-normalise-keeps-fenced-source ()
  (let ((source "```rust\nfn f() {}\n```\n")
        (reply "```rust\nfn f() {}\n```\n"))
    (should (equal (szum-transform-normalise reply source) reply))))

(ert-deftest szum-transform-test-normalise-trailing-newline-shape ()
  (should (equal (szum-transform-normalise "done" "source\n") "done\n"))
  (should (equal (szum-transform-normalise "done\n" "source") "done")))

;;; Result buffer

(ert-deftest szum-transform-test-show-result ()
  (szum-transform-tests--clean-result-buffer)
  (let (last-message)
    (cl-letf (((symbol-function 'message)
               (lambda (format-string &rest args)
                 (setq last-message (apply #'format format-string args)))))
      (szum-transform-show-result "my-command" "body text" "test reason"))
    (let ((buffer (get-buffer "*szum-transform result*")))
      (should buffer)
      (with-current-buffer buffer
        (should (equal (buffer-string) "body text"))
        (should (equal header-line-format "not applied: test reason"))))
    (should (string-match-p "my-command" last-message))
    (should (string-match-p "test reason" last-message))))

(provide 'szum-transform-tests)
;;; szum-transform-tests.el ends here
