;;; szum-pinboard-tests.el --- Tests for the session pin substrate  -*- lexical-binding: t; -*-

;;; Commentary:

;; The session pin substrate: pin creation and lookup, id allocation,
;; render order, overlay movement under edits and applies, pruning, revert,
;; the I3 overlap rules, and the location/description format.  Cleanup calls
;; `szum-pinboard--reset'; no HTTP transport is involved.

;;; Code:

(require 'ert)
(require 'cl-lib)
(require 'subr-x)
(require 'szum-pinboard)
(require 'szum-transform)
(require 'szum-test-helpers)

;;; Fixtures

(defmacro szum-pinboard-tests--with-file (content &rest body)
  "Run BODY in a file buffer holding CONTENT, then reset the board."
  (declare (indent 1))
  `(let* ((workspace (file-name-as-directory
                      (make-temp-file "szum-pinboard-tests-" t)))
          (file (expand-file-name "main.el" workspace))
          (buffer nil))
     (unwind-protect
         (progn
           (with-temp-file file (insert ,content))
           (setq buffer (find-file-noselect file))
           (with-current-buffer buffer
             ,@body))
       (szum-pinboard--reset)
       (when (buffer-live-p buffer)
         (with-current-buffer buffer
           (set-buffer-modified-p nil))
         (kill-buffer buffer))
       (when (file-directory-p workspace)
         (delete-directory workspace t)))))

(defun szum-pinboard-tests--line-bounds (line)
  "Return (BEG . END) of 1-based LINE in the current buffer."
  (save-excursion
    (goto-char (point-min))
    (forward-line (1- line))
    (cons (line-beginning-position) (line-end-position))))

(defun szum-pinboard-tests--pin (kind line)
  "Pin LINE of the current buffer as KIND and return the new pin."
  (let ((bounds (szum-pinboard-tests--line-bounds line)))
    (szum-pinboard-add kind (car bounds) (cdr bounds))))

;;; Creation and lookup

(ert-deftest szum-pinboard-test-add-and-read ()
  ;; A new pin carries its id, kind, live span and text, its overlay carries
  ;; the board properties, and both lookup paths find it.
  (szum-pinboard-tests--with-file "alpha\nbeta\n"
    (let ((pin (szum-pinboard-tests--pin 'goal 1)))
      (should (equal (szum-pin-id pin) 1))
      (should (eq (szum-pin-kind pin) 'goal))
      (should (eq (szum-pin-buffer pin) (current-buffer)))
      (should (= (szum-pin-start pin) 1))
      (should (= (szum-pin-end pin) 6))
      (should (equal (szum-pin-text pin) "alpha"))
      (should (eq (szum-pinboard-find 1) pin))
      (should (eq (szum-pinboard-at 1) pin))
      (should (equal (mapcar #'szum-pin-id (szum-pinboard-pins)) '(1)))
      (let ((overlay (szum-pin-overlay pin)))
        (should (overlayp overlay))
        (should (equal (overlay-get overlay 'szum-pin) 1))
        (should (eq (overlay-get overlay 'face) 'szum-pin-goal))
        (should (equal (overlay-get overlay 'help-echo) "szum pin 1 (goal)"))))))

(ert-deftest szum-pinboard-test-ids-never-reused ()
  ;; Removing a pin does not release its id; resetting restarts the counter.
  (szum-pinboard-tests--with-file "one\ntwo\nthree\n"
    (let ((first (szum-pinboard-tests--pin 'goal 1)))
      (szum-pinboard-remove first)
      (let ((second (szum-pinboard-tests--pin 'goal 2)))
        (should (equal (szum-pin-id second) 2)))
      (szum-pinboard--reset)
      (should (equal (szum-pin-id (szum-pinboard-tests--pin 'goal 3)) 1)))))

(ert-deftest szum-pinboard-test-order-context-then-goal ()
  ;; I5: context pins render before goals, each group in id order.
  (szum-pinboard-tests--with-file "aaa\nbbb\nccc\n"
    (szum-pinboard-tests--pin 'goal 1)
    (szum-pinboard-tests--pin 'context 2)
    (szum-pinboard-tests--pin 'goal 3)
    (should (equal (mapcar #'szum-pin-id (szum-pinboard-pins)) '(2 1 3)))
    (should (equal (mapcar #'szum-pin-id (szum-pinboard-goals)) '(1 3)))))

;;; Overlay movement

(ert-deftest szum-pinboard-test-edit-above-shifts ()
  ;; The overlay, not a stored offset, is the position: an insertion above
  ;; moves both ends and leaves the text alone.
  (szum-pinboard-tests--with-file "first\nsecond\n"
    (let ((pin (szum-pinboard-tests--pin 'goal 2)))
      (should (equal (szum-pin-text pin) "second"))
      (goto-char (point-min))
      (insert "added\n")
      (should (= (szum-pin-start pin) 13))
      (should (= (szum-pin-end pin) 19))
      (should (equal (szum-pin-text pin) "second")))))

(ert-deftest szum-pinboard-test-edit-inside-grows ()
  ;; An insertion inside the span moves the end and joins the pin.
  (szum-pinboard-tests--with-file "one\ntwo\nthree\n"
    (let ((pin (szum-pinboard-tests--pin 'goal 2)))
      (should (equal (szum-pin-text pin) "two"))
      (goto-char (1+ (szum-pin-start pin)))
      (insert "XX")
      (should (= (szum-pin-start pin) 5))
      (should (= (szum-pin-end pin) 10))
      (should (equal (szum-pin-text pin) "tXXwo")))))

(ert-deftest szum-pinboard-test-apply-rewraps ()
  ;; Replacing the pin's whole span through the shared applier leaves the
  ;; overlay bracketing the new text, and a second edit still applies.
  (szum-pinboard-tests--with-file "one\ntwo\nthree\n"
    (let ((pin (szum-pinboard-tests--pin 'goal 1)))
      (szum-transform-replace-spans
       (current-buffer)
       (list (list (szum-pin-start pin) (szum-pin-end pin) "ONE")))
      (should (equal (szum-pin-text pin) "ONE"))
      (should (equal (buffer-string) "ONE\ntwo\nthree\n"))
      (szum-transform-replace-spans
       (current-buffer)
       (list (list (szum-pin-start pin) (szum-pin-end pin) "FIRST")))
      (should (equal (szum-pin-text pin) "FIRST"))
      (should (equal (buffer-string) "FIRST\ntwo\nthree\n")))))

;;; Pruning and revert

(ert-deftest szum-pinboard-test-kill-buffer-prunes ()
  ;; A killed buffer detaches its overlay; the next board read drops the pin
  ;; and says why.
  (szum-pinboard-tests--with-file "alpha\nbeta\n"
    (szum-pinboard-tests--pin 'goal 1)
    (let ((buffer (current-buffer)))
      (set-buffer-modified-p nil)
      (szum-test-with-messages
        (kill-buffer buffer)
        (should-not (szum-pinboard-pins))
        (should (string-match-p "buffer killed" szum-test-last-message))))))

(ert-deftest szum-pinboard-test-empty-span-prunes ()
  ;; Deleting the pinned text empties the overlay; the pin is dropped.
  (szum-pinboard-tests--with-file "alpha\nbeta\n"
    (let ((pin (szum-pinboard-tests--pin 'goal 2)))
      (delete-region (szum-pin-start pin) (szum-pin-end pin))
      (szum-test-with-messages
        (should-not (szum-pinboard-pins))
        (should (string-match-p "its text was deleted"
                                szum-test-last-message))))))

(ert-deftest szum-pinboard-test-revert-removes ()
  ;; A revert replaces the text under the overlays, so the hook drops the
  ;; buffer's pins first and reports the count.
  (szum-pinboard-tests--with-file "alpha\nbeta\n"
    (szum-pinboard-tests--pin 'goal 1)
    (goto-char (point-max))
    (insert "scratch\n")
    (szum-test-with-messages
      (revert-buffer t t t)
      (should-not (szum-pinboard-pins))
      (should (cl-some (lambda (message)
                         (string-match-p "removed 1 pins of main.el" message))
                       szum-test-messages))
      (should (equal (buffer-string) "alpha\nbeta\n")))))

;;; Overlap rules (I3)

(ert-deftest szum-pinboard-test-overlap-refused ()
  ;; A region sharing characters with a pin is refused.
  (szum-pinboard-tests--with-file "0123456789\n"
    (szum-pinboard-add 'goal 1 6)
    (should-error (szum-pinboard-add 'goal 4 9) :type 'user-error)
    (should (= 1 (length szum-pinboard--pins)))))

(ert-deftest szum-pinboard-test-touch-refused ()
  ;; Adjacent pins touch at the shared boundary and are refused, so no
  ;; insertion at that boundary can join both.
  (szum-pinboard-tests--with-file "0123456789\n"
    (szum-pinboard-add 'goal 1 5)
    (should-error (szum-pinboard-add 'goal 5 8) :type 'user-error)
    (should (= 1 (length szum-pinboard--pins)))))

(ert-deftest szum-pinboard-test-borderline-rejected ()
  ;; One character of gap is legal; one shared character at the border is
  ;; not.  This pins the closed-interval comparison of I3.
  (szum-pinboard-tests--with-file "0123456789\n"
    (szum-pinboard-add 'goal 1 5)
    (should (szum-pinboard-add 'goal 6 9))
    (should-error (szum-pinboard-add 'goal 5 6) :type 'user-error)
    (should (= 2 (length szum-pinboard--pins)))))

;;; Buffer eligibility (I1)

(ert-deftest szum-pinboard-test-no-file-refused ()
  ;; A buffer that visits no file cannot hold a pin.
  (with-temp-buffer
    (insert "abc")
    (should-error (szum-pinboard-add 'goal 1 2) :type 'user-error)))

(ert-deftest szum-pinboard-test-indirect-refused ()
  ;; An indirect buffer shares the text but is not a pin's home.
  (szum-pinboard-tests--with-file "alpha\nbeta\n"
    (let ((indirect (make-indirect-buffer (current-buffer) "main-indirect")))
      (unwind-protect
          (with-current-buffer indirect
            (should-error (szum-pinboard-add 'goal 1 2) :type 'user-error))
        (kill-buffer indirect)))))

;;; Description

(ert-deftest szum-pinboard-test-description-format ()
  ;; The location is a real line range and the summary is the first line.
  (szum-pinboard-tests--with-file "first line\nsecond line\nthird line\n"
    (let* ((begin (car (szum-pinboard-tests--line-bounds 2)))
           (end (cdr (szum-pinboard-tests--line-bounds 3)))
           (pin (szum-pinboard-add 'goal begin end)))
      (should (equal (szum-pinboard-location pin) "main.el:2-3"))
      (should (equal (szum-pinboard-description pin)
                     "1 goal main.el:2-3 — second line")))))

;;; External overlay removal

(ert-deftest szum-pinboard-test-overlay-removal-survives ()
  ;; A third party deleting the overlay drops the pin on the next read,
  ;; reporting the cause instead of failing.
  (szum-pinboard-tests--with-file "alpha\nbeta\n"
    (let ((pin (szum-pinboard-tests--pin 'goal 1)))
      (delete-overlay (szum-pin-overlay pin))
      (szum-test-with-messages
        (should-not (szum-pinboard-pins))
        (should (string-match-p "its overlay was removed by another package"
                                szum-test-last-message))))))

(provide 'szum-pinboard-tests)
;;; szum-pinboard-tests.el ends here
