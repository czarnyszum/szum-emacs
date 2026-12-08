;;; szum-prompt-tests.el --- Tests for szum-prompt  -*- lexical-binding: t; -*-

;;; Commentary:

;; Covers prompt assembly order, blank handling and the instructions prompt.
;; No buffer or network access is needed.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'szum-prompt)

(ert-deftest szum-prompt-test-join ()
  (should (equal (szum-prompt-join '("a" nil "" "  \n" "b")) "a\n\nb"))
  (should (equal (szum-prompt-join "single") "single"))
  (should (equal (szum-prompt-join '((("nested" "blocks"))))
                 "nested\n\nblocks"))
  (should-not (szum-prompt-join nil))
  (should-not (szum-prompt-join '("" " \n"))))

(ert-deftest szum-prompt-test-system-joins-constitution-and-conventions ()
  (should (equal (szum-prompt-system "CONST" "CONV") "CONST\n\nCONV"))
  (should (equal (szum-prompt-system "CONST") "CONST"))
  (should (equal (szum-prompt-system '("A" "B") '("C"))
                 "A\n\nB\n\nC"))
  (should (equal (szum-prompt-system "CONST" "  ") "CONST")))

(ert-deftest szum-prompt-test-system-empty-signals ()
  (should-error (szum-prompt-system nil) :type 'user-error)
  (should-error (szum-prompt-system "" '("  ")) :type 'user-error))

(ert-deftest szum-prompt-test-instructions-block ()
  (should (equal (szum-prompt-instructions-block "  be terse  ")
                 "Additional instructions from the user:\nbe terse"))
  (should-not (szum-prompt-instructions-block nil))
  (should-not (szum-prompt-instructions-block "  \n")))

(ert-deftest szum-prompt-test-user-order ()
  (should (equal (szum-prompt-user "INSTR" nil "BODY")
                 "Additional instructions from the user:\nINSTR\n\nBODY"))
  (should (equal (szum-prompt-user "INSTR" '("CTX1" "CTX2") "BODY")
                 (concat "Additional instructions from the user:\nINSTR\n\n"
                         "CTX1\n\nCTX2\n\nBODY")))
  (should (equal (szum-prompt-user nil "CTX" "BODY") "CTX\n\nBODY")))

(ert-deftest szum-prompt-test-user-without-instructions ()
  (let ((message (szum-prompt-user nil nil "BODY")))
    (should (equal message "BODY"))
    (should-not (string-match-p "Additional instructions" message))))

(ert-deftest szum-prompt-test-user-blank-body-message ()
  (dolist (body '("" "  \n" nil))
    (let ((message (condition-case err
                       (progn (szum-prompt-user nil nil body) nil)
                     (user-error (error-message-string err)))))
      (should (equal message "there is no text to rewrite"))))
  ;; The text commands assemble through `szum-prompt-plan', so a blank
  ;; selection surfaces this same plain message.
  (let ((message (condition-case err
                     (progn (szum-prompt-plan :constitution "C" :body "  ")
                            nil)
                   (user-error (error-message-string err)))))
    (should (equal message "there is no text to rewrite"))))

(ert-deftest szum-prompt-test-plan ()
  (let ((plan (szum-prompt-plan :constitution "CONST"
                                :conventions "CONV"
                                :instructions "INSTR"
                                :context '("CTX")
                                :body "BODY")))
    (should (equal (plist-get plan :system) "CONST\n\nCONV"))
    (should (equal (plist-get plan :user)
                   (concat "Additional instructions from the user:\nINSTR"
                           "\n\nCTX\n\nBODY"))))
  (should-error (szum-prompt-plan) :type 'user-error))

(ert-deftest szum-prompt-test-heading-is-spelled-once ()
  ;; Scan every `lisp/*.el', not just the file that defines the heading:
  ;; copying the literal into another module must fail this test.
  (let* ((library (locate-library "szum-prompt"))
         (directory (file-name-directory library))
         (files (directory-files directory t "\\.el\\'"))
         (hits nil))
    (should library)
    (should files)
    (dolist (file files)
      (with-temp-buffer
        (insert-file-contents file)
        (goto-char (point-min))
        (while (search-forward "Additional instructions from the user:" nil t)
          (push (file-name-nondirectory file) hits))))
    (should (equal hits '("szum-prompt.el"))))
  (should-not
   (string-match-p "Additional instructions"
                   (plist-get (szum-prompt-plan :constitution "C" :body "x")
                              :user))))

(ert-deftest szum-prompt-test-read-instructions ()
  (let ((captured nil)
        (prompt nil))
    (cl-letf (((symbol-function 'read-string)
               (lambda (prompt-arg &optional _initial history &rest _)
                 (setq prompt prompt-arg)
                 (setq captured history)
                 "  be terse  ")))
      (should (equal (szum-prompt-read-instructions) "be terse"))
      (should (eq captured 'szum-prompt-instructions-history))
      (should (string-match-p "Additional instructions" prompt))
      (szum-prompt-read-instructions "Additional instructions: ")
      (should (equal prompt "Additional instructions: ")))))

(ert-deftest szum-prompt-test-read-instructions-blank-is-nil ()
  (cl-letf (((symbol-function 'read-string)
             (lambda (&rest _) "   ")))
    (should-not (szum-prompt-read-instructions))))

(provide 'szum-prompt-tests)
;;; szum-prompt-tests.el ends here
