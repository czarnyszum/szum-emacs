;;; szum-trans-tests.el --- Tests for szum-trans  -*- lexical-binding: t; -*-

;;; Commentary:

;; End-to-end tests for `szum-trans' with the transport and the interactive
;; prompts stubbed, so no network access is needed.  The transport, response
;; bodies and message capture come from `szum-test-helpers'.
;;
;; They cover the request shape (the description before the fragment, the
;; constitution and the wire model), an explicit reasoning level, the budget
;; arguments and granted cap, the atomic replace and its single undo step,
;; fence normalisation, the prompt order with the span captured before the
;; prompts, the pre-flight refusals (a blank description, a blank selection, an
;; oversized fragment and a second request while one is pending), and the
;; post-response refusals (a truncated or refused reply is shown, never
;; applied).

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'szum-trans)
(require 'szum-test-helpers)

;;; Fixtures and helpers

(defmacro szum-trans-tests--with-transport (transport &rest body)
  "Run BODY with the HTTP transport replaced by TRANSPORT.
The secret prompt is stubbed too, and the shared recording state is reset."
  (declare (indent 1))
  `(progn
     (szum-test-reset)
     (cl-letf (((symbol-function 'szum-llm-require-secret)
                (lambda (_name) "test-key"))
               (szum-llm-http-function ,transport))
       ,@body)))

(defun szum-trans-tests--system (request)
  "Return the system prompt of REQUEST for either wire format."
  (or (alist-get 'system request)
      (alist-get 'content (car (alist-get 'messages request)))))

(defun szum-trans-tests--user (request)
  "Return the user message of REQUEST for either wire format."
  (alist-get 'content (car (last (alist-get 'messages request)))))

(defun szum-trans-tests--first-request ()
  "Return the parsed body of the first request the stub transport received."
  (car szum-test-requests))

(defun szum-trans-tests--error-data (function)
  "Call FUNCTION and return the `user-error' data it signals, or nil."
  (condition-case err
      (progn (funcall function) nil)
    (user-error err)))

;;; Request shape: the description precedes the fragment

(ert-deftest szum-trans-test-request-shape ()
  (let ((source "(defun fact (n) (if (= n 0) 1 (* n (fact (1- n)))))")
        (description "Turn this into an iterative accumulator loop"))
    (with-temp-buffer
      (insert source)
      (deactivate-mark)
      (szum-trans-tests--with-transport
       (szum-test-transport 'openai '("(defun fact (n) (fact-acc n 1))"))
       (szum-trans description "qwen4-max" "max"))
      (let* ((request (szum-trans-tests--first-request))
             (user (szum-trans-tests--user request))
             (description-position (string-match-p (regexp-quote description)
                                                   user))
             (source-position (string-match-p (regexp-quote source) user)))
        (should (equal (szum-test-request-field 'model) "qwen/qwen4-max"))
        (should (equal (szum-trans-tests--system request)
                       szum-trans-constitution))
        ;; The description names the change and comes before the fragment,
        ;; which is the final block of the user message.
        (should description-position)
        (should source-position)
        (should (< description-position source-position))
        (should (string-suffix-p source user))
        (should (string-prefix-p "Additional instructions from the user:\n"
                                 user)))
      (should (equal (buffer-string) "(defun fact (n) (fact-acc n 1))")))))

;;; Reasoning: threaded as an argument, nil sends none

(ert-deftest szum-trans-test-reasoning-level-reaches-request ()
  (dolist (level '("low" "high"))
    (with-temp-buffer
      (insert "source")
      (deactivate-mark)
      (szum-trans-tests--with-transport
       (szum-test-transport 'openai '("rewritten"))
       ;; Neither level is the model's highest or the reasoning default, so a
       ;; command that ignored the chosen level would fail.
       (szum-trans "make it tail-recursive" "qwen4-max" level))
      (should (equal (szum-test-request-field 'reasoning_effort) level)))))

(ert-deftest szum-trans-test-nil-reasoning-sends-none ()
  (with-temp-buffer
    (insert "source")
    (deactivate-mark)
    (szum-trans-tests--with-transport
     (szum-test-transport 'openai '("rewritten"))
     (szum-trans "make it tail-recursive" "qwen4-max" nil))
    (should-not (szum-test-request-field 'reasoning_effort))
    (should-not (szum-test-request-field 'thinking))
    (should-not (szum-test-request-field 'output_config))
    (should (integerp (szum-test-request-field 'max_completion_tokens)))))

;;; Budget: granted for the assembled plan, guarded before sending

(ert-deftest szum-trans-test-budget-grants-plan-sized-cap ()
  (let ((source (concat ";; " (make-string 20000 ?x) "\n(f)\n"))
        (description "make the loop iterative"))
    (with-temp-buffer
      (insert source)
      (deactivate-mark)
      (szum-trans-tests--with-transport
       (szum-test-transport 'openai '("REPLY"))
       (szum-trans description "qwen4-max" "max"))
      (let* ((request (szum-trans-tests--first-request))
             (spec (szum-llm-with-reasoning
                    (szum-llm-model-spec "qwen4-max") "max"))
             ;; Rebudget what was actually sent.  The grant is the output
             ;; ceiling here either way; the capture test below pins which
             ;; arguments the command passed.
             (budgeted (szum-llm-request-budget
                        spec
                        (szum-trans-tests--user request)
                        szum-trans--expansion
                        (szum-trans-tests--system request))))
        (should (integerp (szum-test-request-field 'max_completion_tokens)))
        (should (= (szum-test-request-field 'max_completion_tokens)
                   (szum-llm-granted-tokens budgeted)))
        ;; qwen4-max's 1000000-token window leaves at least its 393216-token
        ;; output ceiling free for this request.
        (should (= (szum-llm-granted-tokens budgeted) 393216))))))

(ert-deftest szum-trans-test-budget-uses-assembled-plan ()
  ;; AGENTS.md requires the assembled user message and system prompt, not the
  ;; raw selection, so capture what the command passes to the budget and
  ;; compare it with what reached the wire.
  (let ((source "(defun fact (n) (if (= n 0) 1 (* n (fact (1- n)))))")
        (description "make it tail-recursive"))
    (with-temp-buffer
      (insert source)
      (deactivate-mark)
      (szum-trans-tests--with-transport
       (szum-test-transport 'openai '("REWRITTEN"))
       (let (captured real)
         (cl-letf* ((real (symbol-function 'szum-llm-request-budget))
                    ((symbol-function 'szum-llm-request-budget)
                     (lambda (spec text &optional expansion system)
                       (setq captured (list text expansion system))
                       (funcall real spec text expansion system))))
           (szum-trans description "qwen4-max" "max"))
         (let ((user (szum-trans-tests--user
                      (szum-trans-tests--first-request))))
           (should captured)
           ;; The budgeted text is the assembled user message that was sent:
           ;; the description block followed by the fragment, not the raw
           ;; selection.
           (should (equal (nth 0 captured) user))
           (should (string-prefix-p "Additional instructions from the user:\n"
                                    (nth 0 captured)))
           (should (string-suffix-p source (nth 0 captured)))
           (should-not (equal (nth 0 captured) source))
           ;; The system prompt and the expansion are the
           ;; assembled/constitutional ones too.
           (should (equal (nth 1 captured) szum-trans--expansion))
           (should (equal (nth 2 captured)
                          szum-trans-constitution))))))))

(ert-deftest szum-trans-test-oversized-fragment-refused ()
  (with-temp-buffer
    (insert (make-string 3000000 ?x))
    (deactivate-mark)
    (szum-trans-tests--with-transport
     (szum-test-transport 'openai '("unused"))
     (let ((error-data
            (szum-trans-tests--error-data
             (lambda () (szum-trans "make it tail-recursive" "qwen4-max" "max")))))
       (should error-data)
       (should (string-match-p "context window"
                               (error-message-string error-data)))))
    (should (= 0 szum-test-transport-count))
    (should-not szum-transform--pending)))

;;; Apply: the fragment is replaced in place, normalised, undoable

(ert-deftest szum-trans-test-region-replaced-in-place ()
  (with-temp-buffer
    (insert "PREFIX ")
    (let ((beg (point)))
      (insert "(defun f (x) (+ x 1))")
      (let ((end (point)))
        (insert " SUFFIX")
        (szum-test-activate-region beg end)))
    (szum-trans-tests--with-transport
     (szum-test-transport 'openai '("(defun f (x) (1+ x))"))
     (szum-trans "use 1+ instead of +" "qwen4-max" "max"))
    (should (equal (buffer-string) "PREFIX (defun f (x) (1+ x)) SUFFIX"))
    ;; The whole fragment was sent, and only the fragment was replaced.
    (should (string-suffix-p "(defun f (x) (+ x 1))"
                             (szum-trans-tests--user
                              (szum-trans-tests--first-request))))))

(ert-deftest szum-trans-test-fenced-reply-unfenced ()
  (with-temp-buffer
    (insert "(defun f (x) (+ x 1))")
    (deactivate-mark)
    (szum-trans-tests--with-transport
     (szum-test-transport 'openai '("```elisp\n(defun f (x) (1+ x))\n```\n"))
     (szum-trans "use 1+ instead of +" "qwen4-max" "max"))
    (should (equal (buffer-string) "(defun f (x) (1+ x))"))))

(ert-deftest szum-trans-test-undo-restores-one-step ()
  (with-temp-buffer
    (buffer-enable-undo)
    (insert "(defun f (x) (+ x 1))")
    (undo-boundary)
    (let ((before (buffer-string)))
      (szum-trans-tests--with-transport
       (szum-test-transport 'openai '("(defun f (x) (1+ x))"))
       (szum-trans "use 1+ instead of +" "qwen4-max" "max"))
      (should (equal (buffer-string) "(defun f (x) (1+ x))"))
      (szum-test-undo-one-step)
      (should (equal (buffer-string) before)))))

;;; Pre-flight refusals: nothing is sent and nothing is pending

(ert-deftest szum-trans-test-blank-description-refused ()
  (dolist (description '("  \n" nil))
    (with-temp-buffer
      (insert "source")
      (deactivate-mark)
      (szum-trans-tests--with-transport
       (szum-test-transport 'openai '("unused"))
       (let ((error-data
              (szum-trans-tests--error-data
               (lambda () (szum-trans description "qwen4-max" "max")))))
         (should error-data)
         (should (string-match-p "description"
                                 (error-message-string error-data)))))
      (should (= 0 szum-test-transport-count))
      (should-not szum-transform--pending)
      (should (equal (buffer-string) "source")))))

(ert-deftest szum-trans-test-blank-selection-refused ()
  (with-temp-buffer
    (insert "  \n")
    (deactivate-mark)
    (szum-trans-tests--with-transport
     (szum-test-transport 'openai '("unused"))
     (should-error (szum-trans "make it tail-recursive" "qwen4-max" "max")
                   :type 'user-error))
    (should (= 0 szum-test-transport-count))
    (should-not szum-transform--pending)
    (should (equal (buffer-string) "  \n"))))

(ert-deftest szum-trans-test-second-request-while-pending-refused ()
  (with-temp-buffer
    (insert "source")
    (deactivate-mark)
    (szum-test-reset)
    (let (pending-success (sent 0))
      (cl-letf (((symbol-function 'szum-llm-require-secret)
                 (lambda (_name) "test-key"))
                (szum-llm-http-function
                 (lambda (_url _headers _body on-success _on-error)
                   (setq sent (1+ sent)
                         pending-success on-success))))
        (szum-trans "make it tail-recursive" "qwen4-max" "max")
        (should (equal szum-transform--pending "szum-trans"))
        ;; A second request must be refused while the first is in flight, and
        ;; nothing may be sent for it.
        (should-error (szum-trans "make it iterative" "qwen4-max" "max")
                      :type 'user-error)
        (should (= sent 1))
        (should (equal (buffer-string) "source"))
        (funcall pending-success
                 200 (szum-test-response-body 'openai "REWRITTEN")))
      (should-not szum-transform--pending)
      (should (equal (buffer-string) "REWRITTEN")))))

;;; Answer paths the runner refuses: shown, never applied

(ert-deftest szum-trans-test-truncated-reply-not-applied ()
  (with-temp-buffer
    (insert "source")
    (deactivate-mark)
    (szum-test-clean-result-buffer)
    (szum-trans-tests--with-transport
     (szum-test-transport 'openai '(("PARTIAL" "length")))
     (szum-test-with-messages
       (szum-trans "make it tail-recursive" "qwen4-max" "max")))
    (should (= 1 szum-test-transport-count))
    (should (equal (buffer-string) "source"))
    (should-not szum-transform--pending)
    (should (string-match-p "not applied" szum-test-last-message))
    (with-current-buffer (get-buffer "*szum-transform result*")
      (should (equal (buffer-string) "PARTIAL"))
      (should (equal header-line-format
                     "not applied: truncated at 393216 tokens")))))

(ert-deftest szum-trans-test-refused-reply-not-applied ()
  (with-temp-buffer
    (insert "source")
    (deactivate-mark)
    (szum-test-clean-result-buffer)
    (szum-trans-tests--with-transport
     (szum-test-transport 'openai '(("NO" "content_filter")))
     (szum-test-with-messages
       (szum-trans "make it tail-recursive" "qwen4-max" "max")))
    (should (equal (buffer-string) "source"))
    (should-not szum-transform--pending)
    (should (string-match-p "not applied" szum-test-last-message))
    (with-current-buffer (get-buffer "*szum-transform result*")
      (should (equal (buffer-string) "NO"))
      (should (equal header-line-format "not applied: model refused")))))

;;; Interactive spec: span captured before the prompts, prompts in order

(ert-deftest szum-trans-test-interactive-prompts-and-span-capture ()
  (with-temp-buffer
    (insert "PREFIX bad code SUFFIX")
    (szum-test-activate-region 8 16)
    (let (prompts)
      (szum-trans-tests--with-transport
       (szum-test-transport 'openai '("good code"))
       (cl-letf (((symbol-function 'read-string)
                  (lambda (prompt-arg &rest _)
                    (push prompt-arg prompts)
                    ;; The region dies and the buffer changes while the
                    ;; first prompt is open.  Resolving the span after the
                    ;; prompts would send and replace the whole buffer.
                    (deactivate-mark)
                    (save-excursion
                      (goto-char (point-min))
                      (insert "XYZ"))
                    "make it tail-recursive"))
                 ((symbol-function 'completing-read)
                  (lambda (prompt-arg collection &rest _)
                    (push prompt-arg prompts)
                    (if (equal prompt-arg "Reasoning: ")
                        "max"
                      (car (rassoc "qwen4-max" collection))))))
         (call-interactively #'szum-trans)))
      (should (equal (nreverse prompts)
                     '("Transform: " "Model: " "Reasoning: ")))
      (let ((user (szum-trans-tests--user (szum-trans-tests--first-request))))
        (should (string-match-p "tail-recursive" user))
        (should (string-suffix-p "bad code" user))
        (should-not (string-match-p "PREFIX" user)))
      (should (equal (szum-test-request-field 'model) "qwen/qwen4-max"))
      (should (equal (szum-test-request-field 'reasoning_effort) "max"))
      (should (equal (buffer-string) "XYZPREFIX good code SUFFIX")))))

(ert-deftest szum-trans-test-interactive-blank-description-refused ()
  (with-temp-buffer
    (insert "source")
    (deactivate-mark)
    (let (prompts)
      (szum-trans-tests--with-transport
       (szum-test-transport 'openai '("unused"))
       (cl-letf (((symbol-function 'read-string)
                  (lambda (prompt-arg &rest _)
                    (push prompt-arg prompts)
                    "   ")))
         (should-error (call-interactively #'szum-trans) :type 'user-error)))
      ;; The required description is validated before the model prompt, so the
      ;; model and reasoning prompts never open.
      (should (equal (nreverse prompts) '("Transform: ")))
      (should (= 0 szum-test-transport-count))
      (should-not szum-transform--pending)
      (should (equal (buffer-string) "source")))))

(provide 'szum-trans-tests)
;;; szum-trans-tests.el ends here
