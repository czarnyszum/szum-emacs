;;; szum-comments-tests.el --- Tests for the szum-comments plugins  -*- lexical-binding: t; -*-

;;; Commentary:

;; Covers language detection, the comment scan and protection, and the
;; record/reply protocol end to end through the shared request runner, with a
;; stubbed transport, so no network access is needed.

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
             ((symbol-function 'szum-prompt-read-instructions)
              (lambda (&optional _prompt) nil))
             ((symbol-function 'szum-llm-require-secret)
              (lambda (_name) "test-key"))
             (szum-llm-http-function ,transport))
     ,@body))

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

(defun szum-comments-tests--request-user-message (body)
  "Return the user message carried by the JSON transport BODY."
  (let* ((request (szum-llm-parse-json (decode-coding-string body 'utf-8)))
         (messages (alist-get 'messages request)))
    (alist-get 'content (car messages))))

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
    (let (message)
      (szum-comments-tests--with-stubs
       (lambda (_url _headers body on-success _on-error)
         (setq message (szum-comments-tests--request-user-message body))
         (funcall on-success 200 (szum-comments-tests--anthropic-body "// src\n")))
       (cl-letf (((symbol-function 'szum-prompt-read-instructions)
                  (lambda (&optional _prompt) "be terse")))
         (szum-comments)))
      (should (string-match-p "Additional instructions" message))
      (should (string-match-p "be terse" message))
      (should (string-match-p "Language: Rust" message)))))

(ert-deftest szum-comments-test-user-message-without-instructions ()
  (with-temp-buffer
    (insert "// src\n")
    (setq major-mode 'rust-mode)
    (let (message)
      (szum-comments-tests--with-stubs
       (lambda (_url _headers body on-success _on-error)
         (setq message (szum-comments-tests--request-user-message body))
         (funcall on-success 200 (szum-comments-tests--anthropic-body "// src\n")))
       (szum-comments))
      (should-not (string-match-p "Additional instructions" message))
      (should (string-match-p "// src" message)))))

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
     (should-not szum-transform--pending))))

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
     (should-not szum-transform--pending))))

(ert-deftest szum-comments-test-error-keeps-buffer ()
  (with-temp-buffer
    (insert "// old\nfn f() {}\n")
    (setq major-mode 'rust-mode)
    (szum-comments-tests--with-stubs
     (lambda (_url _headers _body _on-success on-error)
       (funcall on-error "boom"))
     (szum-comments)
     (should (equal (buffer-string) "// old\nfn f() {}\n"))
     (should-not szum-transform--pending))))

(ert-deftest szum-comments-test-concurrent-request-refused ()
  (with-temp-buffer
    (insert "// old\nfn f() {}\n")
    (setq major-mode 'rust-mode)
    (setq szum-transform--pending "szum-comments")
    (szum-comments-tests--with-stubs
     (lambda (&rest _) (error "no request expected"))
     (should-error (szum-comments) :type 'user-error))))

(ert-deftest szum-comments-test-blank-buffer-refused ()
  (with-temp-buffer
    (szum-comments-tests--with-stubs
     (lambda (&rest _) (error "no request expected"))
     (should-error (szum-comments) :type 'user-error))
    (should-not szum-transform--pending)))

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
     (should-not szum-transform--pending))))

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
                ((symbol-function 'szum-prompt-read-instructions)
                 (lambda (&optional _prompt) nil)))
        (should-error (szum-comments) :type 'user-error))
      (should-not szum-transform--pending))))

(ert-deftest szum-comments-test-cancel-then-result-ignored ()
  (with-temp-buffer
    (insert "// old\nfn f() {}\n")
    (setq major-mode 'rust-mode)
    (let (saved-success)
      (szum-comments-tests--with-stubs
       (lambda (_url _headers _body on-success _on-error)
         (setq saved-success on-success))
       (szum-comments)
       (should (equal szum-transform--pending "szum-comments"))
       (szum-comments-cancel)
       (should-not szum-transform--pending)
       (funcall saved-success 200
                (szum-comments-tests--body-with-stop
                 "// new\nfn f() {}\n" "end_turn"))
       (should (equal (buffer-string) "// old\nfn f() {}\n"))))))

(ert-deftest szum-comments-test-garbage-body-clears-pending ()
  (with-temp-buffer
    (insert "// old\nfn f() {}\n")
    (setq major-mode 'rust-mode)
    (szum-comments-tests--with-stubs
     (lambda (_url _headers _body on-success _on-error)
       (funcall on-success 200 "<html>nope</html>"))
     (szum-comments)
     (should-not szum-transform--pending)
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
                  ((symbol-function 'szum-prompt-read-instructions)
                   (lambda (&optional _prompt)
                     (goto-char (point-min))
                     (forward-line 1)
                     (insert "// added\n")
                     nil))
                  ((symbol-function 'szum-llm-require-secret)
                   (lambda (_name) "test-key")))
          (szum-comments)))
      (should (string-match-p "// added" sent)))))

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
    (let (sent)
      (szum-comments-tests--with-stubs
       (lambda (_url _headers body on-success _on-error)
         (setq sent (szum-comments-tests--request-user-message body))
         (funcall on-success
                  200
                  (szum-comments-tests--anthropic-body
                   "@1\n# Adds two numbers and returns their sum.\n--\n")))
       (szum-comments)
       (should sent)
       (should (string-match-p "Adds two numbers" sent))
       (should-not (string-match-p "SPDX" sent))
       (should-not (string-match-p "#!" sent))
       (should (equal (buffer-string)
                      (concat "#!/usr/bin/env python\n"
                              "# SPDX-License-Identifier: MIT\n"
                              "# Adds two numbers and returns their sum.\n"
                              "def add(a, b):\n"
                              "    return a + b\n")))))))

(ert-deftest szum-comments-test-all-protected-no-request ()
  (with-temp-buffer
    (insert "# SPDX-License-Identifier: MIT\n# Copyright 2020 Someone\n")
    (szum-comments-tests--hash-comments)
    (let ((requested nil))
      (szum-comments-tests--with-stubs
       (lambda (&rest _) (setq requested t))
       (cl-letf (((symbol-function 'message) (lambda (&rest _) nil)))
         (szum-comments)
         (should-not requested)
         (should-not szum-transform--pending)
         (should (equal (buffer-string)
                        (concat "# SPDX-License-Identifier: MIT\n"
                                "# Copyright 2020 Someone\n"))))))))

(ert-deftest szum-comments-test-request-framing ()
  (with-temp-buffer
    (insert "// first\nfn a() {}\n\n// second\nfn b() {}\n")
    (szum-comments-tests--rust-comments)
    (let (sent)
      (szum-comments-tests--with-stubs
       (lambda (_url _headers body _on-success _on-error)
         (setq sent (szum-comments-tests--request-user-message body)))
       (szum-comments))
      (should (string-match-p "\\`@1\n// first\n--\n" sent))
      (should (string-match-p "\n==\n" sent))
      (should (string-match-p "\n@2\n// second\n--\n" sent))
      (should (string-match-p "fn a() {}" sent)))))

(ert-deftest szum-comments-test-records-request-carries-instructions-once ()
  (with-temp-buffer
    (insert "// first\nfn a() {}\n")
    (szum-comments-tests--rust-comments)
    (let (sent)
      (szum-comments-tests--with-stubs
       (lambda (_url _headers body on-success _on-error)
         (setq sent (szum-comments-tests--request-user-message body))
         (funcall on-success
                  200
                  (szum-comments-tests--anthropic-body
                   "@1\n// First, rewritten.\n--\n")))
       (cl-letf (((symbol-function 'szum-prompt-read-instructions)
                  (lambda (&optional _prompt) "use short sentences")))
         (szum-comments)))
      ;; The shared plan puts the one instructions preamble before the records,
      ;; exactly once.
      (should (string-match-p
               "\\`Additional instructions from the user:\nuse short sentences\n\n@1\n"
               sent))
      (let ((count 0)
            (start 0))
        (while (string-match "Additional instructions" sent start)
          (setq count (1+ count)
                start (match-end 0)))
        (should (= 1 count))))))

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
     (szum-comments-tests--stub-transport
      "@1\n/// Adds two numbers.\n--\n@2\n// Prints a greeting.\n--\n")
     (szum-comments)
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
     (szum-comments-tests--stub-transport "@1\n// First, rewritten.\n--\n")
     (szum-comments)
     (should (equal (buffer-string)
                    "// First, rewritten.\nfn a() {}\n\n// second\nfn b() {}\n")))))

(ert-deftest szum-comments-test-comment-reply-must-be-comment ()
  (with-temp-buffer
    (insert "// old\nfn f() {}\n")
    (szum-comments-tests--rust-comments)
    (szum-comments-tests--with-stubs
     (szum-comments-tests--stub-transport "@1\nI cannot help with that.\n--\n")
     (szum-comments)
     (should (equal (buffer-string) "// old\nfn f() {}\n"))
     (let ((result (get-buffer "*szum-transform result*")))
       (should result)
       (should (with-current-buffer result
                 (string-match-p "I cannot help" (buffer-string))))))))

(ert-deftest szum-comments-test-no-comment-syntax-falls-back ()
  (with-temp-buffer
    (insert "fn main() {}\n")
    (let (sent)
      (szum-comments-tests--with-stubs
       (lambda (_url _headers body on-success _on-error)
         (setq sent (szum-comments-tests--request-user-message body))
         (funcall on-success
                  200
                  (szum-comments-tests--anthropic-body
                   "fn main() {}\n// entry point\n")))
       (szum-comments)
       (should sent)
       (should (string-match-p "fn main() {}" sent))
       (should-not (string-match-p "@1" sent))
       (should (equal (buffer-string) "fn main() {}\n// entry point\n"))))))

(ert-deftest szum-comments-test-whole-span-fallback-preserves-edge-whitespace ()
  (with-temp-buffer
    (insert "\n\n    fn main() {}\n")
    (szum-comments-tests--with-stubs
     (szum-comments-tests--stub-transport "fn main() {}\n// entry point\n")
     (szum-comments)
     (should (equal (buffer-string)
                    "\n\n    fn main() {}\n// entry point\n")))))

(ert-deftest szum-comments-test-no-comments-no-request ()
  (with-temp-buffer
    (insert "fn f() {}\n")
    (szum-comments-tests--rust-comments)
    (let ((requested nil)
          last-message)
      (szum-comments-tests--with-stubs
       (lambda (&rest _) (setq requested t))
       (cl-letf (((symbol-function 'message)
                  (lambda (format-string &rest args)
                    (setq last-message (apply #'format format-string args)))))
         (szum-comments)
         (should-not requested)
         (should-not szum-transform--pending)
         (should (string-match-p "no comments found" last-message)))))))

(ert-deftest szum-comments-test-region-uses-comment-path ()
  (with-temp-buffer
    (insert "// first\nfn a() {}\n\n// second\nfn b() {}\n")
    (szum-comments-tests--rust-comments)
    (let ((beg (save-excursion
                 (goto-char (point-min))
                 (search-forward "// second")
                 (match-beginning 0)))
          (end (point-max))
          sent)
      (szum-comments-tests--with-stubs
       (lambda (_url _headers body on-success _on-error)
         (setq sent (szum-comments-tests--request-user-message body))
         (funcall on-success
                  200
                  (szum-comments-tests--anthropic-body
                   "@1\n// Second, documented.\n--\n")))
       (szum-comments-region beg end)
       (should (string-match-p "\\`@1\n// second" sent))
       (should-not (string-match-p "// first" sent))
       (should (equal (buffer-string)
                      (concat "// first\n"
                              "fn a() {}\n"
                              "\n"
                              "// Second, documented.\n"
                              "fn b() {}\n")))))))

(ert-deftest szum-comments-test-comment-reply-truncated-not-applied ()
  (with-temp-buffer
    (insert "// old\nfn f() {}\n")
    (szum-comments-tests--rust-comments)
    (szum-comments-tests--with-stubs
     (lambda (_url _headers _body on-success _on-error)
       (funcall on-success 200
                (szum-comments-tests--body-with-stop
                 "@1\n// new\n--\n" "max_tokens")))
     (szum-comments)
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
    (set-syntax-table (make-syntax-table))
    (modify-syntax-entry ?\{ "<")
    (modify-syntax-entry ?\} ">")
    (setq-local major-mode 'haskell-mode)
    (setq-local comment-start "{-")
    (setq-local comment-end "-}")
    (comment-normalize-vars)
    (szum-comments-tests--with-stubs
     (szum-comments-tests--stub-transport
      "@1\n{- | Old note, documented. -}\n--\n")
     (szum-comments)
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
     (szum-comments-tests--stub-transport
      "@1\n// A.\n--\n@1\n// B.\n--\n")
     (szum-comments)
     (should (equal (buffer-string) "// first\nfn a() {}\n"))
     (should-not szum-transform--pending))))

(ert-deftest szum-comments-test-reply-without-blocks-leaves-buffer ()
  (with-temp-buffer
    (insert "// first\nfn a() {}\n")
    (szum-comments-tests--rust-comments)
    (szum-comments-tests--with-stubs
     (szum-comments-tests--stub-transport "nothing useful")
     (szum-comments)
     (should (equal (buffer-string) "// first\nfn a() {}\n")))))

(provide 'szum-comments-tests)
;;; szum-comments-tests.el ends here
