;;;; clay-widgets.lisp — interactive widgets on top of clay-layout
;;;;
;;;; Clay has no widgets: it lays out boxes and reports the pointer.  This
;;;; file adds what an application would otherwise write itself, starting
;;;; with a single-line text field.  It knows nothing about the platform:
;;;; keyboard input arrives as plain calls (WIDGET-TEXT-INPUT, WIDGET-KEY),
;;;; and the clipboard is a pair of functions you supply.  clay-widgets-sdl2
;;;; turns SDL events into those calls.
;;;;
;;;;   (defvar *ui* (make-widgets ctx :clipboard-get ... :clipboard-set ...))
;;;;   (defvar *style* (make-text-field-style ctx *body-text*))
;;;;   ;; inside WITH-LAYOUT:
;;;;   (multiple-value-bind (text changed submitted)
;;;;       (text-field *ui* :name *style* :placeholder "Your name") ...)
;;;;   ;; in the event loop, between frames:
;;;;   (widget-text-input *ui* "é")          ; typed text (IME-composed)
;;;;   (widget-key *ui* :left :shift t)      ; editing keys and shortcuts
;;;;
;;;; Like the layout, a frame with no editing allocates nothing.  An edit
;;;; makes one new string (text elements must not change under the layout's
;;;; text cache; see TEXT-FIELD).

(defpackage :clay-widgets
  (:use :cl :clay-layout)
  (:documentation "Widgets built on clay-layout, independent of the platform: a
single-line text field.  Start with MAKE-WIDGETS and TEXT-FIELD.")
  (:export #:make-widgets #:widgets #:widgets-focus #:widgets-context
           #:focus #:blur #:wants-text-input-p #:caret-rect
           #:widget-text-input #:widget-key
           #:make-text-field-style #:text-field-style
           #:text-field #:text-field-value #:set-text-field-value))

(in-package :clay-widgets)

;;; ------------------------------------------------------------------
;;; Shared state
;;; ------------------------------------------------------------------

(defstruct (widgets (:constructor %make-widgets))
  "Widget state shared by all widgets of one layout context: the
context (WIDGETS-CONTEXT), the id of the widget with keyboard focus
(WIDGETS-FOCUS), each text field's state, and the clipboard functions.
Make one with MAKE-WIDGETS."
  (context nil)
  ;; Element id of the field with keyboard focus, or NIL.
  (focus nil)
  ;; id -> FIELD, the state each text field keeps across frames.
  (fields (make-hash-table :test 'eql) :type hash-table)
  ;; () -> string or NIL, and (string) -> anything.  Default: a private
  ;; clipboard inside this object.
  (clipboard-get nil)
  (clipboard-set nil)
  (clipboard "" :type string))

(defun make-widgets (context &key clipboard-get clipboard-set)
  "Return widget state for the layout CONTEXT.  CLIPBOARD-GET (no arguments,
returns a string or NIL) and CLIPBOARD-SET (one string) connect copy and
paste to the system clipboard; without them a private clipboard is used."
  (let ((w (%make-widgets :context context)))
    (setf (widgets-clipboard-get w) (or clipboard-get (lambda () (widgets-clipboard w)))
          (widgets-clipboard-set w) (or clipboard-set (lambda (s) (setf (widgets-clipboard w) s))))
    w))

(defun focus (w id)
  "Give the keyboard to the widget ID."
  (setf (widgets-focus w) id))

(defun blur (w)
  "Take the keyboard away from whichever widget has it."
  (setf (widgets-focus w) nil))

(defun wants-text-input-p (w)
  "Return true while a text field has focus: when the platform's text
input (SDL_StartTextInput), which also enables IME composition, should be
on."
  (and (widgets-focus w) (gethash (widgets-focus w) (widgets-fields w)) t))

;;; ------------------------------------------------------------------
;;; Text field state
;;; ------------------------------------------------------------------

(defstruct field
  (text "" :type simple-string)      ; never modified in place (see TEXT-FIELD)
  (display "" :type simple-string)   ; what is drawn: TEXT, or a masked copy
  (caret 0 :type fixnum)             ; index into TEXT, 0..length
  (anchor 0 :type fixnum)            ; other end of the selection (= CARET: none)
  (scroll 0.0 :type single-float)    ; horizontal scroll, >= 0
  (pad-left 0.0 :type single-float)  ; from its style, for CARET-RECT
  (password nil :type boolean)
  (max-length nil)
  (changed nil :type boolean)        ; reported by the next TEXT-FIELD call
  (submitted nil :type boolean)
  (last-edit 0 :type fixnum)         ; GET-INTERNAL-REAL-TIME, restarts the blink
  ;; Measurements, kept until the text, caret or selection changes.
  (measured-for nil)                 ; DISPLAY string they belong to
  (caret-x 0.0 :type single-float)   ; width of DISPLAY before CARET
  (sel-from-x 0.0 :type single-float)
  (sel-to-x 0.0 :type single-float)
  ;; Measured CARET / ANCHOR, to know when to remeasure.
  (measured-caret -1 :type fixnum)
  (measured-anchor -1 :type fixnum)
  ;; Selection highlight layout, remade only when its width changes.
  (sel-layout nil)
  (sel-width -1.0 :type single-float))

(defun field-selection (f)
  "(values start end) of the selection, START <= END."
  (let ((a (field-anchor f)) (c (field-caret f)))
    (if (< a c) (values a c) (values c a))))

(defun set-text (f new)
  "Replace F's text with the fresh string NEW (and its displayed form)."
  (let ((new (coerce new 'simple-string)))
    (when (and (field-max-length f) (> (length new) (field-max-length f)))
      (setf new (subseq new 0 (field-max-length f))))
    (setf (field-text f) new
          (field-display f) (if (field-password f) (make-string (length new) :initial-element #\*) new)
          (field-changed f) t
          (field-caret f) (min (field-caret f) (length new))
          (field-anchor f) (min (field-anchor f) (length new)))))

(defun touch (f)
  (setf (field-last-edit f) (get-internal-real-time)))

(defun printable (string)
  "STRING without control characters (single-line field: no newlines or tabs)."
  (remove-if (lambda (ch) (< (char-code ch) 32)) string))

(defun replace-selection (f string)
  "Put STRING where the selection is (or at the caret)."
  (multiple-value-bind (start end) (field-selection f)
    (let* ((text (field-text f))
           (room (if (field-max-length f)
                     (max 0 (- (field-max-length f) (- (length text) (- end start))))
                     most-positive-fixnum))
           (ins (if (> (length string) room) (subseq string 0 room) string)))
      (setf (field-caret f) (+ start (length ins))
            (field-anchor f) (field-caret f))
      (set-text f (concatenate 'simple-string (subseq text 0 start) ins (subseq text end)))
      (touch f))))

(defun word-char-p (ch) (or (alphanumericp ch) (char= ch #\_)))

(defun word-left (text i)
  "Start of the word before index I (skipping any non-word characters first)."
  (loop while (and (> i 0) (not (word-char-p (char text (1- i))))) do (decf i))
  (loop while (and (> i 0) (word-char-p (char text (1- i)))) do (decf i))
  i)

(defun word-right (text i)
  "End of the word after index I."
  (let ((n (length text)))
    (loop while (and (< i n) (not (word-char-p (char text i)))) do (incf i))
    (loop while (and (< i n) (word-char-p (char text i))) do (incf i))
    i))

;;; ------------------------------------------------------------------
;;; Keyboard (called from the event loop, between frames)
;;; ------------------------------------------------------------------

(defun focused-field (w)
  (and (widgets-focus w) (gethash (widgets-focus w) (widgets-fields w))))

(defun widget-text-input (w string)
  "Insert STRING (typed or IME-composed text) into the focused field,
replacing its selection.  Control characters are dropped."
  (let ((f (focused-field w)))
    (when f
      (let ((s (printable string)))
        (when (plusp (length s)) (replace-selection f s)))))
  (values))

(defun move-caret (f to extend)
  (setf (field-caret f) to)
  (unless extend (setf (field-anchor f) to))
  (touch f))

(defun widget-key (w key &key shift word)
  "Apply an editing key to the focused field.  KEY is one of
  :LEFT :RIGHT :HOME :END        move; with SHIFT, extend the selection;
                                 with WORD, by whole words (Ctrl on
                                 Windows/Linux, Option on macOS)
  :BACKSPACE :DELETE             delete the selection, or a character (a
                                 word with WORD) before / after the caret
  :SELECT-ALL :COPY :CUT :PASTE  the usual shortcuts
  :ENTER                         TEXT-FIELD reports SUBMITTED next frame
  :ESCAPE                        drop focus
Returns true if a focused field used the key."
  (let ((f (focused-field w)))
    (when f
      (let* ((text (field-text f))
             (n (length text))
             (caret (field-caret f)))
        (multiple-value-bind (start end) (field-selection f)
          (let ((selection (/= start end)))
            (ecase key
              (:left (move-caret f (cond ((and selection (not shift)) start)
                                         (word (word-left text caret))
                                         (t (max 0 (1- caret))))
                                 shift))
              (:right (move-caret f (cond ((and selection (not shift)) end)
                                          (word (word-right text caret))
                                          (t (min n (1+ caret))))
                                  shift))
              (:home (move-caret f 0 shift))
              (:end (move-caret f n shift))
              (:backspace
               (cond (selection (replace-selection f ""))
                     ((plusp caret)
                      (setf (field-anchor f) (if word (word-left text caret) (1- caret)))
                      (replace-selection f ""))))
              (:delete
               (cond (selection (replace-selection f ""))
                     ((< caret n)
                      (setf (field-anchor f) (if word (word-right text caret) (1+ caret)))
                      (replace-selection f ""))))
              (:select-all (setf (field-anchor f) 0 (field-caret f) n) (touch f))
              ((:copy :cut)
               (when (and selection (not (field-password f)))   ; never copy a password
                 (funcall (widgets-clipboard-set w) (subseq text start end))
                 (when (eq key :cut) (replace-selection f ""))))
              (:paste
               (let ((s (funcall (widgets-clipboard-get w))))
                 (when (and s (plusp (length s)))
                   (replace-selection f (printable s)))))
              (:enter (setf (field-submitted f) t))
              (:escape (blur w)))))
        t))))

;;; ------------------------------------------------------------------
;;; Style
;;; ------------------------------------------------------------------

(defstruct (text-field-style (:constructor %make-text-field-style))
  "The look of a text field: layout, text configs, colors and border.
Shared; make one with MAKE-TEXT-FIELD-STYLE."
  layout text-config placeholder-config
  background border focus-border corner-radius
  caret-layout caret-color selection-color
  line-sizing                               ; FIXED one line high, shared by highlights
  (pad-left 0.0 :type single-float)
  (pad-top 0.0 :type single-float)
  (inner-pad 0.0 :type single-float))       ; left + right padding

(defun make-text-field-style (ctx text-config
                              &key (width (grow)) (padding-x 8) (padding-y 6)
                                (background (rgba 255 255 255))
                                (border (make-border :color (rgba 200 204 214) :left 1 :right 1 :top 1 :bottom 1))
                                (focus-border (make-border :color (rgba 80 110 200) :left 2 :right 2 :top 2 :bottom 2))
                                (corner-radius (corner-radius 5))
                                (placeholder-color (rgba 150 154 165))
                                (caret-color (text-config-color text-config))
                                (selection-color (rgba 80 130 230 90)))
  "Return a text field style, to build once and share.  TEXT-CONFIG gives
the font; the field uses a copy with :WRAP :NONE, so its text is never
narrowed to fit (fields hold one line: typed and pasted newlines are
dropped).  The
keyword arguments set the width, padding, colors, borders and corner
radius.  CTX's measure function
sizes the field to one line of that font, so register the font first.
SELECTION-COLOR is drawn over the text, so keep it translucent."
  (let* ((tc (copy-text-config-no-wrap text-config (text-config-color text-config)))
         (pc (copy-text-config-no-wrap text-config placeholder-color))
         (line (line-height ctx tc))
         (px (float padding-x 1.0)) (py (float padding-y 1.0)))
    (%make-text-field-style
     :layout (make-layout :width width :height (fixed (+ line py py)) :clip-x t
                          :padding-left px :padding-right px :padding-top py :padding-bottom py
                          :align-y :center)
     :text-config tc :placeholder-config pc
     :background background :border border :focus-border focus-border :corner-radius corner-radius
     :caret-layout (make-layout :width (fixed 2) :height (fixed line))
     :line-sizing (fixed line)
     :caret-color caret-color :selection-color selection-color
     :pad-left px :pad-top py :inner-pad (+ px px))))

(defun copy-text-config-no-wrap (tc color)
  (make-text-config :font (text-config-font tc) :font-size (text-config-font-size tc)
                    :letter-spacing (text-config-letter-spacing tc)
                    :line-height (text-config-line-height tc)
                    :color color :wrap :none))

(defun line-height (ctx tc)
  (if (plusp (text-config-line-height tc))
      (float (text-config-line-height tc) 1.0)
      (float (nth-value 1 (funcall (context-measure-fn ctx) "Ag" 0 2 tc)) 1.0)))

;;; ------------------------------------------------------------------
;;; The widget
;;; ------------------------------------------------------------------

;; Decorations: :PASSTHROUGH, or they would capture clicks meant for the
;; field (a click inside a selection must still place the caret).
(defparameter *caret-float*
  (make-floating :clip-to :attached-parent :z-index 1 :pointer-capture :passthrough))
(defparameter *selection-float*
  (make-floating :clip-to :attached-parent :z-index 1 :pointer-capture :passthrough))
(defparameter *blink* (round (* 0.53 internal-time-units-per-second))
  "Caret on/off period, in internal time units.")

(defun text-width (ctx string end tc)
  (if (zerop end)
      0.0
      (float (funcall (context-measure-fn ctx) string 0 end tc) 1.0)))

(defun index-at (ctx f tc x)
  "The caret index nearest to X, measured from the start of the text."
  (let* ((s (field-display f)) (lo 0) (hi (length s)))
    ;; Smallest index whose prefix reaches X, then the nearer of it and the one before.
    (loop while (< lo hi) do
      (let ((mid (floor (+ lo hi) 2)))
        (if (< (text-width ctx s mid tc) x) (setf lo (1+ mid)) (setf hi mid))))
    (if (and (plusp lo)
             (< (- x (text-width ctx s (1- lo) tc)) (- (text-width ctx s lo tc) x)))
        (1- lo)
        lo)))

(defun remeasure (ctx f tc)
  "Refresh the caret and selection x positions if anything they depend on changed."
  (unless (and (eq (field-measured-for f) (field-display f))
               (= (field-measured-caret f) (field-caret f))
               (= (field-measured-anchor f) (field-anchor f)))
    (let ((s (field-display f)))
      (multiple-value-bind (start end) (field-selection f)
        (setf (field-caret-x f) (text-width ctx s (field-caret f) tc)
              (field-sel-from-x f) (text-width ctx s start tc)
              (field-sel-to-x f) (text-width ctx s end tc)
              (field-measured-for f) s
              (field-measured-caret f) (field-caret f)
              (field-measured-anchor f) (field-anchor f))))))

(defun get-field (w id initial password max-length)
  (or (gethash id (widgets-fields w))
      (let ((f (make-field :password password :max-length max-length)))
        (set-text f initial)
        (setf (field-changed f) nil
              (field-caret f) (length (field-text f))
              (field-anchor f) (field-caret f))
        (setf (gethash id (widgets-fields w)) f))))

(defun text-field (w id style &key (initial "") placeholder password max-length)
  "Declare a single-line text field with element id ID (a symbol or IDI
key: it keys the field's state, so it must be stable).  Call inside
WITH-LAYOUT, every frame.  Returns (values text changed-p submitted-p):
the current text, whether it changed since the last call, and whether
Enter was pressed.  INITIAL is the starting text (first frame only).
PASSWORD draws * for each character and refuses to copy.  MAX-LENGTH caps
the number of characters.
Mouse: a press focuses the field and places the caret; dragging selects.
A press anywhere else drops focus."
  (let* ((ctx (widgets-context w))
         (f (get-field w id initial password max-length))
         (tc (text-field-style-text-config style))
         (focused (eq (widgets-focus w) id)))
    ;; --- pointer, from the last layout ---
    (multiple-value-bind (fx fy) (get-element-data ctx id)
      (declare (ignore fy))
      (let ((px (nth-value 0 (pointer-state ctx)))
            (left (+ fx (text-field-style-pad-left style) (- (field-scroll f)))))
        (cond ((pressed-p ctx id)
               (setf focused t (widgets-focus w) id)
               (move-caret f (index-at ctx f tc (- px left)) nil))
              ((and focused (held-p ctx id) (pointer-down-p ctx))
               ;; dragging: the caret follows, the anchor stays at the press
               (let ((i (index-at ctx f tc (- px left))))
                 (unless (= i (field-caret f)) (move-caret f i t))))
              ((and focused (pointer-pressed-p ctx) (not (pointer-over ctx id)))
               (setf focused nil (widgets-focus w) nil)))))
    (remeasure ctx f tc)
    ;; --- keep the caret inside the visible width (last frame's) ---
    (let ((inner (- (nth-value 2 (get-element-data ctx id)) (text-field-style-inner-pad style)))
          (cx (field-caret-x f)))
      (when (plusp inner)
        (setf (field-scroll f) (max 0.0 (min (field-scroll f) cx)))
        (when (> (- cx (field-scroll f)) (- inner 2))
          (setf (field-scroll f) (- cx (- inner 2))))))
    ;; --- declare ---
    (setf (field-pad-left f) (text-field-style-pad-left style))
    (let ((scroll (field-scroll f))
          (pad-left (text-field-style-pad-left style))
          (pad-top (text-field-style-pad-top style)))
      (with-element (:id id :layout (text-field-style-layout style)
                     :background (text-field-style-background style)
                     :corner-radius (text-field-style-corner-radius style)
                     :border (if focused (text-field-style-focus-border style) (text-field-style-border style))
                     :offset-x (- scroll))
        (if (and placeholder (zerop (length (field-text f))) (not focused))
            (text placeholder (text-field-style-placeholder-config style))
            (text (field-display f) tc))
        (when focused
          (multiple-value-bind (start end) (field-selection f)
            (when (/= start end)
              (let ((width (- (field-sel-to-x f) (field-sel-from-x f))))
                (unless (= width (field-sel-width f))
                  (setf (field-sel-width f) width
                        (field-sel-layout f) (make-layout :width (fixed width)
                                                          :height (text-field-style-line-sizing style))))
                (with-element (:layout (field-sel-layout f) :background (text-field-style-selection-color style)
                               :floating *selection-float*
                               :float-x (+ pad-left (field-sel-from-x f) (- scroll)) :float-y pad-top)))))
          ;; Blink, but stay solid for a moment after each edit or move.
          (when (evenp (floor (- (get-internal-real-time) (field-last-edit f)) *blink*))
            (with-element (:layout (text-field-style-caret-layout style)
                           :background (text-field-style-caret-color style)
                           :floating *caret-float*
                           :float-x (+ pad-left (field-caret-x f) (- scroll) -1) :float-y pad-top))))))
    (let ((changed (field-changed f)) (submitted (field-submitted f)))
      (setf (field-changed f) nil (field-submitted f) nil)
      (values (field-text f) changed submitted))))

(defun text-field-value (w id)
  "Return the text of field ID, or NIL if it hasn't been declared yet."
  (let ((f (gethash id (widgets-fields w))))
    (and f (field-text f))))

(defun set-text-field-value (w id string)
  "Replace the text of field ID (e.g. clear it after Enter); the caret goes
to the end.  Not reported as a change."
  (let ((f (gethash id (widgets-fields w))))
    (when f
      (set-text f (copy-seq string))
      (setf (field-changed f) nil
            (field-caret f) (length (field-text f))
            (field-anchor f) (field-caret f)))))

(defun caret-rect (w)
  "Return the focused field's caret as four values, X, Y, WIDTH and HEIGHT
in layout coordinates from the last layout, or NIL if no field has focus:
where an IME should show its candidate window."
  (let ((f (focused-field w)))
    (when f
      (multiple-value-bind (x y fw h found) (get-element-data (widgets-context w) (widgets-focus w))
        (declare (ignore fw))
        (when found
          (values (+ x (field-pad-left f) (- (field-caret-x f) (field-scroll f))) y 2.0 h))))))
