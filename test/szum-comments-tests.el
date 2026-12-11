;;; szum-comments-tests.el --- Tests for the szum-comments plugins  -*- lexical-binding: t; -*-

;;; Commentary:

;; Covers language detection, the comment scan and protection, the record and
;; reply protocol, and both commands end to end through the shared request
;; runner.  The transport and the interactive prompts are stubbed, and the
;; shared recording state in `szum-test-helpers' is reset per test, so no
;; network access is needed.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'json)
(require 'szum-comments)
(require 'szum-comments-region)
(require 'szum-test-helpers)

(defmacro szum-comments-tests--with-stubs (transport &rest body)
  "Run BODY with the instructions prompt and transport stubbed.

TRANSPORT becomes the value of `szum-llm-http-function'.  The shared request
recording state is reset first, so a test sees only its own requests."
  (declare (indent 1))
  `(progn
     (szum-test-reset)
     (cl-letf (((symbol-function 'szum-prompt-read-instructions)
                (lambda (&optional _prompt) nil))
               ((symbol-function 'szum-llm-require-secret)
                (lambda (_name) "test-key"))
               (szum-llm-http-function ,transport))
       ,@body)))

(defun szum-comments-tests--rust-comments ()
  "Give the current buffer Rust-style `//' comment syntax."
  (set-syntax-table (make-syntax-table))
  (modify-syntax-entry ?/ ". 124b")
  (modify-syntax-entry ?\n "> b")
  (setq-local major-mode 'rust-mode)
  (setq-local comment-start "//")
  (setq-local comment-end "")
  (comment-normalize-vars))

(defun szum-comments-tests--hash-comments ()
  "Give the current buffer `#' line comments, as a shell would."
  (set-syntax-table (make-syntax-table))
  (modify-syntax-entry ?# "<")
  (modify-syntax-entry ?\n ">")
  (setq-local major-mode 'sh-mode)
  (setq-local comment-start "#")
  (setq-local comment-end "")
  (comment-normalize-vars))

(defun szum-comments-tests--haskell-block-comments ()
  "Give the current buffer Haskell `{- -}' block comment syntax."
  (set-syntax-table (make-syntax-table))
  (modify-syntax-entry ?\{ "<")
  (modify-syntax-entry ?\} ">")
  (setq-local major-mode 'haskell-mode)
  (setq-local comment-start "{-")
  (setq-local comment-end "-}")
  (comment-normalize-vars))

(defun szum-comments-tests--haskell-comments ()
  "Give the current buffer Haskell comments: `--' lines and `{- -}' blocks.

The block delimiters live in the syntax table while `comment-end' stays empty,
so a block reply must be recognized from the syntax rather than from
`comment-end'."
  (set-syntax-table (make-syntax-table))
  (modify-syntax-entry ?- ". 124b")
  (modify-syntax-entry ?\n "> b")
  (modify-syntax-entry ?{ "<")
  (modify-syntax-entry ?} ">")
  (setq-local major-mode 'haskell-mode)
  (setq-local comment-start "--")
  (setq-local comment-end "")
  (comment-normalize-vars))

(defun szum-comments-tests--user-message (&optional index)
  "Return the user message of the request at INDEX (zero-based)."
  (alist-get 'content (car (szum-test-request-field 'messages index))))

(defun szum-comments-tests--result-buffer ()
  "Return the shared result buffer, or nil when there is none."
  (get-buffer "*szum-transform result*"))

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
  (with-temp-buffer
    (insert "// src\n")
    ;; A mode without comment-start takes the whole-span path, whose user
    ;; message carries the language context line.
    (setq major-mode 'rust-mode)
    (szum-comments-tests--with-stubs
     (szum-test-transport 'anthropic '("// src\n"))
     (cl-letf (((symbol-function 'szum-prompt-read-instructions)
                (lambda (&optional _prompt) "be terse")))
       (szum-comments "deepseek-v4-pro" nil))
     (let ((message (szum-comments-tests--user-message)))
       (should (string-match-p "Additional instructions" message))
       (should (string-match-p "be terse" message))
       (should (string-match-p "Language: Rust" message))))))

(ert-deftest szum-comments-test-user-message-without-instructions ()
  (with-temp-buffer
    (insert "// src\n")
    (setq major-mode 'rust-mode)
    (szum-comments-tests--with-stubs
     (szum-test-transport 'anthropic '("// src\n"))
     (szum-comments "deepseek-v4-pro" nil)
     (let ((message (szum-comments-tests--user-message)))
       (should-not (string-match-p "Additional instructions" message))
       (should (string-match-p "// src" message))))))

;;; Commands

(ert-deftest szum-comments-test-whole-buffer ()
  (with-temp-buffer
    (insert "fn main() {\n    // prints hi\n    println!(\"hi\");\n}\n")
    (setq major-mode 'rust-mode)
    (szum-comments-tests--with-stubs
     (szum-test-transport
      'anthropic
      '("```rust\nfn main() {\n    // Prints a greeting.\n    println!(\"hi\");\n}\n```"))
     (szum-comments "deepseek-v4-pro" nil)
     (should (equal (buffer-string)
                    "fn main() {\n    // Prints a greeting.\n    println!(\"hi\");\n}\n"))
     (should-not szum-transform--pending))))

(ert-deftest szum-comments-test-region-only ()
  (with-temp-buffer
    (insert "// first\nfn a() {}\n\n// second\nfn b() {}\n")
    (setq major-mode 'rust-mode)
    (szum-test-activate-region
     (save-excursion
       (goto-char (point-min))
       (search-forward "// second")
       (match-beginning 0))
     (point-max))
    (szum-comments-tests--with-stubs
     (szum-test-transport 'anthropic '("// Second function.\nfn b() {}\n"))
     (szum-comments-region "deepseek-v4-pro" nil)
     (should (equal (buffer-string)
                    "// first\nfn a() {}\n\n// Second function.\nfn b() {}\n")))))

(ert-deftest szum-comments-test-region-without-active-region-refused ()
  (with-temp-buffer
    (insert "// old\n")
    (deactivate-mark)
    (should-error (szum-comments-region "deepseek-v4-pro" nil) :type 'user-error)))

(ert-deftest szum-comments-test-modified-buffer-discards ()
  (with-temp-buffer
    (insert "// old\nfn f() {}\n")
    (setq major-mode 'rust-mode)
    (szum-comments-tests--with-stubs
     (lambda (_url _headers _body on-success _on-error)
       (insert "X")
       (funcall on-success
                200
                (szum-test-response-body
                 'anthropic "// new\nfn f() {}\n")))
     (szum-comments "deepseek-v4-pro" nil)
     (should (equal (buffer-string) "// old\nfn f() {}\nX"))
     (should-not szum-transform--pending))))

(ert-deftest szum-comments-test-error-keeps-buffer ()
  (with-temp-buffer
    (insert "// old\nfn f() {}\n")
    (setq major-mode 'rust-mode)
    (szum-comments-tests--with-stubs
     (lambda (_url _headers _body _on-success on-error)
       (funcall on-error "boom"))
     (szum-comments "deepseek-v4-pro" nil)
     (should (equal (buffer-string) "// old\nfn f() {}\n"))
     (should-not szum-transform--pending))))

(ert-deftest szum-comments-test-concurrent-request-refused ()
  (with-temp-buffer
    (insert "// old\nfn f() {}\n")
    (setq major-mode 'rust-mode)
    (setq szum-transform--pending "szum-comments")
    (szum-comments-tests--with-stubs
     (lambda (&rest _) (error "no request expected"))
     (should-error (szum-comments "deepseek-v4-pro" nil) :type 'user-error))))

(ert-deftest szum-comments-test-blank-buffer-refused ()
  (with-temp-buffer
    (szum-comments-tests--with-stubs
     (lambda (&rest _) (error "no request expected"))
     (should-error (szum-comments "deepseek-v4-pro" nil) :type 'user-error))
    (should-not szum-transform--pending)))

(ert-deftest szum-comments-test-truncated-not-applied ()
  (with-temp-buffer
    (insert "// old\nfn f() {}\n")
    (setq major-mode 'rust-mode)
    (szum-comments-tests--with-stubs
     (szum-test-transport 'anthropic '(("// new\nfn f() {}" "max_tokens")))
     (szum-comments "deepseek-v4-pro" nil)
     (should (equal (buffer-string) "// old\nfn f() {}\n"))
     (should-not szum-transform--pending))))

(ert-deftest szum-comments-test-refusal-not-applied ()
  (with-temp-buffer
    (insert "// old\nfn f() {}\n")
    (setq major-mode 'rust-mode)
    (szum-comments-tests--with-stubs
     (szum-test-transport 'anthropic '(("I can't help with that." "refusal")))
     (szum-comments "deepseek-v4-pro" nil)
     (should (equal (buffer-string) "// old\nfn f() {}\n")))))

(ert-deftest szum-comments-test-missing-secret-resets-pending ()
  (with-temp-buffer
    (insert "// old\nfn f() {}\n")
    (setq major-mode 'rust-mode)
    (let ((szum-llm-credentials-file "/nonexistent/szum-emacs-creds.yaml")
          (process-environment (cons "DEEPSEEK_API_KEY=" process-environment)))
      (szum-test-reset)
      (cl-letf (((symbol-function 'szum-prompt-read-instructions)
                 (lambda (&optional _prompt) nil))
                (szum-llm-http-function
                 (lambda (&rest _) (error "no request expected"))))
        (should-error (szum-comments "deepseek-v4-pro" nil) :type 'user-error))
      (should-not szum-transform--pending))))

(ert-deftest szum-comments-test-cancel-then-result-ignored ()
  (with-temp-buffer
    (insert "// old\nfn f() {}\n")
    (setq major-mode 'rust-mode)
    (let (saved-success)
      (szum-comments-tests--with-stubs
       (lambda (_url _headers _body on-success _on-error)
         (setq saved-success on-success))
       (szum-comments "deepseek-v4-pro" nil)
       (should (equal szum-transform--pending "szum-comments"))
       (szum-comments-cancel)
       (should-not szum-transform--pending)
       (funcall saved-success
                200
                (szum-test-response-body 'anthropic "// new\nfn f() {}\n"))
       (should (equal (buffer-string) "// old\nfn f() {}\n"))))))

(ert-deftest szum-comments-test-garbage-body-clears-pending ()
  (with-temp-buffer
    (insert "// old\nfn f() {}\n")
    (setq major-mode 'rust-mode)
    (szum-comments-tests--with-stubs
     (lambda (_url _headers _body on-success _on-error)
       (funcall on-success 200 "<html>nope</html>"))
     (szum-comments "deepseek-v4-pro" nil)
     (should-not szum-transform--pending)
     (should (equal (buffer-string) "// old\nfn f() {}\n")))))

(ert-deftest szum-comments-test-edit-during-prompt-is-sent ()
  (with-temp-buffer
    (insert "// old\nfn f() {}\n")
    (setq major-mode 'rust-mode)
    (szum-comments-tests--with-stubs
     (szum-test-transport 'anthropic '("// new\nfn f() {}\n"))
     (cl-letf (((symbol-function 'szum-prompt-read-instructions)
                (lambda (&optional _prompt)
                  (goto-char (point-min))
                  (forward-line 1)
                  (insert "// added\n")
                  nil)))
       (szum-comments "deepseek-v4-pro" nil))
     (let ((message (szum-comments-tests--user-message)))
       ;; The span was captured as markers before the prompt, so the edit made
       ;; during the prompt is part of the text sent, not a shifted cut.
       (should (string-match-p "// added" message))
       (should (string-match-p "// old" message))
       (should (string-match-p "fn f() {}" message))))))

(ert-deftest szum-comments-test-region-span-follows-prompt-edit ()
  (with-temp-buffer
    (insert "// first\nfn a() {}\n\n// second\nfn b() {}\n")
    (szum-comments-tests--rust-comments)
    (szum-test-activate-region
     (save-excursion
       (goto-char (point-min))
       (search-forward "// second")
       (match-beginning 0))
     (point-max))
    (szum-comments-tests--with-stubs
     (szum-test-transport 'anthropic '("@1\n// Second, rewritten.\n--\n"))
     (cl-letf (((symbol-function 'szum-prompt-read-instructions)
                (lambda (&optional _prompt)
                  (goto-char (point-min))
                  (insert "PREFIX ")
                  nil)))
       (szum-comments-region "deepseek-v4-pro" nil))
     (let ((message (szum-comments-tests--user-message)))
       (should (string-match-p "\\`@1\n// second" message))
       (should-not (string-match-p "// first" message)))
     (should (equal (buffer-string)
                    (concat "PREFIX // first\n"
                            "fn a() {}\n"
                            "\n"
                            "// Second, rewritten.\n"
                            "fn b() {}\n"))))))

;;; Comment extraction path

(ert-deftest szum-comments-test-scan-comments ()
  (with-temp-buffer
    (insert "let url = \"http://example\"; // first\nfn f() {} // second\n")
    (szum-comments-tests--rust-comments)
    (let ((comments (szum-comments--scan-comments (point-min) (point-max))))
      (should (= 2 (length comments)))
      (should (equal (mapcar (lambda (comment) (plist-get comment :text))
                             comments)
                     '("// first" "// second")))
      (should (equal (mapcar (lambda (comment) (plist-get comment :open))
                             comments)
                     '("//" "//")))
      (dolist (comment comments)
        (should (equal (buffer-substring-no-properties
                        (plist-get comment :start) (plist-get comment :end))
                       (plist-get comment :text))))
      (should (= (plist-get (nth 0 comments) :start)
                 (save-excursion
                   (goto-char (point-min))
                   (search-forward "// first")
                   (match-beginning 0)))))))

(ert-deftest szum-comments-test-protected-comment-patterns ()
  (dolist (text '("#! /bin/sh"
                  "// -*- mode: rust -*-"
                  "// SPDX-License-Identifier: MIT"
                  "// spdx-license-identifier: mit"
                  "// Copyright 2020 Someone"
                  "#pragma once"
                  "x = 1  # noqa: E501"
                  "// eslint-disable-next-line"
                  "<!-- prettier-ignore -->"
                  "// @ts-ignore"
                  "//go:generate stringer"
                  ";;; Code:"
                  ";; Package-Requires: ((emacs \"27.1\"))"))
    (should (szum-comments--protected-comment-p text)))
  (should-not (szum-comments--protected-comment-p "// Adds two numbers.")))

(ert-deftest szum-comments-test-protected-comments-not-sent ()
  (with-temp-buffer
    (insert "#!/usr/bin/env python\n# SPDX-License-Identifier: MIT\n# Adds two numbers.\ndef add(a, b):\n    return a + b\n")
    (szum-comments-tests--hash-comments)
    (szum-comments-tests--with-stubs
     (szum-test-transport
      'anthropic '("@1\n# Adds two numbers and returns their sum.\n--\n"))
     (szum-comments "deepseek-v4-pro" nil)
     (let ((message (szum-comments-tests--user-message)))
       (should (string-match-p "Adds two numbers" message))
       (should-not (string-match-p "SPDX" message))
       (should-not (string-match-p "#!" message)))
     (should (equal (buffer-string)
                    (concat "#!/usr/bin/env python\n"
                            "# SPDX-License-Identifier: MIT\n"
                            "# Adds two numbers and returns their sum.\n"
                            "def add(a, b):\n"
                            "    return a + b\n"))))))

(ert-deftest szum-comments-test-all-protected-no-request ()
  (with-temp-buffer
    (insert "# SPDX-License-Identifier: MIT\n# Copyright 2020 Someone\n")
    (szum-comments-tests--hash-comments)
    (szum-comments-tests--with-stubs
     (lambda (&rest _) (error "no request expected"))
     (szum-test-with-messages
       (szum-comments "deepseek-v4-pro" nil)
       (should-not szum-transform--pending)
       (should (string-match-p "no comments found" szum-test-last-message))
       (should (equal (buffer-string)
                      (concat "# SPDX-License-Identifier: MIT\n"
                              "# Copyright 2020 Someone\n")))))))

(ert-deftest szum-comments-test-request-framing ()
  (with-temp-buffer
    (insert "// first\nfn a() {}\n\n// second\nfn b() {}\n")
    (szum-comments-tests--rust-comments)
    (szum-comments-tests--with-stubs
     (szum-test-transport 'anthropic '("@1\n// first\n--\n@2\n// second\n--\n"))
     (szum-comments "deepseek-v4-pro" nil)
     (let ((message (szum-comments-tests--user-message)))
       (should (string-match-p "\\`@1\n// first\n--\n" message))
       (should (string-match-p "\n==\n" message))
       (should (string-match-p "\n@2\n// second\n--\n" message))
       (should (string-match-p "fn a() {}" message))))))

(ert-deftest szum-comments-test-records-request-carries-instructions-once ()
  (with-temp-buffer
    (insert "// first\nfn a() {}\n")
    (szum-comments-tests--rust-comments)
    (szum-comments-tests--with-stubs
     (szum-test-transport 'anthropic '("@1\n// First, rewritten.\n--\n"))
     (cl-letf (((symbol-function 'szum-prompt-read-instructions)
                (lambda (&optional _prompt) "use short sentences")))
       (szum-comments "deepseek-v4-pro" nil))
     (let ((message (szum-comments-tests--user-message))
           (count 0)
           (start 0))
       ;; The shared plan puts the one instructions preamble before the
       ;; records, exactly once.
       (should (string-match-p
                "\\`Additional instructions from the user:\nuse short sentences\n\n@1\n"
                message))
       (while (string-match "Additional instructions" message start)
         (setq count (1+ count)
               start (match-end 0)))
       (should (= 1 count))))))

(ert-deftest szum-comments-test-records-system-carries-language-conventions ()
  (with-temp-buffer
    (insert "// first\nfn a() {}\n")
    (szum-comments-tests--rust-comments)
    (szum-comments-tests--with-stubs
     (szum-test-transport 'anthropic '("@1\n// First, rewritten.\n--\n"))
     (szum-comments "deepseek-v4-pro" nil)
     (let ((system (szum-test-request-field 'system)))
       (should (string-match-p "Output convention: this is Rust" system))
       (should (string-match-p "rustdoc" system))))))

(ert-deftest szum-comments-test-narrowing-restricts-records-request ()
  (with-temp-buffer
    (insert "// hidden\nfn h() {}\n\n// visible\nfn v() {}\n")
    (szum-comments-tests--rust-comments)
    (narrow-to-region
     (save-excursion
       (goto-char (point-min))
       (search-forward "// visible")
       (match-beginning 0))
     (point-max))
    (szum-comments-tests--with-stubs
     (szum-test-transport 'anthropic '("@1\n// Visible, documented.\n--\n"))
     (szum-comments "deepseek-v4-pro" nil)
     (let ((message (szum-comments-tests--user-message)))
       (should (string-match-p "\\`@1\n// visible" message))
       (should-not (string-match-p "hidden" message)))
     (widen)
     (should (equal (buffer-string)
                    (concat "// hidden\nfn h() {}\n"
                            "\n"
                            "// Visible, documented.\nfn v() {}\n"))))))

(ert-deftest szum-comments-test-narrowing-restricts-whole-span-request ()
  (with-temp-buffer
    (insert "hidden text\nVISIBLE\n")
    (setq major-mode 'rust-mode)
    (narrow-to-region
     (save-excursion
       (goto-char (point-min))
       (search-forward "VISIBLE")
       (match-beginning 0))
     (point-max))
    (szum-comments-tests--with-stubs
     (szum-test-transport 'anthropic '("visible text\n"))
     (szum-comments "deepseek-v4-pro" nil)
     (let ((message (szum-comments-tests--user-message)))
       (should (string-match-p "VISIBLE" message))
       (should-not (string-match-p "hidden" message)))
     (widen)
     (should (equal (buffer-string) "hidden text\nvisible text\n")))))

(ert-deftest szum-comments-test-request-budget-counts-system ()
  (with-temp-buffer
    (insert (make-string 200000 ?x))
    (setq major-mode 'rust-mode)
    (szum-comments-tests--with-stubs
     (szum-test-transport 'anthropic '("short reply\n"))
     (szum-comments "opus-5.5" nil)
     (let* ((request (car szum-test-requests))
            (system (alist-get 'system request))
            (user (alist-get 'content
                             (car (alist-get 'messages request))))
            (granted (szum-llm-granted-tokens
                      (szum-llm-request-budget
                       (szum-llm-model-spec "opus-5.5") user nil system)))
            (cap (szum-test-request-field 'max_tokens)))
       (should (= szum-test-transport-count 1))
       (should (= cap granted))
       ;; The old hardcoded request budget was 32768; the granted one grows
       ;; with the request because the system prompt is counted too.
       (should (> cap 32768))))))

(ert-deftest szum-comments-test-comment-reply-splices-both ()
  (with-temp-buffer
    (insert (concat "// adds two numbers\n"
                    "fn add(a: i32, b: i32) -> i32 {\n"
                    "    a + b\n"
                    "}\n"
                    "\n"
                    "// says hi\n"
                    "fn hi() {\n"
                    "    println!(\"hi\");\n"
                    "}\n"))
    (szum-comments-tests--rust-comments)
    (szum-comments-tests--with-stubs
     (szum-test-transport
      'anthropic '("@1\n/// Adds two numbers.\n--\n@2\n// Prints a greeting.\n--\n"))
     (szum-comments "deepseek-v4-pro" nil)
     (should (equal (buffer-string)
                    (concat "/// Adds two numbers.\n"
                            "fn add(a: i32, b: i32) -> i32 {\n"
                            "    a + b\n"
                            "}\n"
                            "\n"
                            "// Prints a greeting.\n"
                            "fn hi() {\n"
                            "    println!(\"hi\");\n"
                            "}\n")))
     (should-not szum-transform--pending))))

(ert-deftest szum-comments-test-comment-reply-missing-id-untouched ()
  (with-temp-buffer
    (insert "// first\nfn a() {}\n\n// second\nfn b() {}\n")
    (szum-comments-tests--rust-comments)
    (szum-comments-tests--with-stubs
     (szum-test-transport 'anthropic '("@1\n// First, rewritten.\n--\n"))
     (szum-comments "deepseek-v4-pro" nil)
     (should (equal (buffer-string)
                    "// First, rewritten.\nfn a() {}\n\n// second\nfn b() {}\n")))))

(ert-deftest szum-comments-test-comment-reply-must-be-comment ()
  (with-temp-buffer
    (insert "// old\nfn f() {}\n")
    (szum-comments-tests--rust-comments)
    (szum-test-clean-result-buffer)
    (szum-comments-tests--with-stubs
     (szum-test-transport
      'anthropic '("@1\nI cannot help with that.\n--\n"))
     (szum-comments "deepseek-v4-pro" nil)
     (should (equal (buffer-string) "// old\nfn f() {}\n"))
     (let ((result (szum-comments-tests--result-buffer)))
       (should result)
       (with-current-buffer result
         (should (string-match-p "I cannot help" (buffer-string)))
         (should (string-match-p "could not apply" header-line-format)))))))

(ert-deftest szum-comments-test-multiline-line-reply-applied ()
  (with-temp-buffer
    (insert "// old\nfn f() {}\n")
    (szum-comments-tests--rust-comments)
    (szum-comments-tests--with-stubs
     (szum-test-transport
      'anthropic '("@1\n// Adds two numbers.\n// Writes the sum to stdout on success.\n--\n"))
     (szum-comments "deepseek-v4-pro" nil)
     (should (equal (buffer-string)
                    (concat "// Adds two numbers.\n"
                            "// Writes the sum to stdout on success.\n"
                            "fn f() {}\n")))
     (should-not szum-transform--pending))))

(ert-deftest szum-comments-test-multiline-reply-with-bare-line-refused ()
  (with-temp-buffer
    (insert "// old\nfn f() {}\n")
    (szum-comments-tests--rust-comments)
    (szum-test-clean-result-buffer)
    (szum-comments-tests--with-stubs
     (szum-test-transport
      'anthropic '("@1\n// Adds two numbers.\nbare injected code()\n--\n"))
     (szum-comments "deepseek-v4-pro" nil)
     (should (equal (buffer-string) "// old\nfn f() {}\n"))
     (should-not szum-transform--pending)
     (let ((result (szum-comments-tests--result-buffer)))
       (should result)
       (with-current-buffer result
         (should (string-match-p "bare injected code()" (buffer-string)))
         (should (string-match-p "could not apply" header-line-format)))))))

(ert-deftest szum-comments-test-block-reply-missing-closer-refused ()
  (with-temp-buffer
    (insert "f x = x {- old note -} + 1\n")
    (szum-comments-tests--haskell-block-comments)
    (szum-test-clean-result-buffer)
    (szum-comments-tests--with-stubs
     (szum-test-transport
      'anthropic '("@1\n{- | Old note, documented.\n--\n"))
     (szum-comments "deepseek-v4-pro" nil)
     (should (equal (buffer-string) "f x = x {- old note -} + 1\n"))
     (should-not szum-transform--pending)
     (let ((result (szum-comments-tests--result-buffer)))
       (should result)
       (with-current-buffer result
         (should (string-match-p "could not apply" header-line-format)))))))

(ert-deftest szum-comments-test-haskell-block-reply-applied ()
  (with-temp-buffer
    (insert "-- | Summary.\nfn f() {}\n")
    (szum-comments-tests--haskell-comments)
    (szum-comments-tests--with-stubs
     (szum-test-transport
      'anthropic
      '("@1\n{- | Summary.\n     Extended description.\n-}\n--\n"))
     (szum-comments "deepseek-v4-pro" nil)
     (should (equal (buffer-string)
                    (concat "{- | Summary.\n"
                            "     Extended description.\n"
                            "-}\n"
                            "fn f() {}\n")))
     (should-not szum-transform--pending))))

(ert-deftest szum-comments-test-haskell-block-reply-with-bare-line-refused ()
  (with-temp-buffer
    (insert "-- | Summary.\nfn f() {}\n")
    (szum-comments-tests--haskell-comments)
    (szum-test-clean-result-buffer)
    (szum-comments-tests--with-stubs
     (szum-test-transport
      'anthropic
      '("@1\n{- | Summary. -}\nbare code line -}\n--\n"))
     (szum-comments "deepseek-v4-pro" nil)
     (should (equal (buffer-string) "-- | Summary.\nfn f() {}\n"))
     (should-not szum-transform--pending)
     (let ((result (szum-comments-tests--result-buffer)))
       (should result)
       (with-current-buffer result
         (should (string-match-p "bare code line" (buffer-string)))
         (should (string-match-p "could not apply" header-line-format)))))))

(ert-deftest szum-comments-test-no-comment-syntax-falls-back ()
  (with-temp-buffer
    (insert "fn main() {}\n")
    (szum-comments-tests--with-stubs
     (szum-test-transport 'anthropic '("fn main() {}\n// entry point\n"))
     (szum-comments "deepseek-v4-pro" nil)
     (let ((message (szum-comments-tests--user-message)))
       (should (string-match-p "fn main() {}" message))
       (should-not (string-match-p "@1" message)))
     (should (equal (buffer-string) "fn main() {}\n// entry point\n")))))

(ert-deftest szum-comments-test-whole-span-fallback-preserves-edge-whitespace ()
  (with-temp-buffer
    (insert "\n\n    fn main() {}\n")
    (szum-comments-tests--with-stubs
     (szum-test-transport 'anthropic '("fn main() {}\n// entry point\n"))
     (szum-comments "deepseek-v4-pro" nil)
     (should (equal (buffer-string)
                    "\n\n    fn main() {}\n// entry point\n")))))

(ert-deftest szum-comments-test-no-comments-no-request ()
  (with-temp-buffer
    (insert "fn f() {}\n")
    (szum-comments-tests--rust-comments)
    (szum-comments-tests--with-stubs
     (lambda (&rest _) (error "no request expected"))
     (szum-test-with-messages
       (szum-comments "deepseek-v4-pro" nil)
       (should-not szum-transform--pending)
       (should (string-match-p "no comments found" szum-test-last-message))))))

(ert-deftest szum-comments-test-region-uses-comment-path ()
  (with-temp-buffer
    (insert "// first\nfn a() {}\n\n// second\nfn b() {}\n")
    (szum-comments-tests--rust-comments)
    (szum-test-activate-region
     (save-excursion
       (goto-char (point-min))
       (search-forward "// second")
       (match-beginning 0))
     (point-max))
    (szum-comments-tests--with-stubs
     (szum-test-transport 'anthropic '("@1\n// Second, documented.\n--\n"))
     (szum-comments-region "deepseek-v4-pro" nil)
     (let ((message (szum-comments-tests--user-message)))
       (should (string-match-p "\\`@1\n// second" message))
       (should-not (string-match-p "// first" message)))
     (should (equal (buffer-string)
                    (concat "// first\n"
                            "fn a() {}\n"
                            "\n"
                            "// Second, documented.\n"
                            "fn b() {}\n"))))))

(ert-deftest szum-comments-test-comment-reply-truncated-not-applied ()
  (with-temp-buffer
    (insert "// old\nfn f() {}\n")
    (szum-comments-tests--rust-comments)
    (szum-comments-tests--with-stubs
     (szum-test-transport 'anthropic '(("@1\n// new\n--\n" "max_tokens")))
     (szum-comments "deepseek-v4-pro" nil)
     (should (equal (buffer-string) "// old\nfn f() {}\n"))
     (should-not szum-transform--pending))))

(ert-deftest szum-comments-test-haskell-haddock-open ()
  (with-temp-buffer
    (insert "-- | Documents the value.\n")
    (set-syntax-table (make-syntax-table))
    (modify-syntax-entry ?- ". 124b")
    (modify-syntax-entry ?\n "> b")
    (setq-local major-mode 'haskell-mode)
    (setq-local comment-start "--")
    (setq-local comment-end "")
    (comment-normalize-vars)
    (let ((comment (car (szum-comments--scan-comments
                         (point-min) (point-max)))))
      (should (equal (plist-get comment :open) "-- |")))))

(ert-deftest szum-comments-test-haskell-block-comment ()
  (with-temp-buffer
    (insert "f x = x {- old note -} + 1\n")
    (szum-comments-tests--haskell-block-comments)
    (szum-comments-tests--with-stubs
     (szum-test-transport
      'anthropic '("@1\n{- | Old note, documented. -}\n--\n"))
     (szum-comments "deepseek-v4-pro" nil)
     (should (equal (buffer-string)
                    "f x = x {- | Old note, documented. -} + 1\n")))))

(ert-deftest szum-comments-test-parse-reply-drops-malformed ()
  (should (equal (szum-comments--parse-reply
                  "Here you go:\n@1\n// first\n--\n==\n@2\n// second\n")
                 '((1 . "// first"))))
  (should-not (szum-comments--parse-reply "no records here")))

(ert-deftest szum-comments-test-duplicate-reply-block-rejected ()
  (with-temp-buffer
    (insert "// first\nfn a() {}\n")
    (szum-comments-tests--rust-comments)
    (szum-comments-tests--with-stubs
     (szum-test-transport 'anthropic '("@1\n// A.\n--\n@1\n// B.\n--\n"))
     (szum-comments "deepseek-v4-pro" nil)
     (should (equal (buffer-string) "// first\nfn a() {}\n"))
     (should-not szum-transform--pending))))

(ert-deftest szum-comments-test-reply-without-blocks-leaves-buffer ()
  (with-temp-buffer
    (insert "// first\nfn a() {}\n")
    (szum-comments-tests--rust-comments)
    (szum-comments-tests--with-stubs
     (szum-test-transport 'anthropic '("nothing useful"))
     (szum-comments "deepseek-v4-pro" nil)
     (should (equal (buffer-string) "// first\nfn a() {}\n")))))

(provide 'szum-comments-tests)
;;; szum-comments-tests.el ends here
