;;; run-tests.el --- ERT runner for szum-emacs  -*- lexical-binding: t; -*-

;;; Commentary:

;; Usage: emacs -Q --batch -L lisp -l test/run-tests.el
;;
;; Every test/szum-*-tests.el is loaded, so a new module adds its test file
;; without touching this runner.

;;; Code:

(require 'ert)

(let ((directory (file-name-directory (or load-file-name buffer-file-name))))
  (add-to-list 'load-path (expand-file-name "../lisp" directory))
  (add-to-list 'load-path directory)
  (dolist (file (sort (directory-files directory t "\\`szum-.*-tests\\.el\\'")
                      #'string<))
    (load file nil t)))

(ert-run-tests-batch-and-exit)

;;; run-tests.el ends here
