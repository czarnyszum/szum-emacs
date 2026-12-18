;;; szum-specs-tests.el --- Tests for the szumSpec block scanner  -*- lexical-binding: t; -*-

;;; Commentary:

;; Offline tests for `szum-specs': whole-pin and marked-pin block ranges,
;; preamble handling, multiple blocks, multi-line bodies, trailing blank
;; separator lines, LF/CRLF line splitting, denied blocks, exact marker-line
;; matching and the active/marked predicates.  Every function tested here is
;; pure, so no buffer or transport is involved.

;;; Code:

(require 'ert)
(require 'szum-specs)

;;; Helpers

(defun szum-specs-test-shape (block)
  "Return BLOCK's contract fields as a comparable list.
The denial flag is normalised to t or nil."
  (list (plist-get block :kind)
        (plist-get block :line)
        (plist-get block :from-line)
        (plist-get block :to-line)
        (plist-get block :end-line)
        (and (plist-get block :denied) t)))

(defun szum-specs-test-shapes (text)
  "Return the shapes of the blocks returned for TEXT."
  (mapcar #'szum-specs-test-shape (szum-spec-blocks text)))

(defun szum-specs-test-active-shapes (text)
  "Return the shapes of the active blocks returned for TEXT."
  (mapcar #'szum-specs-test-shape (szum-spec-active-blocks text)))

(defun szum-specs-test-whole (to end denied)
  "Return the shape of a whole-pin block ending at TO and END."
  (list 'whole nil 1 to end (and denied t)))

(defun szum-specs-test-spec (line to end denied)
  "Return the shape of a spec block starting at LINE and ending at TO and END."
  (list 'spec line line to end (and denied t)))

;;; Tests

(ert-deftest szum-specs-test-empty-text ()
  "Empty or nil text has no blocks and no marker."
  (should-not (szum-spec-blocks ""))
  (should-not (szum-spec-blocks nil))
  (should-not (szum-spec-active-blocks ""))
  (should-not (szum-spec-marked-p ""))
  (should-not (szum-spec-marked-p nil)))

(ert-deftest szum-specs-test-forbidden-line-p ()
  "Only exact marker lines are forbidden; whitespace or extra text is not."
  (should (szum-spec-forbidden-line-p "szumSpec"))
  (should (szum-spec-forbidden-line-p "szumDenial"))
  (dolist (line '("" "szumSpec " " szumSpec" "\tszumSpec" "szumSpec\r"
                  "szumSpec extra" "szumspec" "SZUMSPEC" "szumDenial "
                  " szumDenial" "szumDenial reason" "szumSpecs"))
    (should-not (szum-spec-forbidden-line-p line))))

(ert-deftest szum-specs-test-whole-pin ()
  "A non-empty pin without szumSpec is one whole block spanning every line."
  (let ((text "(defun add (a b)\n  (+ a b))\n"))
    ;; Lines 1-2; the final terminator starts no extra line.
    (should (equal (szum-specs-test-shapes text)
                   (list (szum-specs-test-whole 2 2 nil))))
    (should-not (szum-spec-marked-p text))
    (should (equal (szum-specs-test-active-shapes text)
                   (list (szum-specs-test-whole 2 2 nil))))))

(ert-deftest szum-specs-test-whole-pin-ignores-near-markers ()
  "Indented, extended, wrong-case or prefixed marker text is ordinary text."
  (let ((text (concat "(ns demo)\n"
                      " szumSpec indented\n"
                      "szumSpec with text\n"
                      "szumDenial with text\n"
                      " szumDenial\n")))
    (should-not (szum-spec-marked-p text))
    (should (equal (szum-specs-test-shapes text)
                   (list (szum-specs-test-whole 5 5 nil))))))

(ert-deftest szum-specs-test-whole-pin-trailing-blanks ()
  "A whole block includes trailing blank lines in both end points."
  (let ((text "line one\nline two\n\n\n"))
    ;; Lines: 1 line one, 2 line two, 3 blank, 4 blank.
    (should (equal (szum-specs-test-shapes text)
                   (list (szum-specs-test-whole 4 4 nil)))))
  (let ((text "code\r\n\r\n"))
    ;; Lines: 1 code, 2 blank.
    (should (equal (szum-specs-test-shapes text)
                   (list (szum-specs-test-whole 2 2 nil))))))

(ert-deftest szum-specs-test-whole-pin-denied ()
  "A whole block is denied when it contains an exact szumDenial line."
  (let ((text "code\nszumDenial\n\n"))
    ;; Lines: 1 code, 2 szumDenial, 3 blank.
    (should (equal (szum-specs-test-shapes text)
                   (list (szum-specs-test-whole 3 3 t))))
    (should-not (szum-spec-active-blocks text)))
  (should (equal (szum-specs-test-shapes "szumDenial")
                 (list (szum-specs-test-whole 1 1 t))))
  (should (equal (szum-specs-test-shapes "code\n szumDenial\n")
                 (list (szum-specs-test-whole 2 2 nil)))))

(ert-deftest szum-specs-test-marked-pin-preamble ()
  "Preamble before the first szumSpec is not a block."
  (let ((text (concat "(ns demo)\n"
                      "\n"
                      "szumSpec\n"
                      "(defun parse-header (s)\n"
                      "  (length s))\n"
                      "\n")))
    ;; Lines: 1 ns, 2 blank, 3 marker, 4 defun, 5 body, 6 blank.
    (should (szum-spec-marked-p text))
    (should (equal (szum-specs-test-shapes text)
                   (list (szum-specs-test-spec 3 5 6 nil))))
    (should (equal (szum-specs-test-active-shapes text)
                   (list (szum-specs-test-spec 3 5 6 nil))))))

(ert-deftest szum-specs-test-marker-at-end-without-terminator ()
  "A marker at end of text without a final newline is a one-line block."
  (let ((text "preamble\nszumSpec"))
    (should (equal (szum-specs-test-shapes text)
                   (list (szum-specs-test-spec 2 2 2 nil))))))

(ert-deftest szum-specs-test-adjacent-markers ()
  "A block with no body is exactly its marker line."
  (let ((text "szumSpec\nszumSpec\nbody\n"))
    ;; Lines: 1 marker, 2 marker, 3 body.
    (should (equal (szum-specs-test-shapes text)
                   (list (szum-specs-test-spec 1 1 1 nil)
                         (szum-specs-test-spec 2 3 3 nil))))))

(ert-deftest szum-specs-test-multiple-specs-and-separators ()
  "Spec blocks exclude trailing blanks from :to-line but keep them in :end-line."
  (let ((text (concat "preamble\n"
                      "szumSpec\n"
                      "body a\n"
                      "body b\n"
                      "\n"
                      "  \t \n"
                      "szumSpec\n"
                      "body c\n"
                      "\n"
                      "szumSpec\n"
                      "last body\n"
                      "\n")))
    ;; Lines: 1 preamble; block 1 = 2..6 (to 4); block 2 = 7..9 (to 8);
    ;; block 3 = 10..12 (to 11).
    (should (equal (szum-specs-test-shapes text)
                   (list (szum-specs-test-spec 2 4 6 nil)
                         (szum-specs-test-spec 7 8 9 nil)
                         (szum-specs-test-spec 10 11 12 nil))))))

(ert-deftest szum-specs-test-trailing-blank-separators ()
  "Blank and whitespace-only separator lines are excluded from :to-line."
  (let ((text "szumSpec\nbody\n\n \t \n"))
    ;; Lines: 1 marker, 2 body, 3 blank, 4 spaces/tab.
    (should (equal (szum-specs-test-shapes text)
                   (list (szum-specs-test-spec 1 2 4 nil)))))
  (let ((text "szumSpec\n\n\n"))
    ;; Lines: 1 marker, 2 blank, 3 blank.
    (should (equal (szum-specs-test-shapes text)
                   (list (szum-specs-test-spec 1 1 3 nil))))))

(ert-deftest szum-specs-test-multiline-bodies ()
  "Multi-line code bodies and marker-like lines stay inside one spec block."
  (let ((text (concat "szumSpec\n"
                      "type Expr =\n"
                      "  | Num of int\n"
                      "  | Add of Expr * Expr\n"
                      "\n"
                      "  szumSpec indented is text\n"
                      "szumSpec trailing is text\n"
                      "szumDenial trailing is text\n"
                      "let rec eval e =\n"
                      "  match e with\n"
                      "  | Num n -> n\n"
                      "  | Add (a, b) -> eval a + eval b\n")))
    ;; Lines 1-12; only line 1 is an exact marker; line 12 is non-blank.
    (should (szum-spec-marked-p text))
    (should (equal (szum-specs-test-shapes text)
                   (list (szum-specs-test-spec 1 12 12 nil))))
    (should (equal (szum-specs-test-active-shapes text)
                   (list (szum-specs-test-spec 1 12 12 nil))))))

(ert-deftest szum-specs-test-exact-marker-only ()
  "Only the exact line starts or denial-marks a block."
  (let ((text (concat "szumSpec\n"
                      " szumSpec\n"
                      "szumSpec \n"
                      "szumSpec extra\n"
                      "szumSpecX\n")))
    ;; Lines 2-5 are ordinary body lines, not markers or denials.
    (should (equal (szum-specs-test-shapes text)
                   (list (szum-specs-test-spec 1 5 5 nil))))))

(ert-deftest szum-specs-test-denied-blocks ()
  "A szumDenial line in a block's extent denies only that block."
  (let ((text (concat "szumSpec\n"
                      "code 1\n"
                      "szumDenial\n"
                      "\n"
                      "szumSpec\n"
                      "code 2\n"
                      "\n"
                      "szumSpec\n"
                      "szumDenial\n"
                      "code 3\n"
                      "more\n")))
    ;; Lines 1-11; block 1 = 1..4 (to 3, denied); block 2 = 5..7 (to 6);
    ;; block 3 = 8..11 (to 11, denied).
    (should (equal (szum-specs-test-shapes text)
                   (list (szum-specs-test-spec 1 3 4 t)
                         (szum-specs-test-spec 5 6 7 nil)
                         (szum-specs-test-spec 8 11 11 t))))
    (should (equal (szum-specs-test-active-shapes text)
                   (list (szum-specs-test-spec 5 6 7 nil))))))

(ert-deftest szum-specs-test-denial-edge-cases ()
  "Denial lines are attributed only by block extent."
  ;; A denial after a blank separator still belongs to the block.
  (let ((text "szumSpec\ncode\n\nszumDenial\n"))
    ;; Lines: 1 marker, 2 code, 3 blank, 4 denial.
    (should (equal (szum-specs-test-shapes text)
                   (list (szum-specs-test-spec 1 4 4 t)))))
  ;; A denial in the preamble belongs to no block.
  (let ((text "szumDenial\nszumSpec\ncode\n"))
    ;; Lines: 1 denial, 2 marker, 3 code.
    (should (equal (szum-specs-test-shapes text)
                   (list (szum-specs-test-spec 2 3 3 nil)))))
  ;; A denial immediately before the next marker denies only the first block.
  (let ((text "szumSpec\ncode\nszumDenial\nszumSpec\ncode\n"))
    ;; Lines: 1 marker, 2 code, 3 denial, 4 marker, 5 code.
    (should (equal (szum-specs-test-shapes text)
                   (list (szum-specs-test-spec 1 3 3 t)
                         (szum-specs-test-spec 4 5 5 nil)))))
  ;; Indented or extended denial lines are ordinary text.
  (let ((text "szumSpec\n szumDenial\nszumDenial text\n"))
    (should (equal (szum-specs-test-shapes text)
                   (list (szum-specs-test-spec 1 3 3 nil))))))

(ert-deftest szum-specs-test-active-order ()
  "Active blocks preserve source order and drop every denied block."
  (let ((text (concat "szumSpec\n"
                      "one\n"
                      "szumDenial\n"
                      "szumSpec\n"
                      "two\n"
                      "szumSpec\n"
                      "three\n"
                      "szumDenial\n")))
    ;; Lines 1-8; blocks at 1..3, 4..5, 6..8.
    (should (equal (szum-specs-test-active-shapes text)
                   (list (szum-specs-test-spec 4 5 5 nil))))
    (should (equal (szum-specs-test-shapes text)
                   (list (szum-specs-test-spec 1 3 3 t)
                         (szum-specs-test-spec 4 5 5 nil)
                         (szum-specs-test-spec 6 8 8 t))))))

(ert-deftest szum-specs-test-crlf ()
  "CRLF terminators are stripped before marker matching and line ranges."
  (let ((text "szumSpec\r\nbody 1\r\n\r\nszumSpec\r\nbody 2\r\nszumDenial\r\n"))
    ;; Lines: 1 marker, 2 body 1, 3 blank, 4 marker, 5 body 2, 6 denial.
    (should (szum-spec-marked-p text))
    (should (equal (szum-specs-test-shapes text)
                   (list (szum-specs-test-spec 1 2 3 nil)
                         (szum-specs-test-spec 4 6 6 t)))))
  (let ((text "preamble\r\n\r\nszumSpec\r\nbody\r\n"))
    ;; Lines: 1 preamble, 2 blank, 3 marker, 4 body.
    (should (equal (szum-specs-test-shapes text)
                   (list (szum-specs-test-spec 3 4 4 nil)))))
  (should (equal (szum-specs-test-shapes "szumSpec\r\n")
                 (list (szum-specs-test-spec 1 1 1 nil)))))

(ert-deftest szum-specs-test-marked-predicate ()
  "Only an exact szumSpec line makes text marked."
  (should (szum-spec-marked-p "szumSpec"))
  (should (szum-spec-marked-p "before\nszumSpec\nafter\n"))
  (should (szum-spec-marked-p "szumSpec\r\nbody\r\n"))
  (should-not (szum-spec-marked-p "before\n szumSpec\nafter\n"))
  (should-not (szum-spec-marked-p "before\nszumSpec \nafter\n"))
  (should-not (szum-spec-marked-p "before\nszumSpec extra\nafter\n"))
  (should-not (szum-spec-marked-p "before\nszumDenial\nafter\n")))

(provide 'szum-specs-tests)
;;; szum-specs-tests.el ends here
