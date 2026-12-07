;;; run-tests.el --- ERT runner for szum-emacs  -*- lexical-binding: t; -*-

;;; Commentary:

;; Usage: emacs -Q --batch -L lisp -l test/run-tests.el

;;; Code:

(require 'ert)

(let ((directory (file-name-directory (or load-file-name buffer-file-name))))
  (add-to-list 'load-path (expand-file-name "../lisp" directory))
  (add-to-list 'load-path directory))

(require 'szum-llm-tests)
(require 'szum-comments-tests)

(ert-run-tests-batch-and-exit)

;;; run-tests.el ends here
