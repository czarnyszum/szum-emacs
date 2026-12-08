;;; szum-text-tests.el --- Tests for szum-text  -*- lexical-binding: t; -*-

;;; Commentary:

;; End-to-end tests for `szum-text' and `szum-text-deep' with the transport
;; and the interactive prompts stubbed, so no network access is needed.
;;
;; They cover region versus whole-buffer targets, the atomic replace and its
;; single undo step, the prompt plan that reaches the request, the deep 1.5x
;; expansion, the forced per-model reasoning level, and the pre-flight
;; rejections: stale answers, transport errors, truncated answers, the size
;; guard and a model that advertises no reasoning levels.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'json)
(require 'szum-text)

(defvar szum-text-tests--request nil
  "Parsed JSON body of the last request the stub transport received.")

(defvar szum-text-tests--called nil
  "Non-nil after the stub transport has been called.")

(defvar szum-text-tests--last-message nil
  "Last string passed to the stubbed `message', or nil.")

(defun szum-text-tests--response-body (format reply &optional stop)
  "Return a response body of wire FORMAT carrying REPLY and STOP.

STOP is the provider stop reason; a normal completion is the default."
  (json-encode
   (pcase format
     ('anthropic
      (list (cons "content"
                  (list (list (cons "type" "text")
                              (cons "text" reply))))
            (cons "stop_reason" (or stop "end_turn"))))
     ('openai
      (list (cons "choices"
                  (list (list (cons "message"
                                    (list (cons "role" "assistant")
                                          (cons "content" reply)))
                              (cons "finish_reason" (or stop "stop")))))))
     (_ (error "unknown test wire format %S" format)))))

(defun szum-text-tests--transport (format reply &optional stop)
  "Return a transport stub answering REPLY in wire FORMAT.
The stub records the request.  STOP is the provider stop reason; a normal
completion is the default."
  (lambda (_url _headers body on-success _on-error)
    (setq szum-text-tests--called t
          szum-text-tests--request
          (szum-llm-parse-json (decode-coding-string body 'utf-8)))
    (funcall on-success 200 (szum-text-tests--response-body format reply stop))))

(defun szum-text-tests--record-only ()
  "Return a transport stub that records the request and never answers.
Used where the request shape is the subject: the reply is never applied, so
the span is left untouched."
  (lambda (_url _headers body _on-success _on-error)
    (setq szum-text-tests--called t
          szum-text-tests--request
          (szum-llm-parse-json (decode-coding-string body 'utf-8)))))

(defmacro szum-text-tests--with-transport (transport &rest body)
  "Run BODY with the HTTP transport replaced by TRANSPORT.
The secret prompt is stubbed too, so no credentials are needed.  The recorded
request and call flag stay readable after BODY returns."
  (declare (indent 1))
  `(progn
     (setq szum-text-tests--request nil
           szum-text-tests--called nil)
     (cl-letf (((symbol-function 'szum-llm-require-secret)
                (lambda (_name) "test-key"))
               (szum-llm-http-function ,transport))
       ,@body)))

(defmacro szum-text-tests--with-prompts (model instructions &rest body)
  "Run BODY with model selection and the instructions prompt stubbed.
The selection returns MODEL and the instructions prompt returns INSTRUCTIONS."
  (declare (indent 2))
  `(cl-letf (((symbol-function 'szum-llm-select-model)
              (lambda (&optional _prompt) ,model))
             ((symbol-function 'szum-prompt-read-instructions)
              (lambda (&optional _prompt) ,instructions)))
     ,@body))

(defmacro szum-text-tests--messages (&rest body)
  "Run BODY with `message' stubbed; keep the last message readable afterwards."
  `(progn
     (setq szum-text-tests--last-message nil)
     (cl-letf (((symbol-function 'message)
                (lambda (format-string &rest args)
                  (setq szum-text-tests--last-message
                        (apply #'format format-string args)))))
       ,@body)))

(defun szum-text-tests--field (key)
  "Return KEY from the recorded request."
  (alist-get key szum-text-tests--request))

(defun szum-text-tests--system (request)
  "Return the system prompt of REQUEST for either wire format."
  (or (alist-get 'system request)
      (alist-get 'content (car (alist-get 'messages request)))))

(defun szum-text-tests--user (request)
  "Return the user message of REQUEST for either wire format."
  (alist-get 'content (car (last (alist-get 'messages request)))))

(defun szum-text-tests--activate-region (beg end)
  "Make BEG..END the active region."
  (goto-char end)
  (set-mark beg)
  (activate-mark))

(defun szum-text-tests--undo-one-step ()
  "Undo one undo boundary, as a single `undo' command would.
`undo' itself cannot be driven reliably from batch tests."
  (setq buffer-undo-list (primitive-undo 1 buffer-undo-list)))

(defun szum-text-tests--clean-result-buffer ()
  "Kill the shared result buffer so a test starts without one."
  (let ((buffer (get-buffer "*szum-transform result*")))
    (when buffer (kill-buffer buffer))))

(defun szum-text-tests--error-data (function)
  "Call FUNCTION and return the `user-error' data it signals, or nil."
  (condition-case err
      (progn (funcall function) nil)
    (user-error err)))

;;; Plain command: region versus whole buffer

(ert-deftest szum-text-test-plain-whole-buffer-replaces ()
  (with-temp-buffer
    (insert "teh cat\nsat\n")
    (deactivate-mark)
    (szum-text-tests--with-transport
     (szum-text-tests--transport 'anthropic "The cat sat.\n")
     (szum-text-tests--with-prompts "deepseek-v4-pro" nil
       (szum-text)))
    (should (equal (buffer-string) "The cat sat.\n"))
    (should-not szum-transform--pending)
    (let ((request szum-text-tests--request))
      (should (equal (szum-text-tests--field 'model) "deepseek-v4-pro"))
      (should (equal (szum-text-tests--system request)
                     szum-text-constitution))
      (should (equal (szum-text-tests--user request) "teh cat\nsat"))
      ;; The plain variant is an edit, not an expansion.
      (should (string-match-p "grammar" (szum-text-tests--system request)))
      (should (string-match-p "clearer" (szum-text-tests--system request)))
      (should-not (string-match-p "1\\.5" (szum-text-tests--system request)))
      (should-not (string-match-p "Additional instructions"
                                  (szum-text-tests--user request))))))

(ert-deftest szum-text-test-plain-region-leaves-outside-text ()
  (with-temp-buffer
    (insert "PREFIX bad text SUFFIX")
    (szum-text-tests--activate-region 8 16)
    (szum-text-tests--with-transport
     (szum-text-tests--transport 'anthropic "good text")
     (szum-text-tests--with-prompts "deepseek-v4-pro" nil
       (szum-text)))
    (should (equal (buffer-string) "PREFIX good text SUFFIX"))
    (should (equal (szum-text-tests--user szum-text-tests--request)
                   "bad text"))
    (should-not szum-transform--pending)))

(ert-deftest szum-text-test-region-leading-whitespace-preserved ()
  (with-temp-buffer
    (insert "Hello world.")
    (szum-text-tests--activate-region 6 12)
    (szum-text-tests--with-transport
     (szum-text-tests--transport 'anthropic "world")
     (szum-text-tests--with-prompts "deepseek-v4-pro" nil
       (szum-text)))
    ;; The seeded span " world" keeps its space; the prompt itself sent
    ;; "world", because the body is trimmed before it is sent.
    (should (equal (buffer-string) "Hello world."))
    (should (equal (szum-text-tests--user szum-text-tests--request) "world"))))

(ert-deftest szum-text-test-whole-buffer-leading-blank-lines-preserved ()
  (with-temp-buffer
    (insert "\n\nHello there\n")
    (deactivate-mark)
    (szum-text-tests--with-transport
     (szum-text-tests--transport 'anthropic "\nHello there.\n")
     (szum-text-tests--with-prompts "deepseek-v4-pro" nil
       (szum-text)))
    (should (equal (buffer-string) "\n\nHello there.\n"))))

(ert-deftest szum-text-test-plain-undo-restores-one-step ()
  (with-temp-buffer
    (buffer-enable-undo)
    (insert "teh value\n")
    (undo-boundary)
    (let ((before (buffer-string)))
      (szum-text-tests--with-transport
       (szum-text-tests--transport 'anthropic "The value.\n")
       (szum-text-tests--with-prompts "deepseek-v4-pro" nil
         (szum-text)))
      (should (equal (buffer-string) "The value.\n"))
      (szum-text-tests--undo-one-step)
      (should (equal (buffer-string) before)))))

;;; Deep command: region versus whole buffer

(ert-deftest szum-text-test-deep-whole-buffer-replaces-and-undoes ()
  (with-temp-buffer
    (buffer-enable-undo)
    (insert "source prose\n")
    (undo-boundary)
    (let ((before (buffer-string)))
      (szum-text-tests--with-transport
       (szum-text-tests--transport 'openai "Expanded prose, much longer.\n")
       (szum-text-deep "qwen4-max" "expand it"))
      (should (equal (buffer-string) "Expanded prose, much longer.\n"))
      (should-not szum-transform--pending)
      (szum-text-tests--undo-one-step)
      (should (equal (buffer-string) before)))))

(ert-deftest szum-text-test-deep-region-leaves-outside-text ()
  (with-temp-buffer
    (insert "Intro. old passage. Outro.")
    (szum-text-tests--activate-region 8 19)
    (szum-text-tests--with-transport
     (szum-text-tests--transport 'openai "fresh words")
     (szum-text-deep "qwen4-max" nil))
    (should (equal (buffer-string) "Intro. fresh words. Outro."))
    (should (equal (szum-text-tests--user szum-text-tests--request)
                   "old passage"))))

;;; The deep request: constitution, instructions, expansion

(ert-deftest szum-text-test-deep-request-content ()
  (with-temp-buffer
    (insert "some source text")
    (szum-text-tests--with-transport
     (szum-text-tests--transport 'openai "rewritten")
     ;; The argument contract is the public signature: model id, instructions.
     (szum-text-deep "qwen4-max" "use short sentences"))
    (let ((request szum-text-tests--request))
      (should (equal (szum-text-tests--field 'model) "qwen/qwen4-max"))
      (should (equal (szum-text-tests--system request)
                     szum-text-deep-constitution))
      (should (string-match-p "1\\.5 times its original length"
                              (szum-text-tests--system request)))
      (let ((user (szum-text-tests--user request)))
        (should (string-prefix-p
                 "Additional instructions from the user:\nuse short sentences\n\n"
                 user))
        (should (string-suffix-p "some source text" user))))
    (should (equal (buffer-string) "rewritten"))))

(ert-deftest szum-text-test-deep-blank-instructions-allowed ()
  (with-temp-buffer
    (insert "text")
    (szum-text-tests--with-transport
     (szum-text-tests--transport 'openai "longer text")
     (szum-text-deep "qwen4-max" "  \n"))
    (should-not (string-match-p "Additional instructions"
                                (szum-text-tests--user
                                 szum-text-tests--request)))))

(ert-deftest szum-text-test-deep-raises-budget-for-expansion ()
  (dolist (case '(("szum-text" . 32768) ("szum-text-deep" . 37500)))
    (with-temp-buffer
      (insert (make-string 100000 ?x))
      (szum-text-tests--with-transport
       (szum-text-tests--record-only)
       (szum-text-tests--with-prompts "qwen4-max" nil
         (if (equal (car case) "szum-text")
             (szum-text)
           (szum-text-deep "qwen4-max" nil))))
      ;; 100000 characters are about 25000 input tokens; the deep answer is
      ;; expected to be about 37500 tokens, so only it needs a larger budget.
      (should (= (szum-text-tests--field 'max_tokens) (cdr case))))))

;;; Forced reasoning: the highest level the model advertises

(ert-deftest szum-text-test-deep-reasoning-anthropic ()
  (with-temp-buffer
    (insert "text")
    (szum-text-tests--with-transport
     (szum-text-tests--transport 'anthropic "longer text")
     (szum-text-deep "opus-5.5" nil))
    (let* ((request szum-text-tests--request)
           (thinking (alist-get 'thinking request))
           (output-config (alist-get 'output_config request)))
      (should (equal (alist-get 'type thinking) "adaptive"))
      (should (equal (alist-get 'display thinking) "summarized"))
      (should-not (alist-get 'budget_tokens thinking))
      (should (equal (alist-get 'effort output-config) "max")))))

(ert-deftest szum-text-test-deep-reasoning-uses-per-row-highest ()
  (with-temp-buffer
    (insert "text")
    (szum-text-tests--with-transport
     (szum-text-tests--transport 'openai "longer text")
     (szum-text-deep "gemini-4-carbon" nil))
    ;; The Gemini rows top out at "high", not at a hardcoded "max".
    (should (equal (szum-text-tests--field 'reasoning_effort) "high"))))

(ert-deftest szum-text-test-plain-sends-no-reasoning ()
  (dolist (case '(("deepseek-v4-pro" . anthropic) ("qwen4-max" . openai)))
    (with-temp-buffer
      (insert "text")
      (szum-text-tests--with-transport
       (szum-text-tests--transport (cdr case) "clear text")
       (szum-text-tests--with-prompts (car case) nil
         (szum-text)))
      (should-not (szum-text-tests--field 'reasoning_effort))
      (should-not (szum-text-tests--field 'thinking))
      (should-not (szum-text-tests--field 'output_config)))))

;;; Pre-flight rejections: nothing is sent and nothing is pending

(ert-deftest szum-text-test-deep-rejects-model-without-reasoning ()
  (with-temp-buffer
    (insert "text")
    (szum-text-tests--with-transport
     (szum-text-tests--transport 'anthropic "unused")
     (let ((error-data
                        (szum-text-tests--error-data
                         (lambda () (szum-text-deep "deepseek-v4-pro" nil)))))
       (should error-data)
       (let ((message (error-message-string error-data)))
         (should (string-match-p "deepseek-v4-pro" message))
         (should (string-match-p "reasoning levels" message))
         (should (string-match-p "e\\.g\\." message)))))
    (should-not szum-text-tests--called)
    (should-not szum-transform--pending)
    (should (equal (buffer-string) "text"))))

(ert-deftest szum-text-test-deep-size-guard-output-ceiling ()
  (with-temp-buffer
    (insert (make-string 100000 ?x))
    (szum-text-tests--with-transport
     (szum-text-tests--transport 'openai "unused")
     ;; The expansion of this span exceeds gemini-4-carbon's 32768-token
     ;; output ceiling, though not its context window.
     (let ((error-data
                        (szum-text-tests--error-data
                         (lambda () (szum-text-deep "gemini-4-carbon" nil)))))
       (should error-data)
       (should (string-match-p "output ceiling"
                               (error-message-string error-data)))))
    (should-not szum-text-tests--called)
    (should-not szum-transform--pending)))

(ert-deftest szum-text-test-deep-size-guard-context-window ()
  (with-temp-buffer
    (insert (make-string 900000 ?x))
    (szum-text-tests--with-transport
     (szum-text-tests--transport 'openai "unused")
     ;; About 225000 input and 337500 output tokens against grok-4.7's
     ;; 500000-token window.
     (let ((error-data
                        (szum-text-tests--error-data
                         (lambda () (szum-text-deep "grok-4.7" nil)))))
       (should error-data)
       (should (string-match-p "context window"
                               (error-message-string error-data)))))
    (should-not szum-text-tests--called)
    (should-not szum-transform--pending)))

(ert-deftest szum-text-test-unknown-model-signals ()
  (with-temp-buffer
    (insert "text")
    (szum-text-tests--with-transport
     (szum-text-tests--transport 'openai "unused")
     (should-error (szum-text-deep "no-such-model" nil) :type 'user-error)
     (szum-text-tests--with-prompts "no-such-model" nil
       (should-error (szum-text) :type 'user-error)))
    (should-not szum-text-tests--called)))

(ert-deftest szum-text-test-blank-span-rejected ()
  (dolist (command '(szum-text szum-text-deep))
    (with-temp-buffer
      (insert "  \n")
      (szum-text-tests--with-transport
       (szum-text-tests--transport 'openai "unused")
       (szum-text-tests--with-prompts "qwen4-max" nil
         (if (eq command 'szum-text)
             (should-error (szum-text) :type 'user-error)
           (should-error (szum-text-deep "qwen4-max" nil)
                         :type 'user-error))))
      (should-not szum-text-tests--called)
      (should-not szum-transform--pending)
      (should (equal (buffer-string) "  \n")))))

;;; Answer paths: error, stale, truncated, fenced

(ert-deftest szum-text-test-transport-error-keeps-buffer ()
  (with-temp-buffer
    (insert "source")
    (szum-text-tests--with-transport
     (lambda (_url _headers _body _on-success on-error)
       (funcall on-error "boom"))
     (szum-text-tests--with-prompts "qwen4-max" nil
       (szum-text-tests--messages (szum-text))))
    (should (equal (buffer-string) "source"))
    (should-not szum-transform--pending)
    (should (string-match-p "failed: boom" szum-text-tests--last-message))))

(ert-deftest szum-text-test-stale-buffer-discards-answer ()
  (with-temp-buffer
    (insert "source")
    (szum-text-tests--with-transport
     (lambda (_url _headers _body on-success _on-error)
       (insert "X")
       (funcall on-success 200 (szum-text-tests--response-body 'openai "NEW")))
     (szum-text-tests--with-prompts "qwen4-max" nil
       (szum-text-tests--messages (szum-text))))
    (should (equal (buffer-string) "sourceX"))
    (should-not szum-transform--pending)
    (should (string-match-p "buffer changed" szum-text-tests--last-message))))

(ert-deftest szum-text-test-truncated-answer-not-applied ()
  (dolist (case '(("szum-text" "deepseek-v4-pro" anthropic "max_tokens")
                  ("szum-text-deep" "qwen4-max" openai "length")))
    (with-temp-buffer
      (insert "source")
      (szum-text-tests--clean-result-buffer)
      (szum-text-tests--with-transport
       (szum-text-tests--transport (nth 2 case) "PARTIAL" (nth 3 case))
       (szum-text-tests--with-prompts (nth 1 case) nil
         (szum-text-tests--messages
          (if (equal (car case) "szum-text")
              (szum-text)
            (szum-text-deep "qwen4-max" nil)))))
      (should (equal (buffer-string) "source"))
      (should-not szum-transform--pending)
      (should (string-match-p "not applied" szum-text-tests--last-message))
      (let ((result (get-buffer "*szum-transform result*")))
        (should result)
        (with-current-buffer result
          (should (equal (buffer-string) "PARTIAL"))
          (should (string-match-p "truncated" header-line-format)))))))

(ert-deftest szum-text-test-fenced-answer-is-unfenced ()
  (with-temp-buffer
    (insert "teh value\n")
    (deactivate-mark)
    (szum-text-tests--with-transport
     (szum-text-tests--transport 'anthropic "```\nthe value\n```\n")
     (szum-text-tests--with-prompts "deepseek-v4-pro" nil
       (szum-text)))
    (should (equal (buffer-string) "the value\n"))))

;;; Interactive argument plumbing

(ert-deftest szum-text-test-interactive-selects-model ()
  (with-temp-buffer
    (insert "text")
    (let (prompt choices)
      (szum-text-tests--with-transport
       (szum-text-tests--transport 'anthropic "clean text")
       ;; Stub the minibuffer, not the selector: the command must go through
       ;; `szum-llm-select-model'.
       (cl-letf (((symbol-function 'completing-read)
                  (lambda (prompt-arg collection &rest _)
                    (setq prompt prompt-arg
                          choices collection)
                    (car (rassoc "deepseek-v4-pro" collection)))))
         (call-interactively #'szum-text)))
      (should (equal prompt "Model: "))
      (should (assoc "deepseek-v4-pro" choices))
      (should (equal (szum-text-tests--field 'model)
                     "deepseek-v4-pro")))))

(ert-deftest szum-text-test-interactive-region-survives-prompts ()
  (with-temp-buffer
    (insert "PREFIX bad text SUFFIX")
    (szum-text-tests--activate-region 8 16)
    (szum-text-tests--with-transport
     (szum-text-tests--transport 'anthropic "good text")
     (cl-letf (((symbol-function 'completing-read)
                (lambda (_prompt collection &rest _)
                  (car (rassoc "deepseek-v4-pro" collection)))))
       (call-interactively #'szum-text)))
    ;; The command body resolves the span before prompting for the model, so
    ;; the prompt cannot change the target; the captured span still applies.
    (should (equal (buffer-string) "PREFIX good text SUFFIX"))))

(ert-deftest szum-text-test-deep-interactive-arguments ()
  (with-temp-buffer
    (insert "text")
    (let (instructions-prompt)
      (szum-text-tests--with-transport
       (szum-text-tests--transport 'openai "expanded text")
       ;; Stub the minibuffer, not the two helpers: the command's argument
       ;; list must be the documented MODEL and INSTRUCTIONS.
       (cl-letf (((symbol-function 'completing-read)
                  (lambda (_prompt collection &rest _)
                    (car (rassoc "qwen4-max" collection))))
                 ((symbol-function 'read-string)
                  (lambda (prompt-arg &rest _)
                    (setq instructions-prompt prompt-arg)
                    "  keep it terse  ")))
         (call-interactively #'szum-text-deep)))
      (should (equal instructions-prompt "Additional instructions: "))
      (should (equal (szum-text-tests--field 'model) "qwen/qwen4-max"))
      (should (equal (szum-text-tests--field 'reasoning_effort) "max"))
      (should (string-match-p
               "keep it terse"
               (szum-text-tests--user szum-text-tests--request))))))

(provide 'szum-text-tests)
;;; szum-text-tests.el ends here
