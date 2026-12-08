;;; szum-llm-tests.el --- Tests for szum-llm  -*- lexical-binding: t; -*-

;;; Commentary:

;; These tests never touch the network: they cover request shaping, response
;; extraction, error reporting and secret resolution.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'json)
(require 'szum-llm)
(require 'szum-llm-credentials)

(defconst szum-llm-tests--anthropic (szum-llm-model-spec "deepseek-v4-pro"))
(defconst szum-llm-tests--openai (szum-llm-model-spec "qwen4-max"))

(ert-deftest szum-llm-test-endpoint-anthropic ()
  (should (equal (szum-llm-endpoint szum-llm-tests--anthropic)
                 "https://api.deepseek.com/anthropic/v1/messages")))

(ert-deftest szum-llm-test-endpoint-openai ()
  (should (equal (szum-llm-endpoint szum-llm-tests--openai)
                 "https://routerai.ru/api/v1/chat/completions")))

(ert-deftest szum-llm-test-headers-anthropic ()
  (let ((headers (szum-llm-build-headers szum-llm-tests--anthropic "sekrit")))
    (should (equal (cdr (assoc "x-api-key" headers)) "sekrit"))
    (should (equal (cdr (assoc "anthropic-version" headers)) "2023-06-01"))
    (should-not (assoc "Authorization" headers))))

(ert-deftest szum-llm-test-headers-openai ()
  (let ((headers (szum-llm-build-headers szum-llm-tests--openai "sekrit")))
    (should (equal (cdr (assoc "Authorization" headers)) "Bearer sekrit"))
    (should-not (assoc "x-api-key" headers))))

(ert-deftest szum-llm-test-payload-anthropic ()
  (let* ((payload (szum-llm-build-payload szum-llm-tests--anthropic "SYS" "TEXT"))
         (json (szum-llm-parse-json (json-encode payload)))
         (messages (alist-get 'messages json)))
    (should (equal (alist-get 'model json) "deepseek-v4-pro"))
    (should (equal (alist-get 'system json) "SYS"))
    (should (= (length messages) 1))
    (should (equal (alist-get 'role (car messages)) "user"))
    (should (equal (alist-get 'content (car messages)) "TEXT"))
    (should (integerp (alist-get 'max_tokens json)))))

(ert-deftest szum-llm-test-payload-openai ()
  (let* ((payload (szum-llm-build-payload szum-llm-tests--openai "SYS" "TEXT"))
         (json (szum-llm-parse-json (json-encode payload)))
         (messages (alist-get 'messages json)))
    (should (equal (alist-get 'model json) "qwen/qwen4-max"))
    (should-not (alist-get 'system json))
    (should (= (length messages) 2))
    (should (equal (mapcar (lambda (message) (alist-get 'role message)) messages)
                   '("system" "user")))
    (should (equal (alist-get 'content (car messages)) "SYS"))
    (should (equal (alist-get 'content (cadr messages)) "TEXT"))))

(ert-deftest szum-llm-test-extract-text-openai ()
  (should (equal (szum-llm-extract-text
                  'openai
                  (szum-llm-parse-json
                   "{\"choices\":[{\"message\":{\"role\":\"assistant\",\"content\":\"hello\"}}]}"))
                 "hello")))

(ert-deftest szum-llm-test-extract-text-openai-parts ()
  (should (equal (szum-llm-extract-text
                  'openai
                  (szum-llm-parse-json
                   "{\"choices\":[{\"message\":{\"content\":[{\"type\":\"text\",\"text\":\"a\"},{\"type\":\"text\",\"text\":\"b\"}]}}]}"))
                 "ab")))

(ert-deftest szum-llm-test-extract-text-anthropic ()
  (should (equal (szum-llm-extract-text
                  'anthropic
                  (szum-llm-parse-json
                   "{\"content\":[{\"type\":\"text\",\"text\":\"a\"},{\"type\":\"tool_use\",\"id\":\"x\"},{\"type\":\"text\",\"text\":\"b\"}]}"))
                 "ab")))

(ert-deftest szum-llm-test-extract-error ()
  (let ((message (szum-llm-extract-error
                  "{\"error\":{\"message\":\"invalid api key\",\"type\":\"authentication_error\"}}"
                  401)))
    (should (string-match-p "401" message))
    (should (string-match-p "invalid api key" message))))

(ert-deftest szum-llm-test-extract-error-non-json ()
  (let ((message (szum-llm-extract-error "<html>bad gateway</html>" 502)))
    (should (string-match-p "502" message))
    (should (string-match-p "bad gateway" message))))

(ert-deftest szum-llm-test-strip-fences ()
  (should (equal (szum-llm-strip-fences "```rust\nfn f() {}\n```") "fn f() {}"))
  (should (equal (szum-llm-strip-fences "~~~\nfn f() {}\n~~~") "fn f() {}"))
  (should (equal (szum-llm-strip-fences "fn f() {}\n") "fn f() {}\n"))
  (should (equal (szum-llm-strip-fences "```\na\n```\ntrailing") "```\na\n```\ntrailing")))

(ert-deftest szum-llm-test-credentials-file ()
  (let ((file (make-temp-file "szum-llm-creds" nil ".yaml")))
    (unwind-protect
        (progn
          (with-temp-file file
            (insert "version: 1\n"
                    "refs:\n"
                    "  ALPHA: one\n"
                    "  BETA: \"two three\"\n"
                    "  GAMMA: 'four'  # trailing note\n"
                    "records:\n"
                    "  X:\n"
                    "    Y: z\n"))
          (let ((szum-llm-credentials-file file))
            (should (equal (szum-llm-secret "ALPHA") "one"))
            (should (equal (szum-llm-secret "BETA") "two three"))
            (should (equal (szum-llm-secret "GAMMA") "four"))
            (should-not (szum-llm-secret "Y"))))
      (delete-file file))))

(ert-deftest szum-llm-test-secret-environment-wins ()
  (let ((process-environment
         (cons "SZUM_LLM_TEST_SECRET=from-env" process-environment)))
    (should (equal (szum-llm-secret "SZUM_LLM_TEST_SECRET") "from-env"))))

(ert-deftest szum-llm-test-require-secret-errors ()
  (let ((szum-llm-credentials-file "/nonexistent/szum-llm-test.yaml"))
    (should-error (szum-llm-require-secret "SZUM_LLM_NO_SUCH_SECRET")
                  :type 'user-error)))

(defun szum-llm-tests--reply (format stop)
  "Return a parsed reply for FORMAT carrying stop reason STOP.
STOP nil means the response reports no stop reason."
  (szum-llm-parse-json
   (if (eq format 'anthropic)
       (format "{\"content\":[{\"type\":\"text\",\"text\":\"x\"}]%s}"
               (if stop (format ",\"stop_reason\":%S" stop) ""))
     (format "{\"choices\":[{\"message\":{\"content\":\"x\"}%s}]}"
             (if stop (format ",\"finish_reason\":%S" stop) "")))))

(ert-deftest szum-llm-test-response-outcome-anthropic ()
  (dolist (pair '(("end_turn" . :complete)
                  ("stop_sequence" . :complete)
                  ("max_tokens" . :truncated)
                  ("refusal" . :refused)
                  ("pause_turn" . :stopped)
                  ("tool_use" . :stopped)
                  ("brand_new_reason" . :stopped)))
    (should (eq (szum-llm-response-outcome
                 'anthropic (szum-llm-tests--reply 'anthropic (car pair)))
                (cdr pair))))
  (should (eq (szum-llm-response-outcome
               'anthropic (szum-llm-tests--reply 'anthropic nil))
              :unknown)))

(ert-deftest szum-llm-test-response-outcome-openai ()
  (dolist (pair '(("stop" . :complete)
                  ("length" . :truncated)
                  ("content_filter" . :refused)
                  ("tool_calls" . :stopped)
                  ("function_call" . :stopped)
                  ("end" . :stopped)
                  ("brand_new_reason" . :stopped)))
    (should (eq (szum-llm-response-outcome
                 'openai (szum-llm-tests--reply 'openai (car pair)))
                (cdr pair))))
  (should (eq (szum-llm-response-outcome
               'openai (szum-llm-tests--reply 'openai nil))
              :unknown)))

(ert-deftest szum-llm-test-acceptable-p ()
  (dolist (outcome '(:complete :unknown))
    (should (szum-llm-acceptable-p (list :outcome outcome))))
  (dolist (outcome '(:truncated :refused :stopped))
    (should-not (szum-llm-acceptable-p (list :outcome outcome)))))

(ert-deftest szum-llm-test-interpret-carries-outcome ()
  (let* ((body (json-encode
                `(("content" . ((("type" . "text") ("text" . "hi"))))
                  ("stop_reason" . "end_turn"))))
         (result (cdr (szum-llm--interpret-response 'anthropic 200 body))))
    (should (eq (plist-get result :outcome) :complete))
    (should-not (plist-get result :truncated)))
  (let* ((body (json-encode
                `(("content" . ((("type" . "text") ("text" . "hi"))))
                  ("stop_reason" . "max_tokens"))))
         (result (cdr (szum-llm--interpret-response 'anthropic 200 body))))
    (should (eq (plist-get result :outcome) :truncated))
    (should (plist-get result :truncated))))

(ert-deftest szum-llm-test-catalog-size ()
  (should (= 16 (length szum-llm-catalog))))

(ert-deftest szum-llm-test-catalog-schema ()
  (dolist (row szum-llm-catalog)
    (let* ((id (car row))
           (plist (cdr row))
           (output (plist-get plist :max-output-tokens))
           (window (plist-get plist :context-window))
           (levels (plist-get plist :reasoning-levels))
           (highest (plist-get plist :reasoning-highest)))
      (should (equal id (plist-get plist :label)))
      (should (integerp output))
      (should (> output 0))
      (should (integerp window))
      (should (> window 0))
      (should (listp levels))
      (should levels)
      (dolist (level levels)
        (should (stringp level))
        (should-not (string-empty-p level)))
      (should (member highest levels))
      (should (= (plist-get plist :max-tokens) (min 32768 output))))))

(ert-deftest szum-llm-test-every-model-resolves ()
  (dolist (id (szum-llm-model-ids))
    (let ((spec (szum-llm-model-spec id)))
      (should (memq (plist-get spec :format) '(openai anthropic)))
      (should (string-prefix-p "https://" (plist-get spec :base-url)))
      (should (string-prefix-p "/" (plist-get spec :path)))
      (should (stringp (plist-get spec :secret-ref)))
      (should (stringp (plist-get spec :model)))
      (should (integerp (plist-get spec :max-tokens))))))

(ert-deftest szum-llm-test-model-spec-is-independent ()
  ;; Adjusting a resolved spec must not mutate the provider default it was
  ;; resolved from: the last cdr of the plist used to be shared with
  ;; `szum-llm-providers', so a destructive plist-put leaked into every later
  ;; spec.
  (let ((spec (szum-llm-model-spec "deepseek-v4-pro")))
    (plist-put spec :reasoning "max")
    (should-not (plist-get (szum-llm-model-spec "deepseek-v4-pro") :reasoning))
    (should-not (plist-get (szum-llm-model-spec "opus-5.5") :reasoning))))

(ert-deftest szum-llm-test-routerai-anthropic-endpoint ()
  (should (equal (szum-llm-endpoint (szum-llm-model-spec "opus-5.5"))
                 "https://routerai.ru/api/v1/messages")))

(ert-deftest szum-llm-test-moonshot-bare-id ()
  (let ((spec (szum-llm-model-spec "kimi-k3")))
    (should (equal (plist-get spec :provider) "moonshotai"))
    (should (equal (plist-get spec :model) "kimi-k3"))
    (should (equal (szum-llm-endpoint spec)
                   "https://api.moonshot.ai/v1/chat/completions"))))

(ert-deftest szum-llm-test-stop-reason ()
  (should (equal (szum-llm-stop-reason
                  'openai
                  (szum-llm-parse-json
                   "{\"choices\":[{\"finish_reason\":\"stop\"}]}"))
                 "stop"))
  (should (equal (szum-llm-stop-reason
                  'anthropic
                  (szum-llm-parse-json "{\"stop_reason\":\"end_turn\"}"))
                 "end_turn")))

(ert-deftest szum-llm-test-payload-reasoning-anthropic ()
  (dolist (level '("max" "minimal" "xhigh"))
    (let* ((spec (plist-put (szum-llm-model-spec "opus-5.5")
                            :reasoning level))
           (json (szum-llm-parse-json
                  (json-encode (szum-llm-build-payload spec "SYS" "TEXT")))))
      (should (equal (alist-get 'thinking json)
                     (list (cons 'type "adaptive")
                           (cons 'display "summarized"))))
      (should (equal (alist-get 'output_config json)
                     (list (cons 'effort level))))
      (should-not (alist-get 'reasoning_effort json))
      (should-not (alist-get 'budget_tokens json)))))

(ert-deftest szum-llm-test-payload-reasoning-openai ()
  (dolist (id '("astra-6.2" "kimi-k3"))
    (let* ((spec (plist-put (szum-llm-model-spec id) :reasoning "max"))
           (json (szum-llm-parse-json
                  (json-encode (szum-llm-build-payload spec "SYS" "TEXT")))))
      (should (equal (alist-get 'reasoning_effort json) "max"))
      (should-not (alist-get 'thinking json))
      (should-not (alist-get 'output_config json)))))

(ert-deftest szum-llm-test-payload-without-reasoning ()
  (dolist (id '("opus-5.5" "deepseek-v4-pro"))
    (let* ((spec (szum-llm-model-spec id))
           (json (szum-llm-parse-json
                  (json-encode (szum-llm-build-payload spec "SYS" "TEXT")))))
      (should-not (alist-get 'reasoning_effort json))
      (should-not (alist-get 'thinking json))
      (should-not (alist-get 'output_config json)))))

(ert-deftest szum-llm-test-reasoning-highest-per-model ()
  (should (equal (szum-llm-reasoning-levels (szum-llm-model-spec "opus-5.5"))
                 '("minimal" "low" "medium" "high" "xhigh" "max")))
  (should (equal (szum-llm-reasoning-highest
                  (szum-llm-model-spec "gemini-4-carbon"))
                 "high"))
  (should (equal (plist-get
                  (szum-llm-with-max-reasoning
                   (szum-llm-model-spec "gemini-4-carbon"))
                  :reasoning)
                 "high")))

(ert-deftest szum-llm-test-with-max-reasoning ()
  (let* ((original (szum-llm-model-spec "opus-5.5"))
         (raised (szum-llm-with-max-reasoning original)))
    (should (equal (plist-get raised :reasoning) "max"))
    (should-not (plist-get original :reasoning)))
  (let ((message (condition-case err
                     (progn (szum-llm-with-max-reasoning
                             (szum-llm-model-spec "deepseek-v4-pro"))
                            nil)
                   (user-error (error-message-string err)))))
    (should message)
    (should (string-match-p "opus-5.5" message))))

(ert-deftest szum-llm-test-reasoning-level-must-be-advertised ()
  (let ((spec (plist-put (szum-llm-model-spec "gemini-4-carbon")
                         :reasoning "max")))
    (should-error (szum-llm-build-payload spec "SYS" "TEXT")
                  :type 'user-error)))

(ert-deftest szum-llm-test-legacy-model-spec ()
  (let* ((spec (szum-llm-model-spec "deepseek-v4-pro"))
         (json (szum-llm-parse-json
                (json-encode (szum-llm-build-payload spec "SYS" "TEXT")))))
    (should-not (szum-llm-reasoning-levels spec))
    (should-not (szum-llm-reasoning-highest spec))
    (should-not (plist-get spec :context-window))
    (should-not (plist-get spec :max-output-tokens))
    (should-not (alist-get 'reasoning_effort json))))

(ert-deftest szum-llm-test-anthropic-default-max-tokens ()
  (let* ((spec (list :format 'anthropic :model "m"
                     :base-url "https://example.invalid" :path "/v1/messages"))
         (json (szum-llm-parse-json
                (json-encode (szum-llm-build-payload spec "s" "t")))))
    (should (integerp (alist-get 'max_tokens json)))))

(ert-deftest szum-llm-test-strip-fences-large ()
  (let* ((inner (make-string 200000 ?x))
         (text (concat "```rust\n" inner "\n```")))
    (should (equal (szum-llm-strip-fences text) inner))))

(ert-deftest szum-llm-test-error-field-with-status-200 ()
  (let ((outcome (szum-llm--interpret-response
                  'openai 200 "{\"error\":{\"message\":\"nope\"}}")))
    (should (eq (car outcome) 'error))
    (should (string-match-p "nope" (cdr outcome)))))

(ert-deftest szum-llm-test-model-history-records-choice ()
  (let ((szum-llm-model-history nil)
        (szum-llm--model-label-history nil))
    (cl-letf (((symbol-function 'completing-read)
               (lambda (&rest _) "opus-5.5")))
      (should (equal (szum-llm-select-model) "opus-5.5")))
    (should (equal szum-llm-model-history '("opus-5.5")))))

(ert-deftest szum-llm-test-model-history-sets-default ()
  (let ((szum-llm-model-history '("opus-5.5"))
        (szum-llm--model-label-history nil)
        (default nil))
    (cl-letf (((symbol-function 'completing-read)
               (lambda (_prompt _choices &rest args)
                 (setq default (nth 4 args))
                 "opus-5.5")))
      (szum-llm-select-model))
    (should (equal default "opus-5.5"))))

(ert-deftest szum-llm-test-timeout-scales-with-size ()
  (let* ((spec (list :max-tokens 16384))
         (small (szum-llm-timeout-for (make-string 1000 ?x) spec))
         (large (szum-llm-timeout-for (make-string 40000 ?x) spec)))
    (should (>= small szum-llm-timeout))
    (should (< small large))
    (should (<= large szum-llm-timeout-max))))

(ert-deftest szum-llm-test-timeout-is-capped ()
  (should (= szum-llm-timeout-max
             (szum-llm-timeout-for (make-string 1000000 ?x)
                                   (list :max-tokens 400000)))))

(ert-deftest szum-llm-test-timeout-reaches-transport ()
  (let* ((spec (szum-llm-model-spec "deepseek-v4-pro"))
         (text (make-string 2000 ?x))
         (seen nil)
         (szum-llm-http-function
          (lambda (_url _headers _body _ok _err)
            (setq seen szum-llm--timeout))))
    (szum-llm-complete spec "s" text
                       (lambda (_result) nil)
                       (lambda (_message) nil))
    (should (equal seen (szum-llm-timeout-for text spec)))))

(ert-deftest szum-llm-test-estimate-tokens ()
  (should (= 0 (szum-llm-estimate-tokens "")))
  (should (= 1 (szum-llm-estimate-tokens "abcd")))
  (should (= 2 (szum-llm-estimate-tokens "abcde"))))

(ert-deftest szum-llm-test-request-budget-raises ()
  (let* ((spec (list :label "test-model" :max-tokens 32768
                     :max-output-tokens 200000 :context-window 1000000))
         (text (make-string 200000 ?x))
         (adjusted (szum-llm-request-budget spec text 1.5)))
    (should (= (plist-get adjusted :max-tokens) 75000))
    (should (= (plist-get spec :max-tokens) 32768))))

(ert-deftest szum-llm-test-request-budget-context-error ()
  (let ((spec (list :label "small-window" :max-tokens 32768
                    :max-output-tokens 200000 :context-window 100000))
        (message nil))
    (setq message (condition-case err
                      (progn (szum-llm-request-budget
                              spec (make-string 400000 ?x))
                             nil)
                    (user-error (error-message-string err))))
    (should message)
    (should (string-match-p "context window" message))))

(ert-deftest szum-llm-test-request-budget-output-ceiling-error ()
  (let ((spec (list :label "small-output" :max-tokens 32768
                    :max-output-tokens 1000))
        (message nil))
    (setq message (condition-case err
                      (progn (szum-llm-request-budget
                              spec (make-string 8000 ?x))
                             nil)
                    (user-error (error-message-string err))))
    (should message)
    (should (string-match-p "output ceiling" message))))

(ert-deftest szum-llm-test-request-budget-current-budget-over-window ()
  ;; The expected output fits, but the existing request budget plus the
  ;; input exceeds the window once the budget is raised to it.
  (let ((spec (list :label "tight-window" :max-tokens 49900
                    :max-output-tokens 200000 :context-window 50000)))
    (should-error (szum-llm-request-budget spec (make-string 4000 ?x))
                  :type 'user-error)))

(ert-deftest szum-llm-test-request-budget-legacy-model ()
  (let ((spec (szum-llm-model-spec "deepseek-v4-pro")))
    (should (eq (szum-llm-request-budget spec (make-string 200000 ?x) 1.5)
                spec))))

(ert-deftest szum-llm-test-interpret-garbage-body ()
  (should (eq (car (szum-llm--interpret-response 'anthropic 200 "<html>")) 'error))
  (should (eq (car (szum-llm--interpret-response 'anthropic 302 "")) 'error))
  (should (eq (car (szum-llm--interpret-response 'anthropic 204 "")) 'error)))

(provide 'szum-llm-tests)
;;; szum-llm-tests.el ends here
