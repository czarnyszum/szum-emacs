;;; szum-text-tests.el --- Tests for szum-text  -*- lexical-binding: t; -*-

;;; Commentary:

;; End-to-end tests for `szum-text' and `szum-text-deep' with the transport
;; and the interactive prompts stubbed, so no network access is needed.  The
;; transport, response bodies, undo and region utilities and message capture
;; come from `szum-test-helpers'.
;;
;; They cover region versus whole-buffer targets, the span markers captured
;; before the deep command's prompts, the response budget granted by the shared
;; planner, the atomic replace and its single undo step, the prompt plan that
;; reaches the request, the explicit reasoning level, and the pre-flight
;; rejections: stale answers, transport errors, the refusal of a truncated
;; answer, the size guard and a model that advertises no reasoning levels.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'szum-text)
(require 'szum-test-helpers)

;;; Fixtures and helpers

(defmacro szum-text-tests--with-transport (transport &rest body)
  "Run BODY with the HTTP transport replaced by TRANSPORT.
The secret prompt is stubbed too, and the shared recording state is reset."
  (declare (indent 1))
  `(progn
     (szum-test-reset)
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

(defun szum-text-tests--system (request)
  "Return the system prompt of REQUEST for either wire format."
  (or (alist-get 'system request)
      (alist-get 'content (car (alist-get 'messages request)))))

(defun szum-text-tests--user (request)
  "Return the user message of REQUEST for either wire format."
  (alist-get 'content (car (last (alist-get 'messages request)))))

(defun szum-text-tests--error-data (function)
  "Call FUNCTION and return the `user-error' data it signals, or nil."
  (condition-case err
      (progn (funcall function) nil)
    (user-error err)))

(defun szum-text-tests--first-request ()
  "Return the parsed body of the first request the stub transport received."
  (car szum-test-requests))

;;; Plain command: region versus whole buffer

(ert-deftest szum-text-test-plain-whole-buffer-replaces ()
  (with-temp-buffer
    (insert "teh cat\nsat\n")
    (deactivate-mark)
    (szum-text-tests--with-transport
     (szum-test-transport 'anthropic '("The cat sat.\n"))
     (szum-text-tests--with-prompts "deepseek-v4-pro" nil
       (szum-text "deepseek-v4-pro" nil)))
    (should (equal (buffer-string) "The cat sat.\n"))
    (should-not szum-transform--pending)
    (let ((request (szum-text-tests--first-request)))
      (should (equal (szum-test-request-field 'model) "deepseek-v4-pro"))
      (should (equal (szum-text-tests--system request) szum-text-constitution))
      (should (equal (szum-text-tests--user request) "teh cat\nsat"))
      ;; The response cap is always present, even for a legacy row.
      (should (integerp (szum-test-request-field 'max_tokens)))
      ;; The plain variant is an edit, not an expansion.
      (should (string-match-p "grammar" (szum-text-tests--system request)))
      (should (string-match-p "clearer" (szum-text-tests--system request)))
      (should-not (string-match-p "1\\.5" (szum-text-tests--system request)))
      (should-not (string-match-p "Additional instructions"
                                  (szum-text-tests--user request))))))

(ert-deftest szum-text-test-plain-region-leaves-outside-text ()
  (with-temp-buffer
    (insert "PREFIX bad text SUFFIX")
    (szum-test-activate-region 8 16)
    (szum-text-tests--with-transport
     (szum-test-transport 'anthropic '("good text"))
     (szum-text-tests--with-prompts "deepseek-v4-pro" nil
       (szum-text "deepseek-v4-pro" nil)))
    (should (equal (buffer-string) "PREFIX good text SUFFIX"))
    (should (equal (szum-text-tests--user (szum-text-tests--first-request))
                   "bad text"))
    (should-not szum-transform--pending)))

(ert-deftest szum-text-test-region-leading-whitespace-preserved ()
  (with-temp-buffer
    (insert "Hello world.")
    (szum-test-activate-region 6 12)
    (szum-text-tests--with-transport
     (szum-test-transport 'anthropic '("world"))
     (szum-text-tests--with-prompts "deepseek-v4-pro" nil
       (szum-text "deepseek-v4-pro" nil)))
    ;; The seeded span " world" keeps its space; the prompt itself sent
    ;; "world", because the body is trimmed before it is sent.
    (should (equal (buffer-string) "Hello world."))
    (should (equal (szum-text-tests--user (szum-text-tests--first-request))
                   "world"))))

(ert-deftest szum-text-test-trailing-whitespace-selection-preserved ()
  (with-temp-buffer
    (insert "Hello world. ")
    (deactivate-mark)
    (szum-text-tests--with-transport
     (szum-test-transport 'anthropic '("Hello, world."))
     (szum-text-tests--with-prompts "deepseek-v4-pro" nil
       (szum-text "deepseek-v4-pro" nil)))
    ;; The selection's trailing space is kept: the reply supplies the text.
    (should (equal (buffer-string) "Hello, world. "))
    (should (equal (szum-text-tests--user (szum-text-tests--first-request))
                   "Hello world."))))

(ert-deftest szum-text-test-whole-buffer-leading-blank-lines-preserved ()
  (with-temp-buffer
    (insert "\n\nHello there\n")
    (deactivate-mark)
    (szum-text-tests--with-transport
     (szum-test-transport 'anthropic '("\nHello there.\n"))
     (szum-text-tests--with-prompts "deepseek-v4-pro" nil
       (szum-text "deepseek-v4-pro" nil)))
    (should (equal (buffer-string) "\n\nHello there.\n"))))

(ert-deftest szum-text-test-plain-undo-restores-one-step ()
  (with-temp-buffer
    (buffer-enable-undo)
    (insert "teh value\n")
    (undo-boundary)
    (let ((before (buffer-string)))
      (szum-text-tests--with-transport
       (szum-test-transport 'anthropic '("The value.\n"))
       (szum-text-tests--with-prompts "deepseek-v4-pro" nil
         (szum-text "deepseek-v4-pro" nil)))
      (should (equal (buffer-string) "The value.\n"))
      (szum-test-undo-one-step)
      (should (equal (buffer-string) before)))))

;;; The response budget: every route grants its whole output ceiling

(ert-deftest szum-text-test-plain-budget-grants-model-ceiling ()
  (let ((text (make-string 20000 ?x)))
    ;; The budget invariant is universal: a plain request grants
    ;; min(ceiling, context-room), never a floor-based estimate.  A model with
    ;; a catalogued :max-output-tokens grants that ceiling outright; a legacy
    ;; row with none is bounded by its configured :max-tokens.  Same command
    ;; and input, only the model differs: that pairing is what pins the rule.
    (dolist (case '(("qwen4-max" max_completion_tokens 393216)
                    ("deepseek-v4-pro" max_tokens 16384)))
      (with-temp-buffer
        (insert text)
        (deactivate-mark)
        (szum-text-tests--with-transport
         (szum-test-transport (if (equal (car case) "qwen4-max")
                                  'openai
                                'anthropic)
                              '("REPLY"))
         (szum-text-tests--with-prompts (car case) nil
           (szum-text (car case) nil)))
        (let ((granted (szum-test-request-field (nth 1 case)))
              (ceiling (szum-llm-output-ceiling
                        (szum-llm-model-spec (car case)))))
          (should (integerp granted))
          ;; The serialised cap is exactly the advertised ceiling...
          (should (= granted ceiling))
          ;; ...and it is the expected number of tokens for the row: the
          ;; catalogued ceiling for qwen4-max, the configured :max-tokens
          ;; bound for deepseek-official.
          (should (= granted (nth 2 case))))))))

(ert-deftest szum-text-test-deep-asks-for-full-ceiling ()
  (with-temp-buffer
    (insert "source text")
    (deactivate-mark)
    (szum-text-tests--with-transport
     (szum-test-transport 'openai '("expanded source text"))
     (szum-text-deep "qwen4-max" "max" nil))
    ;; With reasoning active the request asks for the route's whole output
    ;; ceiling, not an estimate of the answer: thinking tokens count too.
    (let ((ceiling (szum-llm-output-ceiling (szum-llm-model-spec "qwen4-max"))))
      (should (= (szum-test-request-field 'max_completion_tokens) ceiling))
      (should (= ceiling 393216)))))

(ert-deftest szum-text-test-deep-grants-glm-route-ceiling ()
  (with-temp-buffer
    (insert "source text")
    (deactivate-mark)
    (szum-text-tests--with-transport
     (szum-test-transport 'openai '("expanded source text"))
     (szum-text-deep "glm-5.3" "max" nil))
    ;; The catalogue's model-level output override caps glm-5.3 at 131072.
    (let ((ceiling (szum-llm-output-ceiling (szum-llm-model-spec "glm-5.3"))))
      (should (= (szum-test-request-field 'max_completion_tokens) ceiling))
      (should (= ceiling 131072)))))

(ert-deftest szum-text-test-plain-sends-no-reasoning ()
  (dolist (case '(("deepseek-v4-pro" . anthropic) ("qwen4-max" . openai)))
    (with-temp-buffer
      (insert "text")
      (deactivate-mark)
      (szum-text-tests--with-transport
       (szum-test-transport (cdr case) '("clear text"))
       (szum-text-tests--with-prompts (car case) nil
         (szum-text (car case) nil)))
      (should-not (szum-test-request-field 'reasoning_effort))
      (should-not (szum-test-request-field 'thinking))
      (should-not (szum-test-request-field 'output_config))
      ;; The cap is always present, under the provider's field name.
      (should (integerp (or (szum-test-request-field 'max_completion_tokens)
                            (szum-test-request-field 'max_tokens)))))))

;;; Account for the assembled user message, not the raw source

(ert-deftest szum-text-test-budget-counts-the-whole-user-message ()
  (let* ((source (make-string 400000 ?x))
         (instructions (make-string 4000 ?i)))
    (with-temp-buffer
      (insert source)
      (deactivate-mark)
      (szum-text-tests--with-transport
       (szum-test-transport 'openai '("REPLY"))
       (szum-text-deep "grok-4.7" "max" instructions))
      (let* ((spec (szum-llm-with-reasoning
                    (szum-llm-model-spec "grok-4.7")
                    "max"))
             (plan (szum-prompt-plan :constitution szum-text-deep-constitution
                                     :instructions instructions
                                     :body source))
             (system (plist-get plan :system))
             (user (plist-get plan :user))
             (granted (szum-test-request-field 'max_completion_tokens))
             (from-user
              (szum-llm-granted-tokens
               (szum-llm-request-budget spec user
                                        szum-text--deep-expansion system)))
             (from-source
              (szum-llm-granted-tokens
               (szum-llm-request-budget spec source
                                        szum-text--deep-expansion system))))
        ;; The budget counts the assembled user message, which carries the
        ;; instructions; this is the convention `szum-comments' follows.
        (should (= granted from-user))
        ;; The instructions make the two conventions differ: a site budgeting
        ;; only the source over-grants and can overflow the context window.
        (should (> from-source from-user))))))

;;; Span capture before the prompts

(ert-deftest szum-text-test-interactive-selects-model-and-reasoning ()
  (with-temp-buffer
    (insert "text")
    (let (prompts choices)
      (szum-text-tests--with-transport
       (szum-test-transport 'openai '("clean text"))
       ;; Stub the minibuffer, not the selectors: the command must prompt for
       ;; the model and then for one of its reasoning levels.
       (cl-letf (((symbol-function 'completing-read)
                  (lambda (prompt-arg collection &rest _)
                    (push prompt-arg prompts)
                    (when (equal prompt-arg "Model: ")
                      (setq choices collection))
                    (if (equal prompt-arg "Reasoning: ")
                        "max"
                      (car (rassoc "qwen4-max" collection))))))
         (call-interactively #'szum-text)))
      (should (equal (nreverse prompts) '("Model: " "Reasoning: ")))
      (should (assoc "qwen4-max" choices))
      (should (equal (szum-test-request-field 'model) "qwen/qwen4-max"))
      (should (equal (szum-test-request-field 'reasoning_effort) "max")))))

(ert-deftest szum-text-test-region-edit-during-prompt-keeps-span ()
  (with-temp-buffer
    (insert "PREFIX bad text SUFFIX")
    (szum-test-activate-region 8 16)
    (szum-text-tests--with-transport
     (szum-test-transport 'openai '("good text"))
     (cl-letf (((symbol-function 'completing-read)
                (lambda (prompt-arg collection &rest _)
                  (if (equal prompt-arg "Reasoning: ")
                      "max"
                    ;; The user types above the selection while the model
                    ;; prompt is open: the span markers must follow it.
                    (save-excursion
                      (goto-char (point-min))
                      (insert "XYZ"))
                    (car (rassoc "qwen4-max" collection))))))
       (call-interactively #'szum-text)))
    (should (equal (szum-text-tests--user (szum-text-tests--first-request))
                   "bad text"))
    (should (equal (buffer-string) "XYZPREFIX good text SUFFIX"))))

(ert-deftest szum-text-test-region-deactivated-during-prompt-keeps-span ()
  (with-temp-buffer
    (insert "PREFIX bad text SUFFIX")
    (szum-test-activate-region 8 16)
    (szum-text-tests--with-transport
     (szum-test-transport 'openai '("good text"))
     (cl-letf (((symbol-function 'completing-read)
                (lambda (prompt-arg collection &rest _)
                  (if (equal prompt-arg "Reasoning: ")
                      "max"
                    ;; The region dies while the model prompt is open.
                    (deactivate-mark)
                    (car (rassoc "qwen4-max" collection))))))
       (call-interactively #'szum-text)))
    (should (equal (szum-text-tests--user (szum-text-tests--first-request))
                   "bad text"))
    (should (equal (buffer-string) "PREFIX good text SUFFIX"))))

(ert-deftest szum-text-test-deep-region-deactivated-during-prompts-keeps-span ()
  (with-temp-buffer
    (insert "PREFIX bad text SUFFIX")
    (szum-test-activate-region 8 16)
    (szum-text-tests--with-transport
     (szum-test-transport 'openai '("good text"))
     (cl-letf (((symbol-function 'completing-read)
                (lambda (prompt-arg collection &rest _)
                  ;; The region dies while the prompts are open.  Resolving the
                  ;; span after the prompts would send the whole buffer.
                  (deactivate-mark)
                  (if (equal prompt-arg "Reasoning: ")
                      "high"
                    (car (rassoc "qwen4-max" collection)))))
               ((symbol-function 'read-string)
                (lambda (&rest _) nil)))
       (call-interactively #'szum-text-deep)))
    (should (equal (szum-text-tests--user (szum-text-tests--first-request))
                   "bad text"))
    (should (equal (buffer-string) "PREFIX good text SUFFIX"))))

(ert-deftest szum-text-test-deep-region-edit-during-prompts-keeps-span ()
  (with-temp-buffer
    (insert "PREFIX bad text SUFFIX")
    (szum-test-activate-region 8 16)
    (szum-text-tests--with-transport
     (szum-test-transport 'openai '("good text"))
     (cl-letf (((symbol-function 'completing-read)
                (lambda (prompt-arg collection &rest _)
                  (if (equal prompt-arg "Reasoning: ")
                      "high"
                    (save-excursion
                      (goto-char (point-min))
                      (insert "XYZ"))
                    (car (rassoc "qwen4-max" collection)))))
               ((symbol-function 'read-string)
                (lambda (&rest _) "expand")))
       (call-interactively #'szum-text-deep)))
    (let ((user (szum-text-tests--user (szum-text-tests--first-request))))
      (should (string-suffix-p "\n\nbad text" user))
      (should-not (string-match-p "PREFIX" user)))
    (should (equal (buffer-string) "XYZPREFIX good text SUFFIX"))))

;;; Deep command: whole buffer, region, request content

(ert-deftest szum-text-test-deep-whole-buffer-replaces-and-undoes ()
  (with-temp-buffer
    (buffer-enable-undo)
    (insert "source prose\n")
    (undo-boundary)
    (let ((before (buffer-string)))
      (szum-text-tests--with-transport
       (szum-test-transport 'openai '("Expanded prose, much longer.\n"))
       (szum-text-deep "qwen4-max" "max" "expand it"))
      (should (equal (buffer-string) "Expanded prose, much longer.\n"))
      (should-not szum-transform--pending)
      (szum-test-undo-one-step)
      (should (equal (buffer-string) before)))))

(ert-deftest szum-text-test-deep-region-leaves-outside-text ()
  (with-temp-buffer
    (insert "Intro. old passage. Outro.")
    (szum-test-activate-region 8 19)
    (szum-text-tests--with-transport
     (szum-test-transport 'openai '("fresh words"))
     ;; A programmatic call without SPAN resolves the span immediately.
     (szum-text-deep "qwen4-max" "max" nil))
    (should (equal (buffer-string) "Intro. fresh words. Outro."))
    (should (equal (szum-text-tests--user (szum-text-tests--first-request))
                   "old passage"))))

(ert-deftest szum-text-test-deep-request-content ()
  (with-temp-buffer
    (insert "some source text")
    (deactivate-mark)
    (szum-text-tests--with-transport
     (szum-test-transport 'openai '("rewritten"))
     ;; The argument contract is the public signature: model id, instructions.
     (szum-text-deep "qwen4-max" "max" "use short sentences"))
    (let ((request (szum-text-tests--first-request)))
      (should (equal (szum-test-request-field 'model) "qwen/qwen4-max"))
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
    (deactivate-mark)
    (szum-text-tests--with-transport
     (szum-test-transport 'openai '("longer text"))
     (szum-text-deep "qwen4-max" "max" "  \n"))
    (should-not (string-match-p "Additional instructions"
                                (szum-text-tests--user
                                 (szum-text-tests--first-request))))))

;;; Forced reasoning: the highest level the model advertises

(ert-deftest szum-text-test-deep-reasoning-anthropic ()
  (with-temp-buffer
    (insert "text")
    (deactivate-mark)
    (szum-text-tests--with-transport
     (szum-test-transport 'anthropic '("longer text"))
     (szum-text-deep "opus-5.5" "max" nil))
    (let* ((request (szum-text-tests--first-request))
           (thinking (alist-get 'thinking request))
           (output-config (alist-get 'output_config request)))
      (should (equal (alist-get 'type thinking) "adaptive"))
      (should (equal (alist-get 'display thinking) "summarized"))
      (should-not (alist-get 'budget_tokens thinking))
      (should (equal (alist-get 'effort output-config) "max"))
      ;; Reasoning grants the catalogue's whole ceiling; the real RouterAI
      ;; probes accepted max_tokens 200000 on this row.
      (let ((ceiling (szum-llm-output-ceiling
                      (szum-llm-model-spec "opus-5.5"))))
        (should (= ceiling 200000))
        (should (= (alist-get 'max_tokens request) ceiling))))))

(ert-deftest szum-text-test-deep-explicit-high-reaches-wire ()
  (with-temp-buffer
    (insert "text")
    (deactivate-mark)
    (szum-text-tests--with-transport
     (szum-test-transport 'openai '("longer text"))
     (szum-text-deep "sol-6.2" "high" nil))
    ;; A non-default level chosen at call time reaches the wire.
    (should (equal (szum-test-request-field 'reasoning_effort) "high"))))

(ert-deftest szum-text-test-deep-interactive-arguments ()
  (with-temp-buffer
    (insert "text")
    (let (instructions-prompt)
      (szum-text-tests--with-transport
       (szum-test-transport 'openai '("expanded text"))
       ;; Stub the minibuffer, not the two selectors: the interactive form
       ;; must prompt for MODEL, REASONING and INSTRUCTIONS, in that order.
       (cl-letf (((symbol-function 'completing-read)
                  (lambda (prompt-arg collection &rest _)
                    (if (equal prompt-arg "Reasoning: ")
                        "max"
                      (car (rassoc "qwen4-max" collection)))))
                 ((symbol-function 'read-string)
                  (lambda (prompt-arg &rest _)
                    (setq instructions-prompt prompt-arg)
                    "  keep it terse  ")))
         (call-interactively #'szum-text-deep)))
      (should (equal instructions-prompt "Additional instructions: "))
      (should (equal (szum-test-request-field 'model) "qwen/qwen4-max"))
      (should (equal (szum-test-request-field 'reasoning_effort) "max"))
      (should (string-match-p
               "keep it terse"
               (szum-text-tests--user (szum-text-tests--first-request)))))))

;;; Pre-flight rejections: nothing is sent and nothing is pending

(ert-deftest szum-text-test-deep-no-levels-sends-none ()
  (with-temp-buffer
    (insert "text")
    (deactivate-mark)
    (szum-text-tests--with-transport
     (szum-test-transport 'anthropic '("longer text"))
     (szum-text-deep "deepseek-v4-pro" "max" nil))
    (let ((request (szum-text-tests--first-request)))
      (should-not (alist-get 'thinking request))
      (should-not (alist-get 'output_config request))
      (should-not (alist-get 'reasoning_effort request)))
    (should (equal (buffer-string) "longer text"))))

(ert-deftest szum-text-test-deep-size-guard-output-ceiling ()
  (with-temp-buffer
    (insert (make-string 100000 ?x))
    (deactivate-mark)
    (szum-text-tests--with-transport
     (szum-test-transport 'openai '("unused"))
     ;; The 1.5x expansion of this span exceeds gemini-4-carbon's 32768-token
     ;; output ceiling, though not its context window.
     (let ((error-data (szum-text-tests--error-data
                        (lambda () (szum-text-deep "gemini-4-carbon" "high" nil)))))
       (should error-data)
       (should (string-match-p "output ceiling"
                               (error-message-string error-data)))))
    (should (= 0 szum-test-transport-count))
    (should-not szum-transform--pending)))

(ert-deftest szum-text-test-deep-size-guard-context-window ()
  (with-temp-buffer
    (insert (make-string 900000 ?x))
    (deactivate-mark)
    (szum-text-tests--with-transport
     (szum-test-transport 'openai '("unused"))
     ;; About 225000 input and 337500 expected output tokens against
     ;; grok-4.7's 500000-token window.
     (let ((error-data (szum-text-tests--error-data
                        (lambda () (szum-text-deep "grok-4.7" "max" nil)))))
       (should error-data)
       (should (string-match-p "context window"
                               (error-message-string error-data)))))
    (should (= 0 szum-test-transport-count))
    (should-not szum-transform--pending)))

(ert-deftest szum-text-test-unknown-model-signals ()
  (with-temp-buffer
    (insert "text")
    (szum-text-tests--with-transport
     (szum-test-transport 'openai '("unused"))
     (should-error (szum-text-deep "no-such-model" "max" nil) :type 'user-error)
     (szum-text-tests--with-prompts "no-such-model" nil
       (should-error (szum-text "no-such-model" nil) :type 'user-error)))
    (should (= 0 szum-test-transport-count))))

(ert-deftest szum-text-test-blank-span-rejected ()
  (dolist (command '(szum-text szum-text-deep))
    (with-temp-buffer
      (insert "  \n")
      (szum-text-tests--with-transport
       (szum-test-transport 'openai '("unused"))
       (szum-text-tests--with-prompts "qwen4-max" nil
         (if (eq command 'szum-text)
             (should-error (szum-text "qwen4-max" nil) :type 'user-error)
           (should-error (szum-text-deep "qwen4-max" "max" nil)
                         :type 'user-error))))
      (should (= 0 szum-test-transport-count))
      (should-not szum-transform--pending)
      (should (equal (buffer-string) "  \n")))))

;;; Answer paths: error, stale, truncation

(ert-deftest szum-text-test-transport-error-keeps-buffer ()
  (with-temp-buffer
    (insert "source")
    (deactivate-mark)
    (szum-text-tests--with-transport
     (lambda (_url _headers _body _on-success on-error)
       (funcall on-error "boom"))
     (szum-text-tests--with-prompts "qwen4-max" nil
       (szum-test-with-messages (szum-text "qwen4-max" nil))))
    (should (equal (buffer-string) "source"))
    (should-not szum-transform--pending)
    (should (string-match-p "failed: boom" szum-test-last-message))))

(ert-deftest szum-text-test-stale-buffer-discards-answer ()
  (with-temp-buffer
    (insert "source")
    (deactivate-mark)
    (szum-text-tests--with-transport
     (lambda (_url _headers _body on-success _on-error)
       (insert "X")
       (funcall on-success 200 (szum-test-response-body 'openai "NEW")))
     (szum-text-tests--with-prompts "qwen4-max" nil
       (szum-test-with-messages (szum-text "qwen4-max" nil))))
    (should (equal (buffer-string) "sourceX"))
    (should-not szum-transform--pending)
    (should (string-match-p "buffer changed" szum-test-last-message))))

(ert-deftest szum-text-test-truncated-at-ceiling-not-applied ()
  (with-temp-buffer
    (insert "source")
    (deactivate-mark)
    (szum-test-clean-result-buffer)
    (szum-text-tests--with-transport
     (szum-test-transport 'openai '(("PARTIAL" "length")))
     (szum-text-tests--with-prompts "qwen4-max" nil
       (szum-test-with-messages (szum-text "qwen4-max" nil))))
    ;; Every request asks for the most the route accepts, so a truncated
    ;; answer cannot be improved by another call: exactly one request happens,
    ;; nothing is applied, and the user is pointed at the partial answer.
    (should (= 1 szum-test-transport-count))
    (should (equal (buffer-string) "source"))
    (should-not szum-transform--pending)
    (should (string-match-p "not applied" szum-test-last-message))
    (let ((result (get-buffer "*szum-transform result*")))
      (should result)
      (with-current-buffer result
        (should (equal (buffer-string) "PARTIAL"))
        (should (equal header-line-format
                       "not applied: truncated at 393216 tokens"))))))

(ert-deftest szum-text-test-fenced-answer-is-unfenced ()
  (with-temp-buffer
    (insert "teh value\n")
    (deactivate-mark)
    (szum-text-tests--with-transport
     (szum-test-transport 'anthropic '("```\nthe value\n```\n"))
     (szum-text-tests--with-prompts "deepseek-v4-pro" nil
       (szum-text "deepseek-v4-pro" nil)))
    (should (equal (buffer-string) "the value\n"))))

(provide 'szum-text-tests)
;;; szum-text-tests.el ends here
