;;; szum-comments-tests.el --- Tests for the szum-comments plugins  -*- lexical-binding: t; -*-

;;; Commentary:

;; Covers language detection, prompt construction and the request/replace
;; machinery with a stubbed transport, so no network access is needed.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'json)
(require 'szum-comments)
(require 'szum-comments-region)

(defun szum-comments-tests--anthropic-body (text)
  "Return an Anthropic Messages response body carrying TEXT."
  (json-encode `(("content" . ((("type" . "text") ("text" . ,text)))))))

(defun szum-comments-tests--stub-transport (result)
  "Return a transport function that immediately yields RESULT."
  (lambda (_url _headers _body on-success _on-error)
    (funcall on-success 200 (szum-comments-tests--anthropic-body result))))

(defmacro szum-comments-tests--with-stubs (transport &rest body)
  "Run BODY with model selection, instructions and transport stubbed.
TRANSPORT is the value used for `szum-llm-http-function'."
  (declare (indent 1))
  `(cl-letf (((symbol-function 'szum-llm-select-model)
              (lambda (&optional _prompt) "deepseek-v4-pro"))
             ((symbol-function 'szum-comments--read-instructions)
              (lambda () nil))
             ((symbol-function 'szum-llm-require-secret)
              (lambda (_name) "test-key"))
             (szum-llm-http-function ,transport))
     ,@body))

;;; Language detection

(ert-deftest szum-comments-test-language-rust-modes ()
  (dolist (mode '(rust-mode rust-ts-mode rustic-mode))
    (with-temp-buffer
      (setq major-mode mode)
      (should (eq (szum-comments-language) 'rust)))))

(ert-deftest szum-comments-test-language-haskell-modes ()
  (dolist (mode '(haskell-mode haskell-ts-mode
                  haskell-literate-mode literate-haskell-mode))
    (with-temp-buffer
      (setq major-mode mode)
      (should (eq (szum-comments-language) 'haskell)))))

(ert-deftest szum-comments-test-language-by-extension ()
  (dolist (pair '(("x.rs" . rust)
                  ("x.hs" . haskell)
                  ("x.lhs" . haskell)
                  ("x.py" . other)))
    (with-temp-buffer
      (setq buffer-file-name (expand-file-name (car pair) "/tmp"))
      (should (eq (szum-comments-language) (cdr pair))))))

(ert-deftest szum-comments-test-language-major-mode-beats-extension ()
  (with-temp-buffer
    (setq buffer-file-name "/tmp/example.rs")
    (setq major-mode 'haskell-mode)
    (should (eq (szum-comments-language) 'haskell))))

;;; Prompts

(ert-deftest szum-comments-test-rust-conventions ()
  (let ((prompt (szum-comments-system-prompt 'rust)))
    (should (string-match-p "rustdoc" prompt))
    (should (string-match-p "///" prompt))
    (should (string-match-p "//!" prompt))))

(ert-deftest szum-comments-test-haskell-conventions ()
  (let ((prompt (szum-comments-system-prompt 'haskell)))
    (should (string-match-p "Haddock" prompt))
    (should (string-match-p "-- |" prompt))
    (should (string-match-p "{- |" prompt))))

(ert-deftest szum-comments-test-other-conventions ()
  (let ((prompt (szum-comments-system-prompt 'other)))
    (should (string-match-p "comment syntax" prompt))
    (should-not (string-match-p "rustdoc" prompt))))

(ert-deftest szum-comments-test-user-message-with-instructions ()
  (let ((message (szum-comments-user-message "src" "be terse" 'rust)))
    (should (string-match-p "Additional instructions" message))
    (should (string-match-p "be terse" message))
    (should (string-match-p "Language: Rust" message))))

(ert-deftest szum-comments-test-user-message-without-instructions ()
  (let ((message (szum-comments-user-message "src" nil 'rust)))
    (should-not (string-match-p "Additional instructions" message))
    (should (string-match-p "src" message))))

;;; Commands

(ert-deftest szum-comments-test-whole-buffer ()
  (with-temp-buffer
    (insert "fn main() {\n    // prints hi\n    println!(\"hi\");\n}\n")
    (setq major-mode 'rust-mode)
    (szum-comments-tests--with-stubs
     (szum-comments-tests--stub-transport
      "```rust\nfn main() {\n    // Prints a greeting.\n    println!(\"hi\");\n}\n```")
     (szum-comments)
     (should (equal (buffer-string)
                    "fn main() {\n    // Prints a greeting.\n    println!(\"hi\");\n}\n"))
     (should-not szum-comments--pending))))

(ert-deftest szum-comments-test-region-only ()
  (with-temp-buffer
    (insert "// first\nfn a() {}\n\n// second\nfn b() {}\n")
    (setq major-mode 'rust-mode)
    (let ((beg (save-excursion
                 (goto-char (point-min))
                 (search-forward "// second")
                 (match-beginning 0)))
          (end (point-max)))
      (szum-comments-tests--with-stubs
       (szum-comments-tests--stub-transport
        "// Second function.\nfn b() {}\n")
       (szum-comments-region beg end)
       (should (equal (buffer-string)
                      "// first\nfn a() {}\n\n// Second function.\nfn b() {}\n"))))))

(ert-deftest szum-comments-test-modified-buffer-discards ()
  (with-temp-buffer
    (insert "// old\nfn f() {}\n")
    (setq major-mode 'rust-mode)
    (szum-comments-tests--with-stubs
     (lambda (_url _headers _body on-success _on-error)
       (insert "X")
       (funcall on-success 200
                (szum-comments-tests--anthropic-body "// new\nfn f() {}\n")))
     (szum-comments)
     (should (equal (buffer-string) "// old\nfn f() {}\nX"))
     (should-not szum-comments--pending))))

(ert-deftest szum-comments-test-error-keeps-buffer ()
  (with-temp-buffer
    (insert "// old\nfn f() {}\n")
    (setq major-mode 'rust-mode)
    (szum-comments-tests--with-stubs
     (lambda (_url _headers _body _on-success on-error)
       (funcall on-error "boom"))
     (szum-comments)
     (should (equal (buffer-string) "// old\nfn f() {}\n"))
     (should-not szum-comments--pending))))

(ert-deftest szum-comments-test-concurrent-request-refused ()
  (with-temp-buffer
    (insert "// old\nfn f() {}\n")
    (setq major-mode 'rust-mode)
    (setq szum-comments--pending t)
    (should-error (szum-comments) :type 'user-error)))

(ert-deftest szum-comments-test-blank-buffer-refused ()
  (with-temp-buffer
    (should-error (szum-comments) :type 'user-error)))

(defun szum-comments-tests--body-with-stop (text stop)
  "Return an Anthropic body carrying TEXT and STOP."
  (json-encode `(("content" . ((("type" . "text") ("text" . ,text))))
                 ("stop_reason" . ,stop))))

(ert-deftest szum-comments-test-truncated-not-applied ()
  (with-temp-buffer
    (insert "// old\nfn f() {}\n")
    (setq major-mode 'rust-mode)
    (szum-comments-tests--with-stubs
     (lambda (_url _headers _body on-success _on-error)
       (funcall on-success 200
                (szum-comments-tests--body-with-stop
                 "// new\nfn f() {}" "max_tokens")))
     (szum-comments)
     (should (equal (buffer-string) "// old\nfn f() {}\n"))
     (should-not szum-comments--pending))))

(ert-deftest szum-comments-test-refusal-not-applied ()
  (with-temp-buffer
    (insert "// old\nfn f() {}\n")
    (setq major-mode 'rust-mode)
    (szum-comments-tests--with-stubs
     (lambda (_url _headers _body on-success _on-error)
       (funcall on-success 200
                (szum-comments-tests--body-with-stop
                 "I can't help with that." "refusal")))
     (szum-comments)
     (should (equal (buffer-string) "// old\nfn f() {}\n")))))

(ert-deftest szum-comments-test-missing-secret-resets-pending ()
  (with-temp-buffer
    (insert "// old\nfn f() {}\n")
    (setq major-mode 'rust-mode)
    (let ((szum-llm-credentials-file "/nonexistent/szum-emacs-creds.yaml")
          (process-environment (cons "DEEPSEEK_API_KEY=" process-environment)))
      (cl-letf (((symbol-function 'szum-llm-select-model)
                 (lambda (&optional _prompt) "deepseek-v4-pro"))
                ((symbol-function 'szum-comments--read-instructions)
                 (lambda () nil)))
        (should-error (szum-comments) :type 'user-error))
      (should-not szum-comments--pending))))

(ert-deftest szum-comments-test-cancel-then-result-ignored ()
  (with-temp-buffer
    (insert "// old\nfn f() {}\n")
    (setq major-mode 'rust-mode)
    (let (saved-success)
      (szum-comments-tests--with-stubs
       (lambda (_url _headers _body on-success _on-error)
         (setq saved-success on-success))
       (szum-comments)
       (should szum-comments--pending)
       (szum-comments-cancel)
       (should-not szum-comments--pending)
       (funcall saved-success 200
                (szum-comments-tests--body-with-stop
                 "// new\nfn f() {}\n" "end_turn"))
       (should (equal (buffer-string) "// old\nfn f() {}\n"))))))

(ert-deftest szum-comments-test-instructions-history ()
  (let ((captured nil))
    (cl-letf (((symbol-function 'read-string)
               (lambda (_prompt &optional _initial history &rest _)
                 (setq captured history)
                 "  be terse  ")))
      (should (equal (szum-comments--read-instructions) "be terse"))
      (should (eq captured 'szum-comments-instructions-history)))))

(ert-deftest szum-comments-test-fenced-source-keeps-fences ()
  (let ((source "```rust\nfn f() {}\n```\n")
        (reply "```rust\nfn f() {}\n```\n"))
    (should (equal (szum-comments--unfence reply source) reply))))

(ert-deftest szum-comments-test-plain-source-loses-fences ()
  (should (equal (szum-comments--unfence "```rust\nfn f() {}\n```"
                                         "fn f() {}\n")
                 "fn f() {}")))

(ert-deftest szum-comments-test-garbage-body-clears-pending ()
  (with-temp-buffer
    (insert "// old\nfn f() {}\n")
    (setq major-mode 'rust-mode)
    (szum-comments-tests--with-stubs
     (lambda (_url _headers _body on-success _on-error)
       (funcall on-success 200 "<html>nope</html>"))
     (szum-comments)
     (should-not szum-comments--pending)
     (should (equal (buffer-string) "// old\nfn f() {}\n")))))

(ert-deftest szum-comments-test-edit-during-prompt-is-sent ()
  (with-temp-buffer
    (insert "// old\nfn f() {}\n")
    (setq major-mode 'rust-mode)
    (let (sent)
      (let ((szum-llm-http-function
             (lambda (_url _headers body _ok _err)
               (setq sent (decode-coding-string body 'utf-8)))))
        (cl-letf (((symbol-function 'szum-llm-select-model)
                   (lambda (&optional _prompt) "deepseek-v4-pro"))
                  ((symbol-function 'szum-comments--read-instructions)
                   (lambda ()
                     (goto-char (point-min))
                     (forward-line 1)
                     (insert "// added\n")
                     nil))
                  ((symbol-function 'szum-llm-require-secret)
                   (lambda (_name) "test-key")))
          (szum-comments)))
      (should (string-match-p "// added" sent)))))

(provide 'szum-comments-tests)
;;; szum-comments-tests.el ends here
