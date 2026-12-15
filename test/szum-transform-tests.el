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
(require 'szum-test-helpers)

(defun szum-transform-tests--spec ()
  "Return a resolved spec for a legacy-format test model."
  (szum-llm-model-spec "deepseek-flash"))

(defun szum-transform-tests--body (reply &optional stop)
  "Return an Anthropic Messages response body carrying REPLY and STOP."
  (szum-test-response-body 'anthropic reply stop))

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

(defun szum-transform-tests--task (command &optional apply spec)
  "Return a minimal task for COMMAND, optionally with APPLY and SPEC."
  (append (list :command command
                :spec (or spec (szum-transform-tests--spec))
                :system "SYS"
                :user "USER")
          (when apply (list :apply apply))))

(defun szum-transform-tests--request-user (&optional index)
  "Return the user message of the request at INDEX (zero-based)."
  (let* ((request (nth (or index 0) szum-test-requests))
         (messages (alist-get 'messages request)))
    (alist-get 'content (car (last messages)))))

;;; Target resolution

(ert-deftest szum-transform-test-region-or-buffer-region ()
  (with-temp-buffer
    (insert "abcdef")
    (szum-test-activate-region 2 4)
    (should (equal (szum-transform-region-or-buffer) '(2 4)))))

(ert-deftest szum-transform-test-region-or-buffer-no-region ()
  (with-temp-buffer
    (insert "abcdef")
    (deactivate-mark)
    (should (equal (szum-transform-region-or-buffer)
                   (list (point-min) (point-max))))))

(ert-deftest szum-transform-test-span-markers-region-follow-text ()
  (with-temp-buffer
    (insert "one target two")
    (szum-test-activate-region 5 11)
    (let ((span (szum-transform-span-markers)))
      (should (markerp (car span)))
      (should (markerp (cdr span)))
      (should (equal (buffer-substring-no-properties (car span) (cdr span))
                     "target"))
      ;; An edit before the span while a prompt is open moves both markers.
      (goto-char (point-min))
      (insert "PRE ")
      (should (equal (buffer-substring-no-properties (car span) (cdr span))
                     "target")))))

(ert-deftest szum-transform-test-span-markers-whole-buffer ()
  (with-temp-buffer
    (insert "text")
    (deactivate-mark)
    (let ((span (szum-transform-span-markers)))
      (should (= (marker-position (car span)) (point-min)))
      (should (= (marker-position (cdr span)) (point-max))))))

(ert-deftest szum-transform-test-span-marker-edges ()
  ;; Both marker types put an insertion made exactly at the edge inside the
  ;; span; this is what the docstring and the README promise.
  (with-temp-buffer
    (insert "bad text")
    (szum-test-activate-region 1 9)
    (let ((span (szum-transform-span-markers)))
      (goto-char (car span))
      (insert "B")
      (should (equal (buffer-substring-no-properties (car span) (cdr span))
                     "Bbad text"))))
  (with-temp-buffer
    (insert "bad text")
    (szum-test-activate-region 1 9)
    (let ((span (szum-transform-span-markers)))
      (goto-char (cdr span))
      (insert "E")
      (should (equal (buffer-substring-no-properties (car span) (cdr span))
                     "bad textE")))))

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
      (szum-test-undo-one-step)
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
    (szum-test-clean-result-buffer)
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
    (szum-test-clean-result-buffer)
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
  (dolist (case '(("max_tokens" . "truncated at 16384 tokens")
                  ("refusal" . "model refused")
                  ("tool_use" . "stop reason tool_use")))
    (szum-transform-tests--assert-not-applied (car case) (cdr case))))

(ert-deftest szum-transform-test-result-shows-reasoning ()
  ;; The result buffer shows everything the model returned, including the
  ;; reasoning that `szum-llm-extract-text' does not put in :text.
  (with-temp-buffer
    (insert "source")
    (szum-test-clean-result-buffer)
    (szum-transform-tests--with-transport
     (lambda (_url _headers _body on-success _on-error)
       (funcall on-success
                200
                (json-encode
                 `(("content" . ((("type" . "thinking")
                                  ("thinking" . "THINKING"))
                                 (("type" . "text")
                                  ("text" . "{\"edits\":[]}"))))
                   ("stop_reason" . "end_turn")))))
     (szum-transform-run
      (point-min) (point-max)
      (szum-transform-tests--task
       "test-command"
       (lambda (_text) (error "cannot apply")))))
    (should (equal (buffer-string) "source"))
    (should-not szum-transform--pending)
    (let ((result (get-buffer "*szum-transform result*")))
      (should result)
      (with-current-buffer result
        (should (equal (buffer-string)
                       "THINKING\n\n{\"edits\":[]}"))
        (should (string-match-p "could not apply"
                                header-line-format))))))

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

;;; Truncation is refused, never applied

(ert-deftest szum-transform-test-truncated-reply-refused ()
  ;; A reply truncated at the budget the route accepts cannot be completed,
  ;; so it is shown in the result buffer and never touches the buffer.
  (with-temp-buffer
    (insert "source")
    (szum-test-reset)
    (szum-test-clean-result-buffer)
    (let ((spec (list :label "truncating" :format 'anthropic :model "m"
                      :base-url "https://example.invalid" :path "/v1/messages"
                      :max-tokens 100000
                      :max-output-tokens 100000)))
      (szum-transform-tests--with-transport
       (szum-test-transport 'anthropic '(("PARTIAL" "max_tokens")))
       (szum-test-with-messages
        (szum-transform-run (point-min) (point-max)
                            (szum-transform-tests--task "test-command" nil spec)))
       ;; Exactly one request: there is no retry left to fire.
       (should (= 1 szum-test-transport-count))
       (should (equal (buffer-string) "source"))
       (should-not szum-transform--pending)
       (should (string-match-p "not applied" szum-test-last-message))
       (should (cl-some (lambda (message)
                          (string-match-p "reply truncated at 100000 tokens"
                                          message))
                        szum-test-messages))
       (let ((result (get-buffer "*szum-transform result*")))
         (should result)
         (with-current-buffer result
           (should (equal (buffer-string) "PARTIAL"))
           (should (equal header-line-format
                          "not applied: truncated at 100000 tokens"))))))))

;;; Blank and trailing whitespace

(ert-deftest szum-transform-test-blank-normalised-reply-not-applied ()
  (with-temp-buffer
    (insert "Hello
")
    (szum-test-clean-result-buffer)
    (szum-transform-tests--with-transport
     (szum-transform-tests--transport "```\n\n```")
     (szum-transform-run (point-min) (point-max)
                         (szum-transform-tests--task "test-command")))
    (should (equal (buffer-string) "Hello
"))
    (should-not szum-transform--pending)
    (let ((result (get-buffer "*szum-transform result*")))
      (should result)
      (with-current-buffer result
        ;; A sentence, not a raw `(error ...)' form.
        (should (equal header-line-format
                       "not applied: could not apply: the answer is blank"))))))

(ert-deftest szum-transform-test-empty-fenced-reply-not-applied ()
  (with-temp-buffer
    (insert "Hello\n")
    (szum-test-clean-result-buffer)
    (szum-transform-tests--with-transport
     (szum-transform-tests--transport "```\n```")
     (szum-transform-run (point-min) (point-max)
                         (szum-transform-tests--task "test-command")))
    ;; The fenced reply contributes nothing: it is refused, not pasted raw.
    (should (equal (buffer-string) "Hello\n"))
    (should-not szum-transform--pending)
    (let ((result (get-buffer "*szum-transform result*")))
      (should result)
      (with-current-buffer result
        (should (equal header-line-format
                       "not applied: could not apply: the answer is blank"))))))

(ert-deftest szum-transform-test-fenced-wrapper-removed ()
  ;; A complete wrapper is removed; its indentation or a nested fence in the
  ;; body changes nothing.
  (dolist (case '(("```\ncode\n```" . "code\n")
                  ("```\ncode\n  ```" . "code\n")
                  ("```\ncode\n\t```" . "code\n")
                  ("```\nprose\n```\ncode\n```" . "prose\n```\ncode\n")
                  ("plain reply" . "plain reply\n")))
    (with-temp-buffer
      (insert "Hello\n")
      (szum-test-clean-result-buffer)
      (szum-transform-tests--with-transport
       (szum-transform-tests--transport (car case))
       (szum-transform-run (point-min) (point-max)
                           (szum-transform-tests--task "test-command")))
      (should (equal (buffer-string) (cdr case)))
      (should-not szum-transform--pending))))

(ert-deftest szum-transform-test-malformed-fenced-reply-not-applied ()
  ;; A reply whose closing fence is malformed must be refused like any other
  ;; empty answer: the buffer stays byte-identical and the reply is shown in
  ;; the result buffer, never applied.
  (dolist (reply '("```\ncode\n~~~" "~~~\ncode\n```"
                   "```\ncode\n``" "```\ncode\n```x"
                   "```\ncode\n``x\n```"
                   "```\ncode\n```\nTrailing note from the model."
                   "Here is the text:\n```\ncode\n```"
                   "```\ncode"))
    (with-temp-buffer
      (insert "Hello\n")
      (let ((before (buffer-string)))
        (szum-test-clean-result-buffer)
        (szum-transform-tests--with-transport
         (szum-transform-tests--transport reply)
         (szum-transform-run (point-min) (point-max)
                             (szum-transform-tests--task "test-command")))
        (should (equal (buffer-string) before))
        (should-not szum-transform--pending)
        (let ((result (get-buffer "*szum-transform result*")))
          (should result)
          (with-current-buffer result
            (should (equal header-line-format
                           "not applied: could not apply: the answer is blank"))))))))

(ert-deftest szum-transform-test-apply-preserves-trailing-whitespace ()
  ;; A span ending in a space keeps it, so the next word is not glued on.
  (with-temp-buffer
    (insert "Hello world. Next")
    (szum-transform-tests--with-transport
     (szum-transform-tests--transport "Howdy.")
     (szum-transform-run 1 14 (szum-transform-tests--task "test-command")))
    (should (equal (buffer-string) "Howdy. Next")))
  ;; A tab.
  (with-temp-buffer
    (insert "aaa	bbb")
    (szum-transform-tests--with-transport
     (szum-transform-tests--transport "XXX")
     (szum-transform-run 1 5 (szum-transform-tests--task "test-command")))
    (should (equal (buffer-string) "XXX	bbb")))
  ;; A newline plus the indentation of the following line.
  (with-temp-buffer
    (insert "aaa
  bbb")
    (szum-transform-tests--with-transport
     (szum-transform-tests--transport "XXX")
     (szum-transform-run 1 7 (szum-transform-tests--task "test-command")))
    (should (equal (buffer-string) "XXX
  bbb"))))

;;; Bookkeeping

(ert-deftest szum-transform-test-cancel-then-second-request ()
  (with-temp-buffer
    (insert "source")
    (let (saved-a saved-b)
      (szum-transform-tests--with-transport
       (lambda (_url _headers _body on-success _on-error)
         (setq saved-a on-success))
       (szum-transform-run (point-min) (point-max)
                           (szum-transform-tests--task "test-command")))
      (szum-transform-cancel)
      (szum-transform-tests--with-transport
       (lambda (_url _headers _body on-success _on-error)
         (setq saved-b on-success))
       (szum-transform-run (point-min) (point-max)
                           (szum-transform-tests--task "test-command")))
      ;; The late reply of the cancelled request must not land in request B.
      (funcall saved-a 200 (szum-transform-tests--body "LATE"))
      (should (equal (buffer-string) "source"))
      (should szum-transform--pending)
      (funcall saved-b 200 (szum-transform-tests--body "B"))
      (should (equal (buffer-string) "B"))
      (should-not szum-transform--pending))))

(ert-deftest szum-transform-test-bookkeeping-survives-mode-change ()
  (with-temp-buffer
    (insert "source")
    (let (saved)
      (szum-transform-tests--with-transport
       (lambda (_url _headers _body on-success _on-error)
         (setq saved on-success))
       (szum-transform-run (point-min) (point-max)
                           (szum-transform-tests--task "test-command")))
      (should szum-transform--pending)
      ;; A mode change kills buffer-local variables.
      (kill-all-local-variables)
      (should szum-transform--pending)
      (szum-transform-cancel)
      (should-not szum-transform--pending)
      (funcall saved 200 (szum-transform-tests--body "LATE"))
      (should (equal (buffer-string) "source"))
      ;; A second request gets a fresh global id and works normally.
      (szum-transform-tests--with-transport
       (szum-transform-tests--transport "FRESH")
       (szum-transform-run (point-min) (point-max)
                           (szum-transform-tests--task "test-command")))
      (should (equal (buffer-string) "FRESH"))
      (should-not szum-transform--pending))))

(ert-deftest szum-transform-test-run-uses-captured-markers ()
  (with-temp-buffer
    (insert "target")
    (let ((span (szum-transform-span-markers)))
      ;; A prompt edits the buffer after the span was resolved.
      (goto-char (point-min))
      (insert "PRE ")
      (szum-test-reset)
      (szum-transform-tests--with-transport
       (szum-test-transport 'anthropic '("DONE"))
       (szum-transform-run
        (car span) (cdr span)
        (plist-put (szum-transform-tests--task "test-command")
                   :user (buffer-substring-no-properties (car span) (cdr span)))))
      (should (equal (szum-transform-tests--request-user) "PRE target"))
      (should (equal (buffer-string) "DONE")))))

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
      (szum-test-undo-one-step)
      (should (equal (buffer-string) "one two three")))))

(ert-deftest szum-transform-test-replace-spans-keeps-point ()
  (with-temp-buffer
    (insert "one two three")
    (goto-char 2)
    (szum-transform-replace-spans
     (current-buffer)
     (list (list (copy-marker 5) (copy-marker 8) "TWO")
           (list (copy-marker 9) (copy-marker 14) "THREE")))
    (should (equal (buffer-string) "one TWO THREE"))
    (should (= (point) 2))))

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
      (szum-test-undo-one-step)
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
      ;; Literal values: asserting against the same constants the code reads
      ;; would pass even if they were wrong.
      (should (equal (cdar calls) '(0.5 10000)))
      (szum-test-undo-one-step)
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

(ert-deftest szum-transform-test-normalise-preserves-terminator ()
  ;; Explicit char codes: 72 105 = "Hi", 13 10 = CRLF.
  (should (equal (string-to-list (szum-transform-normalise "Hi" "a\r\n"))
                 (list 72 105 13 10)))
  (should (equal (string-to-list (szum-transform-normalise "Hi" "a\n"))
                 (list 72 105 10)))
  (should (equal (string-to-list (szum-transform-normalise "Hi" "a\r\n    "))
                 (list 72 105 13 10 32 32 32 32))))

(ert-deftest szum-transform-test-normalise-trailing-whitespace-suffix ()
  (should (equal (szum-transform-normalise "Hi" "a ") "Hi "))
  (should (equal (szum-transform-normalise "Hi" "a	") "Hi	"))
  (should (equal (szum-transform-normalise "Hi" "a
  ") "Hi
  "))
  (should (equal (szum-transform-normalise "Hi" "a

") "Hi
")))

(ert-deftest szum-transform-test-normalise-trailing-newline-shape ()
  (should (equal (szum-transform-normalise "done" "source\n") "done\n"))
  (should (equal (szum-transform-normalise "done\n" "source") "done")))

;;; Result buffer

(ert-deftest szum-transform-test-show-result ()
  (szum-test-clean-result-buffer)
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

;;; Overlay spans

(ert-deftest szum-transform-test-spans-rewrap-replacement ()
  "An overlay with nil front-advance and t rear-advance follows its apply.
The sequence is the one `szum-transform-replace-spans' uses: delete the
span, return to its start, insert the replacement.  A second edit in the
same original coordinate space must still apply.  The same overlay with
both flags nil collapses, which is why the flags are load-bearing."
  (with-temp-buffer
    (insert "alpha\nbeta\ngamma\n")
    (let ((overlay (make-overlay 1 (point-max) nil nil t)))
      (szum-transform-replace-spans
       (current-buffer)
       (list (list (overlay-start overlay) (overlay-end overlay)
                   "ONE\nTWO\nTHREE\n")))
      (should (equal (buffer-substring-no-properties
                      (overlay-start overlay) (overlay-end overlay))
                     "ONE\nTWO\nTHREE\n"))
      (should (= (overlay-start overlay) 1))
      (should (= (overlay-end overlay) 15))
      ;; A second edit in the same coordinate space still applies.
      (szum-transform-replace-spans
       (current-buffer)
       (list (list 5 8 "SECOND")))
      (should (equal (buffer-substring-no-properties
                      (overlay-start overlay) (overlay-end overlay))
                     "ONE\nSECOND\nTHREE\n"))
      (should (= (overlay-start overlay) 1))
      (should (= (overlay-end overlay) 18))))
  (with-temp-buffer
    (insert "alpha\nbeta\n")
    (let ((overlay (make-overlay 1 (point-max) nil nil nil)))
      (szum-transform-replace-spans
       (current-buffer)
       (list (list (overlay-start overlay) (overlay-end overlay)
                   "REPLACED\n")))
      (should (= (overlay-start overlay) (overlay-end overlay)))
      (should (equal (buffer-substring-no-properties
                      (overlay-start overlay) (overlay-end overlay))
                     "")))))

(provide 'szum-transform-tests)
;;; szum-transform-tests.el ends here
