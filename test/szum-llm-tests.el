;;; szum-llm-tests.el --- Tests for szum-llm  -*- lexical-binding: t; -*-

;;; Commentary:

;; These tests never touch the network: they cover request shaping, strict
;; JSON parsing, response extraction, error reporting and secret resolution.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'json)
(require 'szum-llm)
(require 'szum-llm-credentials)

(defconst szum-llm-tests--anthropic (szum-llm-model-spec "deepseek-flash"))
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
    (should (equal (alist-get 'model json) "deepseek-flash"))
    (should (equal (alist-get 'system json) "SYS"))
    (should (= (length messages) 1))
    (should (equal (alist-get 'role (car messages)) "user"))
    (should (equal (alist-get 'content (car messages)) "TEXT"))
    ;; The cap is always present, even for a row with no ceiling.
    (should (= (alist-get 'max_tokens json) 16384))))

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
    (should (equal (alist-get 'content (cadr messages)) "TEXT"))
    ;; The RouterAI OpenAI route takes the cap under its own field name.
    (should (= (alist-get 'max_completion_tokens json) 32768))
    (should-not (alist-get 'max_tokens json))))

(ert-deftest szum-llm-test-payload-cap-field-per-provider ()
  (dolist (id '("kimi-k3" "opus-5.5" "deepseek-flash"))
    (let ((json (szum-llm-parse-json
                 (json-encode (szum-llm-build-payload
                               (szum-llm-model-spec id) "SYS" "TEXT")))))
      (should (integerp (alist-get 'max_tokens json)))
      (should-not (alist-get 'max_completion_tokens json))))
  ;; Even a spec with no token limits at all sends the default cap.
  (let ((json (szum-llm-parse-json
               (json-encode (szum-llm-build-payload
                             (list :format 'openai :model "m"
                                   :max-tokens-field "max_completion_tokens")
                             "s" "t")))))
    (should (= (alist-get 'max_completion_tokens json) 4096)))
  (let ((json (szum-llm-parse-json
               (json-encode (szum-llm-build-payload
                             (list :format 'openai :model "m") "s" "t")))))
    (should (= (alist-get 'max_tokens json) 4096))))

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

(ert-deftest szum-llm-test-extract-reasoning-anthropic ()
  (should (equal
           (szum-llm-extract-reasoning
            'anthropic
            (szum-llm-parse-json
             "{\"content\":[{\"type\":\"thinking\",\"thinking\":\"think a\"},{\"type\":\"text\",\"text\":\"answer\"},{\"type\":\"thinking\",\"thinking\":\"think b\"}]}"))
           "think athink b"))
  (should-not
   (szum-llm-extract-reasoning
    'anthropic
    (szum-llm-parse-json
     "{\"content\":[{\"type\":\"text\",\"text\":\"answer\"}]}"))))

(ert-deftest szum-llm-test-extract-reasoning-openai ()
  (should (equal
           (szum-llm-extract-reasoning
            'openai
            (szum-llm-parse-json
             "{\"choices\":[{\"message\":{\"content\":\"answer\",\"reasoning_content\":\"thinking\"}}]}"))
           "thinking"))
  (should (equal
           (szum-llm-extract-reasoning
            'openai
            (szum-llm-parse-json
             "{\"choices\":[{\"message\":{\"content\":\"answer\",\"reasoning\":\"thinking\"}}]}"))
           "thinking"))
  (should-not
   (szum-llm-extract-reasoning
    'openai
    (szum-llm-parse-json
     "{\"choices\":[{\"message\":{\"content\":\"answer\"}}]}"))))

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
  (should (equal (szum-llm-strip-fences "```rust\nfn f() {}\n```")
                 "fn f() {}"))
  (should (equal (szum-llm-strip-fences "~~~\nfn f() {}\n~~~")
                 "fn f() {}"))
  ;; A reply with no fence-like line is returned trimmed.
  (should (equal (szum-llm-strip-fences "fn f() {}\n") "fn f() {}"))
  (should (equal (szum-llm-strip-fences "plain reply\n") "plain reply")))

(ert-deftest szum-llm-test-strip-fences-positional-rule ()
  ;; The wrapper is identified by position only: first and last non-blank
  ;; lines.  A reply whose wrapper is ambiguous returns the empty string, so
  ;; the caller refuses it instead of writing a fence delimiter into a buffer.
  ;; Complete wrapper: remove it.
  (should (equal (szum-llm-strip-fences "```\ncode\n```") "code"))
  (should (equal (szum-llm-strip-fences "```\nprose\n```\ncode\n```")
                 "prose\n```\ncode"))
  ;; Indented closers are valid.
  (should (equal (szum-llm-strip-fences "```\ncode\n  ```") "code"))
  (should (equal (szum-llm-strip-fences "```\ncode\n\t```") "code"))
  ;; Empty or text-only wrappers give an empty body.
  (should (equal (szum-llm-strip-fences "```\n```") ""))
  (should (equal (szum-llm-strip-fences "```text\n```") ""))
  (should (equal (szum-llm-strip-fences "```") ""))
  ;; Ambiguous wrappers are refused: prose after the closer, an unterminated
  ;; fence, a preamble before the opener, and malformed closers.
  (dolist (text '("```\ncode\n```\nTrailing note from the model."
                  "```\ncode"
                  "Here is the text:\n```\ncode\n```"
                  "```\ncode\n~~~"
                  "~~~\ncode\n```"
                  "```\ncode\n``"
                  "```\ncode\n```x"
                  "```\ncode\n``x\n```"))
    (should (equal (szum-llm-strip-fences text) ""))))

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
    ;; Truncation is encoded once, in :outcome.
    (should-not (plist-get result :truncated))))

(ert-deftest szum-llm-test-interpret-carries-reasoning ()
  (let* ((body (json-encode
                `(("content" . ((("type" . "thinking")
                                 ("thinking" . "THINKING"))
                                (("type" . "text")
                                 ("text" . "hi"))))
                  ("stop_reason" . "end_turn"))))
         (result (cdr (szum-llm--interpret-response 'anthropic 200 body))))
    (should (equal (plist-get result :text) "hi"))
    (should (equal (plist-get result :reasoning) "THINKING"))))

(ert-deftest szum-llm-test-catalog-size ()
  (should (= 15 (length szum-llm-catalog))))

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

(ert-deftest szum-llm-test-catalog-ceiling-caps ()
  (dolist (case '(("opus-5.5" . 200000) ("fable-5.2" . 200000)
                  ("sonnet-5.5" . 200000) ("glm-5.3" . 131072)
                  ("qwen4-max" . 393216) ("grok-4.7" . 450000)
                  ("kimi-k3" . 200000)))
    (should (= (plist-get (cdr (assoc (car case) szum-llm-catalog))
                          :max-output-tokens)
               (cdr case)))))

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
  (let ((spec (szum-llm-model-spec "deepseek-flash")))
    (plist-put spec :reasoning "max")
    (should-not (plist-get (szum-llm-model-spec "deepseek-flash") :reasoning))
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
  (dolist (id '("opus-5.5" "deepseek-flash"))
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
                 "high")))

(ert-deftest szum-llm-test-select-reasoning ()
  ;; Without prompting the configured default is returned, refused when not
  ;; advertised, and nil when the model has no levels.  With prompting the
  ;; advertised levels are offered and the initial value is the default when
  ;; advertised, else the highest.
  (let ((szum-llm-reasoning-default "max"))
    (should (equal (szum-llm-select-reasoning (szum-llm-model-spec "opus-5.5"))
                   "max"))
    (setq szum-llm-reasoning-default "high")
    (should (equal (szum-llm-select-reasoning (szum-llm-model-spec "sol-6.2"))
                   "high"))
    (setq szum-llm-reasoning-default nil)
    (should-not (szum-llm-select-reasoning (szum-llm-model-spec "opus-5.5")))
    (setq szum-llm-reasoning-default "xhigh")
    (let ((message (condition-case err
                       (progn (szum-llm-select-reasoning
                               (szum-llm-model-spec "gemini-4-carbon"))
                              nil)
                     (user-error (error-message-string err)))))
      (should message)
      (should (string-match-p "high" message)))
    (setq szum-llm-reasoning-default "max")
    (dolist (case '(("sol-6.2" . "max") ("gemini-4-carbon" . "high")))
      (let* ((spec (szum-llm-model-spec (car case)))
             (seen nil))
        (cl-letf (((symbol-function 'completing-read)
                   (lambda (prompt collection &optional _predicate _require
                                    _initial _hist def &rest _)
                     (setq seen (list prompt collection def))
                     def)))
          (should (equal (szum-llm-select-reasoning spec t) (cdr case))))
        (should (equal (nth 1 seen) (szum-llm-reasoning-levels spec)))
        (should (equal (nth 2 seen) (cdr case))))
      (let ((called nil))
        (cl-letf (((symbol-function 'completing-read)
                   (lambda (&rest _) (setq called t) "max")))
          (should-not (szum-llm-select-reasoning
                       (szum-llm-model-spec "deepseek-flash") t))
          (should-not called))))))

(ert-deftest szum-llm-test-with-max-reasoning-retired ()
  (should-not (fboundp 'szum-llm-with-max-reasoning))
  (should (get 'szum-llm-with-max-reasoning 'byte-obsolete-info)))

(ert-deftest szum-llm-test-reasoning-level-must-be-advertised ()
  (let ((spec (plist-put (szum-llm-model-spec "gemini-4-carbon")
                         :reasoning "max")))
    (should-error (szum-llm-build-payload spec "SYS" "TEXT")
                  :type 'user-error)))

(ert-deftest szum-llm-test-legacy-model-spec ()
  (let* ((spec (szum-llm-model-spec "deepseek-flash"))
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

(ert-deftest szum-llm-test-estimate-tokens ()
  (should (= 0 (szum-llm-estimate-tokens "")))
  (should (= 1 (szum-llm-estimate-tokens "abcd")))
  (should (= 2 (szum-llm-estimate-tokens "abcde"))))

(ert-deftest szum-llm-test-spec-label ()
  (should (equal (szum-llm-spec-label (list :label "L" :model "M")) "L"))
  (should (equal (szum-llm-spec-label (list :model "M")) "M"))
  (should (equal (szum-llm-spec-label nil) "model")))

(ert-deftest szum-llm-test-output-ceiling-and-granted-tokens ()
  (let ((spec (list :max-tokens 5000 :max-output-tokens 200000)))
    (should (= (szum-llm-output-ceiling spec) 200000))
    (should (= (szum-llm-granted-tokens spec) 5000)))
  ;; A legacy row: the configured budget doubles as the ceiling.
  (let ((spec (szum-llm-model-spec "deepseek-flash")))
    (should (= (szum-llm-output-ceiling spec) 16384))
    (should (= (szum-llm-granted-tokens spec) 16384)))
  ;; Nothing advertised at all: the single default is the last resort.
  (should (= (szum-llm-output-ceiling nil) 4096))
  (should (= (szum-llm-granted-tokens nil) 4096)))

(ert-deftest szum-llm-test-request-budget-always-grants-ceiling ()
  ;; The configured :max-tokens is not a floor: granted is the ceiling even
  ;; for a tiny request, because a fixed budget only invites truncation.
  (let* ((spec (list :label "plain" :max-tokens 32768
                     :max-output-tokens 200000 :context-window 1000000))
         (adjusted (szum-llm-request-budget spec (make-string 400 ?x) 1.0)))
    (should (= (plist-get adjusted :max-tokens) 200000))
    (should (= (plist-get spec :max-tokens) 32768))))

(ert-deftest szum-llm-test-request-budget-clamped-by-context-room ()
  ;; 160000 characters are 40000 input tokens and 1000 are slack, leaving
  ;; 59000 tokens of context room; that is the grant, below the ceiling.
  (let* ((spec (list :label "plain" :max-tokens 32768
                     :max-output-tokens 200000 :context-window 100000))
         (adjusted (szum-llm-request-budget spec (make-string 160000 ?x) 1.0)))
    (should (= (plist-get adjusted :max-tokens) 59000))))

(ert-deftest szum-llm-test-request-budget-reasoning-grants-ceiling ()
  (let ((spec (append (szum-llm-model-spec "opus-5.5") '(:reasoning "max"))))
    ;; 10 KB of text is 2560 tokens, plus a 1200-character system prompt.
    (should (= (plist-get (szum-llm-request-budget
                          spec (make-string 10240 ?x) 1.5
                          (make-string 1200 ?s))
                         :max-tokens)
               200000))
    ;; Whatever the expansion, the whole ceiling is granted.
    (should (= (plist-get (szum-llm-request-budget spec "tiny" 1.0) :max-tokens)
               200000))))

(ert-deftest szum-llm-test-ceiling-pins ()
  ;; The provider probes accepted 200000 on all three Claude rows, so the
  ;; catalogued ceiling stands.  GLM 5.3 keeps its true 131072 maximum.
  (dolist (id '("opus-5.5" "fable-5.2" "sonnet-5.5"))
    (should (= (szum-llm-output-ceiling (szum-llm-model-spec id)) 200000)))
  (should (= (szum-llm-output-ceiling (szum-llm-model-spec "glm-5.3"))
             131072))
  (dolist (case '(("qwen4-max" . 393216) ("grok-4.7" . 450000)
                  ("astra-6.2" . 200000) ("kimi-k3" . 200000)))
    (should (= (szum-llm-output-ceiling
                (szum-llm-model-spec (car case)))
               (cdr case))))
  ;; A legacy row without :max-output-tokens: :max-tokens is the ceiling.
  (should (= (szum-llm-output-ceiling (szum-llm-model-spec "deepseek-flash"))
             16384))
  ;; A model added by hand keeps whatever ceiling it declares.
  (let ((szum-llm-models
         (cons (list "hand-made" :label "hand-made"
                     :provider "routerai-anthropic" :model "x"
                     :max-tokens 4096 :max-output-tokens 200000)
               szum-llm-models)))
    (should (= (szum-llm-output-ceiling (szum-llm-model-spec "hand-made"))
               200000))))

(ert-deftest szum-llm-test-deep-granted-budget-in-serialised-body ()
  (let ((cases '(("opus-5.5" . 200000) ("glm-5.3" . 131072)
                 ("qwen4-max" . 393216))))
    (dolist (case cases)
      (let* ((id (car case))
             (spec (szum-llm-with-reasoning
                 (szum-llm-model-spec id)
                 (szum-llm-reasoning-highest (szum-llm-model-spec id))))
             (system "SYS")
             (text (make-string 10000 ?x))
             (spec (szum-llm-request-budget spec text 1.5 system))
             (json (szum-llm-parse-json
                    (json-encode (szum-llm-build-payload spec system text))))
             (field (if (equal (plist-get spec :format) 'anthropic)
                        'max_tokens
                      'max_completion_tokens)))
        (should (= (alist-get field json) (cdr case)))))))

(ert-deftest szum-llm-test-request-budget-always-grants-maximum ()
  ;; Invariant: granted = min(ceiling, context-room) on every route, whether
  ;; or not a reasoning level is requested.
  (let* ((system "SYS")
         (text "text")
         (opus (szum-llm-request-budget (szum-llm-model-spec "opus-5.5")
                                        text 1.0 system))
         (json (szum-llm-parse-json
                (json-encode (szum-llm-build-payload opus system text)))))
    (should (= (plist-get opus :max-tokens) 200000))
    (should (= (alist-get 'max_tokens json) 200000)))
  ;; A legacy row whose :max-tokens is its only ceiling still gets all 16384.
  (let ((deepseek (szum-llm-request-budget
                   (szum-llm-model-spec "deepseek-flash") "text" 1.0 "SYS")))
    (should (= (plist-get deepseek :max-tokens) 16384))))

(ert-deftest szum-llm-test-request-budget-huge-ceiling ()
  ;; Grok advertises a 450000-token ceiling, granted in full.
  (let ((spec (append (szum-llm-model-spec "grok-4.7") '(:reasoning "max"))))
    (should (= (plist-get (szum-llm-request-budget spec "tiny" 1.0)
                          :max-tokens)
               450000))))

(ert-deftest szum-llm-test-request-budget-legacy-model ()
  (let* ((spec (szum-llm-model-spec "deepseek-flash"))
         (adjusted (szum-llm-request-budget spec "TEXT" 1.0)))
    (should (= (plist-get adjusted :max-tokens) 16384))
    (should (equal (plist-get adjusted :max-tokens)
                   (plist-get spec :max-tokens)))
    (should-not (eq adjusted spec))))

(ert-deftest szum-llm-test-preflight-refusal-sends-nothing ()
  ;; The size guard runs before `szum-transform-run' is called, so a refusal
  ;; must happen with no transport in sight.
  (let ((called nil)
        (spec (list :label "small-output" :max-tokens 32768
                    :max-output-tokens 1000 :context-window 1000000)))
    (let ((szum-llm-http-function
           (lambda (&rest _) (setq called t))))
      (should-error (szum-llm-request-budget spec (make-string 8000 ?x))
                    :type 'user-error))
    (should-not called)))

(ert-deftest szum-llm-test-request-budget-refuses-output-ceiling ()
  (let ((spec (list :label "small-output" :max-tokens 32768
                    :max-output-tokens 1000 :context-window 1000000))
        (message nil))
    (setq message (condition-case err
                      (progn (szum-llm-request-budget spec (make-string 8000 ?x))
                             nil)
                    (user-error (error-message-string err))))
    (should message)
    (should (string-match-p "output ceiling" message))
    ;; The expected answer and the ceiling are both named.
    (should (string-match-p "3000" message))
    (should (string-match-p "1000" message))))

(ert-deftest szum-llm-test-request-budget-counts-system-prompt ()
  ;; The same selection fits without the system prompt and does not fit with
  ;; it, because the whole request counts against the context window.
  (let* ((spec (list :label "tight" :max-tokens 32768
                     :max-output-tokens 200000 :context-window 9000))
         (text (make-string 10000 ?x)))
    (should (= (plist-get (szum-llm-request-budget spec text 1.0) :max-tokens)
               5500))
    (should-error (szum-llm-request-budget spec text 1.0 (make-string 6000 ?s))
                  :type 'user-error)))

(ert-deftest szum-llm-test-request-budget-context-error-message ()
  (let ((spec (list :label "tight" :max-tokens 32768
                    :max-output-tokens 200000 :context-window 9000))
        (message nil))
    (setq message (condition-case err
                      (progn (szum-llm-request-budget
                              spec (make-string 10000 ?x) 1.0
                              (make-string 6000 ?s))
                             nil)
                    (user-error (error-message-string err))))
    (should message)
    (should (string-match-p "context window" message))
    (should (string-match-p "tight" message))))

(ert-deftest szum-llm-test-timeout-scales-with-granted-budget ()
  (let ((text (make-string 2000 ?x)))
    (should (< (szum-llm-timeout-for text (list :max-tokens 1000))
               (szum-llm-timeout-for text (list :max-tokens 100000))))
    ;; One formula, no expansion factor: input 1 token + 1000 granted.
    (should (= (szum-llm-timeout-for "x" (list :max-tokens 1000)) 81))))

(ert-deftest szum-llm-test-timeout-counts-system-prompt ()
  (let ((spec (list :max-tokens 1000)))
    (should (< (szum-llm-timeout-for "x" spec)
               (szum-llm-timeout-for "x" spec (make-string 10000 ?s))))))

(ert-deftest szum-llm-test-timeout-is-capped ()
  (should (= szum-llm-timeout-max
             (szum-llm-timeout-for (make-string 1000000 ?x)
                                   (list :max-tokens 400000)))))

(ert-deftest szum-llm-test-timeout-reaches-transport ()
  (let* ((spec (szum-llm-model-spec "deepseek-flash"))
         (text (make-string 2000 ?x))
         (system "SYS")
         (seen nil)
         (szum-llm-http-function
          (lambda (_url _headers _body _ok _err)
            (setq seen szum-llm--timeout))))
    (szum-llm-complete spec system text
                       (lambda (_result) nil)
                       (lambda (_message) nil))
    (should (equal seen (szum-llm-timeout-for text spec system)))))

(ert-deftest szum-llm-test-temp-directories-cleaned ()
  (let* ((directory (make-temp-file "szum-llm-test-" t))
         (szum-llm--temp-directories (list directory)))
    (should (file-exists-p directory))
    (szum-llm--cleanup-temp-directories)
    (should-not (file-exists-p directory))
    (should-not szum-llm--temp-directories)))

(ert-deftest szum-llm-test-interpret-garbage-body ()
  (should (eq (car (szum-llm--interpret-response 'anthropic 200 "<html>")) 'error))
  (should (eq (car (szum-llm--interpret-response 'anthropic 302 "")) 'error))
  (should (eq (car (szum-llm--interpret-response 'anthropic 204 "")) 'error)))

(ert-deftest szum-llm-test-parse-json-strict-rejects-duplicate-keys ()
  "Strict JSON parsing refuses duplicate object keys at any nesting level."
  (dolist (text '("{\"results\":[],\"results\":[1]}"
                  "{\"a\":1,\"b\":{\"x\":1,\"x\":2}}"
                  "[{\"a\":1,\"a\":2}]"
                  "{\"res\\u0075lts\":1,\"results\":2}"
                  "{\"nil\":1,\"nil\":2}"
                  "{\"t\":1,\"t\":2}"))
    (let ((message (condition-case err
                       (progn (szum-llm-parse-json-strict text) nil)
                     (error (error-message-string err)))))
      (should (stringp message))
      (should (string-match-p "duplicate" message))))
  ;; Malformed JSON still signals its own parse error.
  (should-error (szum-llm-parse-json-strict "{\"a\":1,}")))

(ert-deftest szum-llm-test-parse-json-strict-allows-repeated-keys-across-objects ()
  "The same key in sibling objects is not a duplicate."
  (let ((value (szum-llm-parse-json-strict "[{\"a\":1},{\"a\":2}]")))
    (should (= 2 (length value)))
    (should (equal (alist-get 'a (car value)) 1))
    (should (equal (alist-get 'a (cadr value)) 2)))
  (let ((value (szum-llm-parse-json-strict
                "{\"a\":{\"x\":1},\"b\":{\"x\":2}}")))
    (should (equal (alist-get 'x (alist-get 'a value)) 1))
    (should (equal (alist-get 'x (alist-get 'b value)) 2)))
  (should (equal (szum-llm-parse-json-strict "[]") nil))
  (should (equal (szum-llm-parse-json-strict "{}") nil)))

(ert-deftest szum-llm-test-parse-json-lenient-keeps-duplicate-keys ()
  "The lenient provider parser still preserves duplicate keys unchanged."
  (should (= 2 (length (szum-llm-parse-json "{\"a\":1,\"a\":2}")))))

(provide 'szum-llm-tests)
;;; szum-llm-tests.el ends here
