;;; szum-pinboard.el --- Session pinboard of file fragments  -*- lexical-binding: t; -*-

;; Author: czarnyszum
;; Version: 0.1.0
;; Package-Requires: ((emacs "27.1"))
;; Keywords: tools, convenience
;; URL: https://github.com/czarnyszum/szum-emacs

;;; Commentary:

;; A pin is a span of a file-visiting buffer that lives for this session only.
;; Each pin owns one overlay: the overlay supplies the buffer, the position,
;; the live text and the highlight, so no position or text is cached and
;; nothing is written to disk.  Front-advance nil and rear-advance t make
;; text inserted at either edge join the pin.
;;
;; Pins are either context or goals.  Context pins are read-only request
;; context; goal pins are the fragments the model may change.  Pins render
;; context first, then goals, each group in id order.  Two pins in one buffer
;; never overlap and never touch, so an edit can belong to only one pin.
;;
;; A pin whose buffer is killed, stops visiting a file, or loses all of its
;; text is dropped with a message the next time the board is read.  A revert
;; replaces the text under the overlays, so the global `before-revert-hook'
;; removes the reverted buffer's pins first.

;;; Code:

(require 'cl-lib)
(require 'subr-x)

(declare-function szum-draft-refresh "szum-draft")

(defgroup szum-pinboard nil
  "Pin fragments of a buffer for LLM requests."
  :group 'tools)

(cl-defstruct (szum-pin (:constructor szum-pin--create) (:copier nil))
  "A pinned span of a file-visiting buffer, alive for this session only."
  (id nil :read-only t)       ; positive integer, never reused
  (kind nil)                  ; `context' or `goal'; converted in place
  (overlay nil :read-only t)) ; the only position state

(defvar szum-pinboard--pins nil
  "Session pins in creation order.")

(defvar szum-pinboard--next-id 1
  "Id of the next pin.")

(defconst szum-pinboard--description-format "%d %s %s — %s"
  "Format of `szum-pinboard-description': id, kind, location, summary.")

(defface szum-pin-goal
  '((((background dark)) :background "#1e3323") (t :background "#e8f4e8"))
  "Face of goal pins in source buffers."
  :group 'szum-pinboard)

(defface szum-pin-context
  '((((background dark)) :background "#262630") (t :background "#efeff4"))
  "Face of context pins in source buffers."
  :group 'szum-pinboard)

(defun szum-pin-buffer (pin)
  "Return the live buffer of PIN, or nil when the pin is dead."
  (let ((overlay (szum-pin-overlay pin)))
    (and (overlayp overlay) (overlay-buffer overlay))))

(defun szum-pin-start (pin)
  "Return the start of PIN's overlay, or nil when the pin is dead."
  (let ((overlay (szum-pin-overlay pin)))
    (and (overlayp overlay) (overlay-start overlay))))

(defun szum-pin-end (pin)
  "Return the end of PIN's overlay, or nil when the pin is dead."
  (let ((overlay (szum-pin-overlay pin)))
    (and (overlayp overlay) (overlay-end overlay))))

(defun szum-pin-text (pin)
  "Return PIN's live text, read from its buffer with the buffer widened."
  (let ((buffer (szum-pin-buffer pin))
        (start (szum-pin-start pin))
        (end (szum-pin-end pin)))
    (when (and buffer start end)
      (with-current-buffer buffer
        (save-restriction
          (widen)
          (buffer-substring-no-properties start end))))))

(defun szum-pin-file (pin)
  "Return the file PIN's buffer visits, or nil."
  (let ((buffer (szum-pin-buffer pin)))
    (and buffer (buffer-file-name buffer))))

(defun szum-pinboard--prune ()
  "Drop pins whose buffer, file or text is gone, messaging once per pin."
  (let (kept)
    (dolist (pin szum-pinboard--pins)
      (let ((buffer (szum-pin-buffer pin))
            (overlay (szum-pin-overlay pin)))
        (cond
         ((null buffer)
          (let ((owner (and (overlayp overlay)
                            (overlay-get overlay 'szum-pin-buffer))))
            (when (overlayp overlay)
              (delete-overlay overlay))
            (message "szum-pinboard: dropped pin %d (%s): %s"
                     (szum-pin-id pin) (szum-pin-kind pin)
                     (if (buffer-live-p owner)
                         "its overlay was removed by another package"
                       "buffer killed"))))
         ((null (buffer-file-name buffer))
          (delete-overlay overlay)
          (message "szum-pinboard: dropped pin %d (%s): buffer no longer visits a file"
                   (szum-pin-id pin) (szum-pin-kind pin)))
         ((= (szum-pin-start pin) (szum-pin-end pin))
          (delete-overlay overlay)
          (message "szum-pinboard: dropped pin %d (%s): its text was deleted"
                   (szum-pin-id pin) (szum-pin-kind pin)))
         (t
          (push pin kept)))))
    (setq szum-pinboard--pins (nreverse kept))))

(defun szum-pinboard--kind-rank (kind)
  "Return KIND's render rank: context before goal."
  (if (eq kind 'context) 0 1))

(defun szum-pinboard-pins ()
  "Prune, then return every pin in render order (I5)."
  (szum-pinboard--prune)
  (sort (copy-sequence szum-pinboard--pins)
        (lambda (a b)
          (let ((rank-a (szum-pinboard--kind-rank (szum-pin-kind a)))
                (rank-b (szum-pinboard--kind-rank (szum-pin-kind b))))
            (if (/= rank-a rank-b)
                (< rank-a rank-b)
              (< (szum-pin-id a) (szum-pin-id b)))))))

(defun szum-pinboard-goals ()
  "Prune, then return the goal pins in render order."
  (cl-remove-if-not (lambda (pin) (eq (szum-pin-kind pin) 'goal))
                    (szum-pinboard-pins)))

(defun szum-pinboard-find (id)
  "Return the pin with ID, or nil."
  (szum-pinboard--prune)
  (cl-find id szum-pinboard--pins :key #'szum-pin-id :test #'eql))

(defun szum-pinboard-at (pos)
  "Return the pin covering POS in the current buffer, or nil."
  (szum-pinboard--prune)
  (save-restriction
    (widen)
    (let ((id (get-char-property pos 'szum-pin)))
      (and id (szum-pinboard-find id)))))

(defun szum-pinboard-neighbour (pin)
  "Return the first other pin that conflicts with PIN under I3, or nil."
  (let ((buffer (szum-pin-buffer pin))
        (start (szum-pin-start pin))
        (end (szum-pin-end pin)))
    (when (and buffer start end)
      (cl-find-if
       (lambda (other)
         (and (not (eq other pin))
              (eq (szum-pin-buffer other) buffer)
              (let ((other-start (szum-pin-start other))
                    (other-end (szum-pin-end other)))
                (and other-start other-end
                     (<= start other-end)
                     (<= other-start end)))))
       szum-pinboard--pins))))

(defun szum-pinboard-add (kind beg end)
  "Pin BEG..END of the current buffer as KIND and return the new pin.
KIND is `goal' or `context'.  The buffer must visit a file and must not
be indirect (I1); the region must be non-blank and must neither overlap
nor touch another pin (I3).  Nothing is written to disk."
  (unless (memq kind '(goal context))
    (user-error "szum-pinboard: unknown pin kind %s" kind))
  (when (buffer-base-buffer)
    (user-error "szum-pinboard: pins cannot be taken from an indirect buffer"))
  (unless (buffer-file-name)
    (user-error "szum-pinboard: pins need a buffer visiting a file"))
  (szum-pinboard--prune)
  (let ((beg (if (markerp beg) (marker-position beg) beg))
        (end (if (markerp end) (marker-position end) end)))
    (unless (and (integerp beg) (integerp end) (<= beg end))
      (user-error "szum-pinboard: invalid pin region"))
    (save-restriction
      (widen)
      (unless (and (>= beg (point-min)) (<= end (point-max)))
        (user-error "szum-pinboard: the pin region is outside the buffer")))
    (let ((text (save-restriction
                  (widen)
                  (buffer-substring-no-properties beg end))))
      (when (string-blank-p text)
        (user-error "szum-pinboard: the pinned region is blank")))
    (dolist (pin szum-pinboard--pins)
      (when (and (eq (szum-pin-buffer pin) (current-buffer))
                 (let ((start (szum-pin-start pin))
                       (finish (szum-pin-end pin)))
                   (and start finish (<= beg finish) (<= start end))))
        (user-error
         "szum-pinboard: the region overlaps or touches pin %d; leave a character between pins"
         (szum-pin-id pin))))
    (let* ((id szum-pinboard--next-id)
           (overlay (make-overlay beg end nil nil t))
           (pin (szum-pin--create :id id :kind kind :overlay overlay)))
      (overlay-put overlay 'szum-pin id)
      (overlay-put overlay 'szum-pin-buffer (current-buffer))
      (overlay-put overlay 'face
                   (if (eq kind 'goal) 'szum-pin-goal 'szum-pin-context))
      (overlay-put overlay 'help-echo (format "szum pin %d (%s)" id kind))
      (setq szum-pinboard--next-id (1+ id))
      (setq szum-pinboard--pins (append szum-pinboard--pins (list pin)))
      pin)))

(defun szum-pinboard-set-kind (pin kind)
  "Set PIN's kind to KIND, preserving its buffer, span, overlay and id.
KIND is `goal' or `context'.  Re-apply the overlay face and help text, then
re-render the draft when one is already shown: the draft groups context before
goals, so patching its text in place would leave the pin in the wrong group."
  (unless (memq kind '(goal context))
    (user-error "szum-pinboard: unknown pin kind %s" kind))
  (setf (szum-pin-kind pin) kind)
  (let ((overlay (szum-pin-overlay pin)))
    (when (overlayp overlay)
      (overlay-put overlay 'face
                   (if (eq kind 'goal) 'szum-pin-goal 'szum-pin-context))
      (overlay-put overlay 'help-echo
                   (format "szum pin %d (%s)" (szum-pin-id pin) kind))))
  (when (fboundp 'szum-draft-refresh)
    (szum-draft-refresh))
  pin)

(defun szum-pinboard-remove (pin)
  "Remove PIN, deleting its overlay, and return it."
  (let ((overlay (szum-pin-overlay pin)))
    (when (overlayp overlay)
      (delete-overlay overlay)))
  (setq szum-pinboard--pins (delq pin szum-pinboard--pins))
  pin)

(defun szum-pinboard-location (pin)
  "Return \"main.el:40-52\" for PIN: base name and 1-based line range."
  (let ((buffer (szum-pin-buffer pin))
        (start (szum-pin-start pin))
        (end (szum-pin-end pin)))
    (when (and buffer start end)
      (with-current-buffer buffer
        (save-restriction
          (widen)
          (format "%s:%d-%d"
                  (file-name-nondirectory (szum-pin-file pin))
                  (line-number-at-pos start)
                  (line-number-at-pos (max start (1- end)))))))))

(defun szum-pinboard--summary (text)
  "Return the first non-blank line of TEXT, shortened to 60 characters."
  (let ((line (cl-find-if (lambda (line) (not (string-blank-p line)))
                          (split-string (or text "") "\n"))))
    (let ((trimmed (string-trim (or line ""))))
      (if (> (length trimmed) 60)
          (concat (substring trimmed 0 57) "...")
        trimmed))))

(defun szum-pinboard-description (pin)
  "Return the one-line completion description of PIN."
  (format szum-pinboard--description-format
          (szum-pin-id pin)
          (szum-pin-kind pin)
          (szum-pinboard-location pin)
          (szum-pinboard--summary (szum-pin-text pin))))

(defun szum-pinboard--reset ()
  "Discard every pin and restart the id counter.  Messages nothing."
  (mapc (lambda (pin) (delete-overlay (szum-pin-overlay pin)))
        szum-pinboard--pins)
  (setq szum-pinboard--pins nil
        szum-pinboard--next-id 1))

(defun szum-pinboard--before-revert ()
  "Remove the current buffer's pins before a revert replaces its text."
  (let* ((buffer (current-buffer))
         (pins (cl-remove-if-not
                (lambda (pin)
                  (let ((overlay (szum-pin-overlay pin)))
                    (or (eq (szum-pin-buffer pin) buffer)
                        (and (overlayp overlay)
                             (eq (overlay-get overlay 'szum-pin-buffer)
                                 buffer)))))
                szum-pinboard--pins)))
    (when pins
      (dolist (pin pins)
        (delete-overlay (szum-pin-overlay pin)))
      (setq szum-pinboard--pins
            (cl-remove-if (lambda (pin) (memq pin pins)) szum-pinboard--pins))
      (let ((file (buffer-file-name buffer)))
        (message "szum-pinboard: removed %d pins of %s (buffer reverted)"
                 (length pins)
                 (or (and file (file-name-nondirectory file))
                     (buffer-name buffer)))))))

(add-hook 'before-revert-hook #'szum-pinboard--before-revert)

(provide 'szum-pinboard)
;;; szum-pinboard.el ends here
