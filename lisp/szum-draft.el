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
;; survive, and equal pinboards render byte-identically.  Stable order and a
;; fixed fragment delimiter are what let the backend cache the request prefix
;; and let a reply name a fragment by pin id.
;;
;; `szum-draft-build' is pure and reads pins only.  `szum-draft-install'
;; writes the built text into the current buffer, `szum-draft-show' does both
;; and displays the draft buffer, and `szum-draft-mode' re-renders with `g',
;; buries with `q', and turns every fragment header line into a button that
;; jumps to the pinned source.  The header line of a goal fragment — the
;; fragments the model may change — is highlighted with `szum-draft-goal'.

;;; Code:

(require 'button)
(require 'cl-lib)
(require 'subr-x)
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
  "Prefix of every structural line in the draft.
A fragment whose own text has a line starting with this would be
indistinguishable from the rendered structure, so `szum-draft-build'
refuses the board instead of rendering an ambiguous request.")

(defconst szum-draft--subtitle
  ";; rebuilt from the pinboard at every call; hand edits do not survive."
  "Second line of the draft, fixed because the rendered text is compared.")

(defvar-local szum-draft--workspace nil
  "Workspace directory of the pinboard the draft was rendered from, or nil.")
(put 'szum-draft--workspace 'permanent-local t)

(defvar-local szum-draft--render nil
  "The `szum-draft-render' the buffer currently displays, or nil.")
(put 'szum-draft--render 'permanent-local t)

(defvar-local szum-draft--request nil
  "The request (request name and target) of the last send, or nil.")

(defvar-local szum-draft--model nil
  "The model spec of the last send, or nil.")

(cl-defstruct (szum-draft-render (:constructor szum-draft-render-create))
  "One rendering of a pinboard.

BOARD is the pinboard the rendering was built from.  TICK is the draft
buffer's `buffer-chars-modified-tick' immediately after the rendering was
installed, or nil before installation.  FRAGMENTS is a list of plists, in
draft order, one per rendered pin, with keys :pin (the pin id), :kind,
:file, :text, :stale, :begin and :end.  :begin and :end delimit the
fragment in the draft buffer, header line included, as a buffer region:
:BEGIN is inclusive and :END is exclusive."
  board tick fragments)

(defun szum-draft--title (count)
  "Return the draft title line for COUNT rendered pins."
  ;; Build the em dash from its code point so the rendered title does not
  ;; depend on how the source file is decoded.
  (format ";; szum draft %s %d pins" (string #x2014) count))

(defun szum-draft--file-name (pin)
  "Return the file name PIN's header displays.

An absolute :file is shown by its base name.  A non-absolute :file is shown
as it stands, which covers a pin that refers to a buffer name rather than a
file.  A pin without either renders with a placeholder."
  (let ((file (plist-get pin :file)))
    (cond
     ((not (and (stringp file) (not (string-empty-p file)))) "<no file>")
     ((file-name-absolute-p file) (file-name-nondirectory file))
     (t file))))

(defun szum-draft--line-count (text)
  "Return the number of lines TEXT spans; the empty string is one line."
  (let ((count 1)
        (start 0))
    (while (string-match "\n" text start)
      (setq count (1+ count)
            start (match-end 0)))
    count))

(defun szum-draft--pos-range (pos text)
  "Return the (FIRST LAST) line numbers of TEXT pinned at POS, or nil.

LAST is derived from the number of lines TEXT spans, so a pin whose text was
pinned by position and stored text reports the range it covered when it was
taken.  Return nil when POS is not an integer, in which case the header omits
the line range."
  (when (integerp pos)
    (list pos (+ pos (1- (szum-draft--line-count text))))))

(defun szum-draft--pin-header (pin)
  "Return the draft header line for PIN, without its trailing newline."
  (let* ((text (or (plist-get pin :text) ""))
         (range (szum-draft--pos-range (plist-get pin :pos) text))
         (stale (plist-get pin :stale)))
    (concat (format "%sfragment %s %s %s"
                    szum-draft--sentinel
                    (plist-get pin :id)
                    (plist-get pin :kind)
                    (szum-draft--file-name pin))
            (when range
              (format ":%d-%d" (car range) (cadr range)))
            (when stale
              (format " STALE(%s)" stale)))))

(defun szum-draft--check-fragment-text (pin)
  "Signal `user-error' when PIN's text contains a draft delimiter line."
  (let ((text (or (plist-get pin :text) "")))
    (dolist (line (split-string text "\n"))
      (when (string-prefix-p szum-draft--sentinel line)
        (user-error "szum-draft: pin %s contains a line starting with %S"
                    (plist-get pin :id) szum-draft--sentinel)))))

(defun szum-draft--fragment-header (board fragment)
  "Return the header line for FRAGMENT of BOARD, without its newline.

The header is regenerated from the pin when BOARD still holds it, so it
carries the pin's current position; a render built without the board falls
back to the fragment's own keys and renders without a line range."
  (let ((pin (and board (szum-pinboard-find board (plist-get fragment :pin)))))
    (szum-draft--pin-header
     (or pin
         (list :id (plist-get fragment :pin)
               :kind (plist-get fragment :kind)
               :file (plist-get fragment :file)
               :text (plist-get fragment :text)
               :stale (plist-get fragment :stale))))))

(defun szum-draft-build (board)
  "Build the draft text for BOARD and return its `szum-draft-render'.

Pure: only the pins of BOARD are read, never a draft buffer.  Pins render in
`szum-pinboard-ordered' order — persistent, then context, then goals, each
group in the order it was added — so two builds of the same board are
byte-identical and a stable request prefix reaches the backend.

The draft starts with a two-line title, then one block per pin: the header
line `@@ szum fragment ID KIND FILE:A-B', optionally ending in
` STALE(REASON)', then the fragment text verbatim.  Blocks are separated by
one blank line and nothing follows the last fragment.

Signal `user-error' when any pin's text contains a line that starts with
\"@@ szum \": such text would read as draft structure, so the request is
refused rather than sent ambiguous."
  (let ((pins (szum-pinboard-ordered board))
        (text "")
        (fragments nil))
    (dolist (pin pins)
      (szum-draft--check-fragment-text pin))
    (setq text (concat (szum-draft--title (length pins))
                       "\n" szum-draft--subtitle))
    (dolist (pin pins)
      (let ((body (or (plist-get pin :text) "")))
        (setq text (concat text "\n\n"))
        (let ((begin (1+ (length text))))
          (setq text (concat text (szum-draft--pin-header pin) "\n" body))
          (push (list :pin (plist-get pin :id)
                      :kind (plist-get pin :kind)
                      :file (plist-get pin :file)
                      :text body
                      :stale (plist-get pin :stale)
                      :begin begin
                      :end (1+ (length text)))
                fragments))))
    (szum-draft-render-create :board board :fragments (nreverse fragments))))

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
  (let ((board (szum-draft-render-board render))
        (fragments (szum-draft-render-fragments render))
        (position (point))
        (inhibit-read-only t))
    (atomic-change-group
      (erase-buffer)
      (insert (szum-draft--title (length fragments)))
      (insert "\n" szum-draft--subtitle)
      (dolist (fragment fragments)
        (insert "\n\n")
        (let ((begin (point)))
          (insert-text-button (szum-draft--fragment-header board fragment)
                              :type 'szum-draft-pin
                              :pin (plist-get fragment :pin))
          ;; Point is still at the header's end, so the region is the header
          ;; line only; the body keeps the default face.
          (when (eq (plist-get fragment :kind) 'goal)
            (add-face-text-property begin (point) 'szum-draft-goal))
          (insert "\n")
          (insert (or (plist-get fragment :text) "")))))
    (setq-local szum-draft--render render)
    (set-buffer-modified-p nil)
    (goto-char (min position (point-max)))
    (setf (szum-draft-render-tick render) (buffer-chars-modified-tick))))

(defun szum-draft--board-workspace (board)
  "Return BOARD's workspace directory, or nil."
  (let ((workspace (szum-pinboard-workspace board)))
    (and (stringp workspace) workspace)))

;;;###autoload
(defun szum-draft-show (board)
  "Render BOARD into the draft buffer and display it, returning the buffer.

The buffer named by `szum-draft-buffer-name' is reused.  It switches to
`szum-draft-mode' and its `default-directory' becomes the board's workspace,
so paths and commands started from the draft resolve in the workspace.
Because the draft is rebuilt from the pins, any hand edit is discarded."
  (let ((render (szum-draft-build board))
        (buffer (get-buffer-create szum-draft-buffer-name)))
    (with-current-buffer buffer
      (unless (derived-mode-p 'szum-draft-mode)
        (szum-draft-mode))
      (setq-local szum-draft--workspace (szum-draft--board-workspace board))
      (when szum-draft--workspace
        (setq default-directory szum-draft--workspace))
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

(defun szum-draft--state-line ()
  "Return the draft header-line text for the request state, or nil.

The in-flight state is read from the buffer-local
`szum-transform--pending'; showing it changes no text, so it does not move
the buffer's modification tick."
  (when szum-transform--pending
    (format "%s: request in flight" szum-transform--pending)))

(defun szum-draft--revert (&optional _ignore-auto _noconfirm)
  "Rebuild the draft buffer from the board of the stored render."
  (unless szum-draft--render
    (user-error "szum-draft: this buffer holds no render to rebuild"))
  (szum-draft-install
   (szum-draft-build (szum-draft-render-board szum-draft--render))))

(defun szum-draft--goto-position (pos)
  "Move point as close to POS as the widened buffer allows."
  (when (integerp pos)
    (save-restriction
      (widen)
      (goto-char (max (point-min) (min pos (point-max)))))))

(defun szum-draft--jump-to-pin (button)
  "Jump to the source of the pin stored on BUTTON.

The pin is resolved against the live source first, so the jump lands on the
text where it moved to.  A pin that no longer resolves is reported, and the
jump falls back to its remembered position."
  (let* ((id (button-get button :pin))
         (render (buffer-local-value 'szum-draft--render (current-buffer)))
         (pin (and render (szum-pinboard-find (szum-draft-render-board render)
                                               id))))
    (unless pin
      (user-error "szum-draft: pin %s is no longer on the pinboard" id))
    (let* ((resolved (szum-pin-resolve pin))
           (stale (plist-get resolved :stale))
           (file (plist-get pin :file))
           (pos (or (plist-get resolved :pos) (plist-get pin :pos))))
      (when stale
        (message "szum-draft: pin %s is stale (%s); jumping to the remembered place"
                 id stale))
      (cond
       ((and (stringp file) (file-name-absolute-p file) (file-readable-p file))
        (pop-to-buffer (find-file-noselect file))
        (szum-draft--goto-position pos))
       ((and (stringp file) (get-buffer file))
        (pop-to-buffer (get-buffer file))
        (szum-draft--goto-position pos))
       (t
        (user-error "szum-draft: pin %s has no live source to jump to" id))))))

(define-button-type 'szum-draft-pin
  'action #'szum-draft--jump-to-pin
  'help-echo "mouse-1, RET: jump to the pinned source"
  'follow-link t)

(define-derived-mode szum-draft-mode special-mode "Szum-Draft"
  "Major mode for the rendered szum draft.

The buffer is read-only and holds a rendering, not a document: it is
rebuilt from the pinboard on every instrument call.  \\[revert-buffer]
re-renders it from the stored board and \\[szum-draft-bury] buries it; each
fragment header line is a button that jumps to the pinned source."
  (setq buffer-read-only t)
  (setq-local revert-buffer-function #'szum-draft--revert)
  (setq-local header-line-format '(:eval (szum-draft--state-line)))
  (when szum-draft--workspace
    (setq default-directory szum-draft--workspace)))

(define-key szum-draft-mode-map (kbd "q") #'szum-draft-bury)
(define-key szum-draft-mode-map (kbd "g") #'revert-buffer)

;;;###autoload
(defun szum-draft-bury ()
  "Bury the draft buffer."
  (interactive)
  (bury-buffer))

(provide 'szum-draft)
;;; szum-draft.el ends here
