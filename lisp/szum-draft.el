;;; szum-draft.el --- Render the pinboard into the request draft buffer  -*- lexical-binding: t; -*-

;; Author: czarnyszum
;; Version: 0.1.0
;; Package-Requires: ((emacs "27.1") (szum-pinboard "0.1.0") (szum-transform "0.1.0"))
;; Keywords: tools, convenience
;; URL: https://github.com/czarnyszum/szum-emacs

;;; Commentary:

;; The draft is the request that is sent to the model: the pinboard rendered
;; into one read-only buffer.  Rendering is total — the draft is rebuilt from
;; the pins at every instrument call, never patched — so hand edits do not
;; survive, and equal pinboards render byte-identically.  Stable order and the
;; two header forms are what let the backend cache the request prefix and let a
;; reply address a fragment by pin id and a line number.
;;
;; `szum-draft-build' is pure and reads the live pins only.  `szum-draft-install'
;; writes the built text into the current buffer, `szum-draft-show' does both
;; and displays the draft buffer, and `szum-draft-mode' re-renders with `g'
;; and turns every fragment header line into a button that jumps to the pinned
;; source.  A goal fragment's body carries a `k|' line gutter and its header is
;; highlighted with `szum-draft-goal'.

;;; Code:

(require 'button)
(require 'cl-lib)
(require 'subr-x)
(require 'szum-holes)
(require 'szum-pinboard)
(require 'szum-transform)

(defgroup szum-draft nil
  "Render the pinboard request draft."
  :group 'tools
  :prefix "szum-draft-")

(defcustom szum-draft-buffer-name "*szum draft*"
  "Name of the buffer that displays the rendered draft.
`szum-draft-show' reuses the one buffer with this name, so a re-render
replaces the visible request instead of creating another buffer."
  :type 'string
  :group 'szum-draft)

(defface szum-draft-goal
  '((((background dark)) :foreground "green")
    (t :foreground "dark green"))
  "Face for goal fragments in the draft buffer.

Goal fragments are the only ones the model may change, so the draft marks
them apart from the read-only context.  The face is applied as a text
property: it never alters the rendered text."
  :group 'szum-draft)

(defconst szum-draft--sentinel "@@ szum "
  "Prefix of every structural line in the draft.")

(defvar-local szum-draft--render nil
  "The `szum-draft-render' the buffer currently displays, or nil.")
(put 'szum-draft--render 'permanent-local t)

(defvar-local szum-draft--request nil
  "The request (request name and target) of the last send, or nil.")

(defvar-local szum-draft--model nil
  "The model id of the last send, or nil.")

(defvar-local szum-draft--reasoning nil
  "The reasoning level of the last send, or nil for none.")

(cl-defstruct (szum-draft-render (:constructor szum-draft-render-create))
  "One rendering of a pinboard.

TICK is the draft buffer's `buffer-chars-modified-tick' immediately after
the rendering was installed, or nil before installation.  TICKS is an alist
of (BUFFER . TICK) for every live pinned buffer at build time, used to report
an outdated draft.  FRAGMENTS is a list of plists, in draft order, one per
rendered pin, with keys :pin (the pin id), :kind, :location, :text (the
send-time snapshot), :lines (the line count), :slots (the hole lines of a
named goal in a fill render, nil otherwise), :buffer (the pin's buffer at
build time), :begin and :end.  :begin and :end delimit the fragment in the
draft buffer, header line included, as a buffer region: :BEGIN is inclusive
and :END is exclusive."
  fragments tick ticks)

(defun szum-draft--title (count)
  "Return the draft title line for COUNT rendered pins."
  ;; Build the em dash from its code point so the rendered title does not
  ;; depend on how the source file is decoded.
  (format ";; szum draft %s %d pins" (string #x2014) count))

(defun szum-draft--lines (text)
  "Return the lines of TEXT, without an extra line for a final terminator."
  (let ((lines (split-string (or text "") "\n")))
    (if (and lines (string-empty-p (car (last lines))))
        (butlast lines)
      lines)))

(defun szum-draft--body (kind text)
  "Return a fragment of KIND rendered from TEXT as a draft body.
A goal body is every line prefixed with `<n>|', unpadded; a context body is
TEXT verbatim."
  (if (eq kind 'goal)
      (let ((number 0))
        (mapconcat (lambda (line)
                     (setq number (1+ number))
                     (format "%d|%s" number line))
                   (szum-draft--lines text)
                   "\n"))
    text))

(defun szum-draft--pin-header (fragment)
  "Return the draft header line for FRAGMENT, without its trailing newline."
  (if (eq (plist-get fragment :kind) 'goal)
      (format "%spin %s %s %s (%d lines)"
              szum-draft--sentinel
              (plist-get fragment :pin)
              (plist-get fragment :kind)
              (plist-get fragment :location)
              (plist-get fragment :lines))
    (format "%spin %s %s %s"
            szum-draft--sentinel
            (plist-get fragment :pin)
            (plist-get fragment :kind)
            (plist-get fragment :location))))

(defun szum-draft-build (&optional request targets)
  "Build the draft text from the live pins and return its render.

Pure: only the pins are read, never a draft buffer.  Pins render in
`szum-pinboard-pins' order — context, then goals, each group in id order —
so two builds of the same pins are byte-identical and a stable request
prefix reaches the backend.

The draft starts with the title line, then one block per pin: the header
line, then the fragment text.  A context header is
`@@ szum pin ID context LOCATION'; a goal header adds the line count and the
body carries a `<n>|' gutter.  Blocks are separated by one blank line and
nothing follows the last fragment.

REQUEST, when `fill', records the hole lines of each named goal in its
fragment; TARGETS is the named goal id list.  A non-fill render records no
slots, so the hole checks stay dormant for refine and consult."
  (let ((pins (szum-pinboard-pins))
        (text nil)
        (fragments nil)
        (ticks nil))
    (dolist (pin pins)
      (let ((buffer (szum-pin-buffer pin)))
        (when (and buffer (not (assq buffer ticks)))
          (push (cons buffer (buffer-chars-modified-tick buffer)) ticks))))
    (setq text (szum-draft--title (length pins)))
    (dolist (pin pins)
      (let* ((body (or (szum-pin-text pin) ""))
             (lines (length (szum-draft--lines body)))
             (id (szum-pin-id pin))
             (kind (szum-pin-kind pin))
             (buffer (szum-pin-buffer pin))
             (location (szum-pinboard-location pin))
             (slots (and (eq request 'fill)
                         (eq kind 'goal)
                         (memql id targets)
                         (szum-hole-lines
                          body (szum-hole-tokens-for buffer)))))
        ;; One blank line before every header: a body that already ends with
        ;; a terminator needs one more newline, any other body needs two.
        (setq text (concat text (if (eq (aref text (1- (length text))) ?\n)
                                    "\n" "\n\n")))
        (let ((begin (1+ (length text))))
          (setq text (concat text
                             (szum-draft--pin-header
                              (list :pin id :kind kind :location location
                                    :lines lines))
                             "\n"
                             (szum-draft--body kind body)))
          (push (list :pin id
                      :kind kind
                      :location location
                      :text body
                      :lines lines
                      :slots slots
                      :buffer buffer
                      :begin begin
                      :end (1+ (length text)))
                fragments))))
    (szum-draft-render-create :fragments (nreverse fragments)
                              :ticks (nreverse ticks))))

(defun szum-draft-install (render)
  "Replace the current buffer's contents with RENDER.

The buffer is emptied and filled inside `inhibit-read-only' and
`atomic-change-group', so a read-only draft can be re-rendered and a failure
leaves the previous text and the previous stored render untouched.  On
success RENDER is stored in `szum-draft--render' and its TICK is set to the
buffer's `buffer-chars-modified-tick', so a later hand edit is
distinguishable from a fresh render.  Point is kept when it still fits.

A goal fragment's header line gets the `szum-draft-goal' face, so goal
fragments stand out while their body keeps the default face.  The face is
added after the header button is made so both survive; face properties change
no characters, so they do not move the recorded tick."
  (let ((fragments (szum-draft-render-fragments render))
        (position (point))
        (inhibit-read-only t))
    (atomic-change-group
      (erase-buffer)
      (insert (szum-draft--title (length fragments)))
      (dolist (fragment fragments)
        (insert (if (eq (char-before (point-max)) ?\n) "\n" "\n\n"))
        (let ((begin (point)))
          (insert-text-button (szum-draft--pin-header fragment)
                              :type 'szum-draft-pin
                              :pin (plist-get fragment :pin))
          ;; Point is still at the header's end, so the region is the header
          ;; line only; the body keeps the default face.
          (when (eq (plist-get fragment :kind) 'goal)
            (add-face-text-property begin (point) 'szum-draft-goal))
          (insert "\n")
          (insert (szum-draft--body (plist-get fragment :kind)
                                    (plist-get fragment :text))))))
    (setq-local szum-draft--render render)
    (set-buffer-modified-p nil)
    (goto-char (min position (point-max)))
    (setf (szum-draft-render-tick render) (buffer-chars-modified-tick))))

(defun szum-draft-refresh ()
  "Re-render and show the draft buffer when one already exists.
Do nothing when no draft has been created, so a pin change cannot create one."
  (let ((buffer (get-buffer szum-draft-buffer-name)))
    (when (and buffer
               (buffer-local-value 'szum-draft--render buffer))
      (szum-draft-show))))

;;;###autoload
(defun szum-draft-show ()
  "Render the live pins into the draft buffer and display it.
Return the buffer.  The buffer named by `szum-draft-buffer-name' is reused.
It switches to `szum-draft-mode', so that the draft is rebuilt from the
pins at every call and any hand edit is discarded."
  (let ((render (szum-draft-build))
        (buffer (get-buffer-create szum-draft-buffer-name)))
    (with-current-buffer buffer
      (unless (derived-mode-p 'szum-draft-mode)
        (szum-draft-mode))
      (szum-draft-install render)
      (goto-char (point-min)))
    (display-buffer buffer)
    buffer))

(defun szum-draft-pin-at (pos)
  "Return the id of the pin whose fragment contains POS, or nil.

A fragment covers its header line and body; POS must lie in the region the
render records, :BEGIN inclusive and :END exclusive.  Return nil when the
current buffer has no render or POS is outside every fragment."
  (let ((fragments (and szum-draft--render
                        (szum-draft-render-fragments szum-draft--render))))
    (cl-loop for fragment in fragments
             when (and (>= pos (plist-get fragment :begin))
                        (< pos (plist-get fragment :end)))
             return (plist-get fragment :pin))))

(defun szum-draft--outdated-p ()
  "Return non-nil when the installed render no longer matches the live pins."
  (let ((render szum-draft--render))
    (or (cl-some (lambda (entry)
                   (or (not (buffer-live-p (car entry)))
                       (/= (cdr entry)
                           (buffer-chars-modified-tick (car entry)))))
                 (szum-draft-render-ticks render))
        (cl-some (lambda (fragment)
                   (null (szum-pinboard-find (plist-get fragment :pin))))
                 (szum-draft-render-fragments render)))))

(defun szum-draft--state-line ()
  "Return the draft header-line text for the request state, or nil.

The in-flight state comes first, then `outdated' when a pinned buffer's tick
changed or a rendered pin is gone.  Ticks are read, not hooked: re-rendering
on a buffer change would move the draft's own tick and discard a reply in
flight, and every send re-renders anyway."
  (cond
   (szum-transform--pending
    (format "%s: request in flight" szum-transform--pending))
   ((and szum-draft--render (szum-draft--outdated-p))
    "outdated: a pinned buffer changed; g re-renders")))

(defun szum-draft--revert (&optional _ignore-auto _noconfirm)
  "Rebuild the draft buffer from the live pins."
  (unless szum-draft--render
    (user-error "szum-draft: this buffer holds no render to rebuild"))
  (szum-draft-install (szum-draft-build)))

(defun szum-draft--jump-to-pin (button)
  "Jump to the source of the pin stored on BUTTON."
  (let* ((id (button-get button :pin))
         (pin (szum-pinboard-find id))
         (buffer (and pin (szum-pin-buffer pin))))
    (unless (and pin buffer)
      (user-error "szum-draft: pin %d is no longer on the pinboard" id))
    (pop-to-buffer buffer)
    (goto-char (szum-pin-start pin))))

(define-button-type 'szum-draft-pin
  'action #'szum-draft--jump-to-pin
  'help-echo "mouse-1, RET: jump to the pinned source"
  'follow-link t)

(define-derived-mode szum-draft-mode special-mode "Szum-Draft"
  "Major mode for the rendered szum draft.

The buffer is read-only and holds a rendering, not a document: it is
rebuilt from the pinboard on every instrument call.  \\[revert-buffer]
re-renders it from the live pins; each fragment header line is a button
that jumps to the pinned source."
  (setq buffer-read-only t)
  (setq-local revert-buffer-function #'szum-draft--revert)
  (setq-local header-line-format '(:eval (szum-draft--state-line))))

(define-key szum-draft-mode-map (kbd "g") #'revert-buffer)

(provide 'szum-draft)
;;; szum-draft.el ends here
