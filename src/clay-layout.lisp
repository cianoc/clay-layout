;;;; clay-layout.lisp — a port of the layout engine from clay.h (nicbarker/clay)
;;;;
;;;; Scope: sizing (FIT / GROW / PERCENT / FIXED, min/max), padding, child gap,
;;;; alignment, clipping, managed scroll containers, pointer hit-testing and
;;;; button state, cached word-measured text + wrapping, element ids, aspect
;;;; ratio, floating elements with z-ordering, transitions, and render
;;;; commands (rectangle, border, text, image, custom, scissor, overlay).
;;;;
;;;; Usage, mirroring Clay_BeginLayout / CLAY() / CLAY_TEXT / Clay_EndLayout:
;;;;
;;;;   (multiple-value-bind (commands count)
;;;;       (with-layout (ctx 1280 800)
;;;;         (with-element (:id :sidebar :layout *sidebar-layout* :background *panel-color*)
;;;;           (dotimes (i 3)
;;;;             (with-element (:id (idi 'item i) :layout *item-layout*)
;;;;               (text (format nil "Item ~a" i) *body-text*)))))
;;;;     (dotimes (i count)
;;;;       (let ((cmd (svref commands i)))
;;;;         (ecase (render-command-type cmd)
;;;;           (:rectangle ...) (:border ...) (:text ...) ...))))
;;;;
;;;; Like Clay, elements are internal and pooled per context.  The library never
;;;; hands you an element: WITH-ELEMENT returns the element's key, results come
;;;; out as render commands, and anything you need across frames is looked up
;;;; by key (GET-ELEMENT-DATA, FIND-RECORD).  Render commands, like everything
;;;; else per-frame, are valid until the next WITH-LAYOUT on the same context.
;;;;
;;;; Line references (clay.h:NNNN) are to commit e6cc369.

(defpackage :clay-layout
  (:use :cl)
  (:documentation "A port of the Clay UI layout engine.  Declare elements each frame with
WITH-LAYOUT and WITH-ELEMENT; the layout produces render commands to draw.")
  (:export #:make-context #:context-culling #:context-measure-fn
           ;; configuration
           #:fit #:grow #:fixed #:percent #:make-layout #:make-text-config
           #:color #:rgba #:color-r #:color-g #:color-b #:color-a
           #:corner-radius #:make-corner-radius #:corner-radius-top-left
           #:corner-radius-top-right #:corner-radius-bottom-left #:corner-radius-bottom-right
           #:border #:make-border #:border-color #:border-left #:border-right
           #:border-top #:border-bottom #:border-between-children
           #:make-floating #:floating
           ;; transitions
           #:make-transition #:transition #:ease-out #:interpolate-animation
           #:animation #:animation-phase #:animation-initial #:animation-current #:animation-target
           #:animation-elapsed #:animation-duration #:animates-p
           #:transition-state #:make-transition-state
           #:state-x #:state-y #:state-width #:state-height
           #:state-bg-r #:state-bg-g #:state-bg-b #:state-bg-a
           #:state-overlay-r #:state-overlay-g #:state-overlay-b #:state-overlay-a
           #:state-border-r #:state-border-g #:state-border-b #:state-border-a
           #:state-border-left #:state-border-right #:state-border-top #:state-border-bottom
           #:state-border-between
           #:font #:font-p #:font-family #:font-weight #:font-style
           #:font-features #:font-handle
           #:text-config-font #:text-config-font-size #:text-config-letter-spacing
           #:text-config-line-height #:text-config-color
           ;; building a layout
           #:with-layout #:with-element #:text #:idi #:local-id #:local-key
           ;; render commands (Clay_RenderCommand)
           #:render-command #:do-render-commands
           #:render-command-type #:render-command-id #:render-command-part
           #:render-command-x #:render-command-y #:render-command-w #:render-command-h
           #:render-command-color #:render-command-corner-radius #:render-command-border
           #:render-command-clip-x #:render-command-clip-y
           #:render-command-text #:render-command-text-start #:render-command-text-length
           #:render-command-text-config #:render-command-data
           #:render-command-user-data #:render-command-z-index
           ;; element ids + records (state that lasts across frames)
           #:find-record #:get-element-data
           #:element-record #:element-record-key
           #:element-record-x #:element-record-y #:element-record-w #:element-record-h
           #:element-record-generation #:element-record-appeared-this-frame-p
           #:element-record-collision-p
           ;; pointer + managed scrolling
           #:set-pointer-state #:pointer-button-event #:pointer-state #:pointer-over #:pointer-over-ids
           #:pointer-down-p #:pointer-pressed-p #:pointer-released-p
           #:pressed-p #:clicked-p #:held-p #:hovered #:pressed #:clicked #:held
           #:update-scroll-containers #:get-scroll-container-data #:set-scroll-position
           #:scroll-settled-p
           #:animating-p))

(in-package :clay-layout)

(declaim (optimize (speed 2) (safety 1)))

(defconstant +epsilon+ 0.01)              ; CLAY__EPSILON
(defconstant +max-float+ most-positive-single-float)

;;; ------------------------------------------------------------------
;;; Configuration (clay.h:260-410)
;;; ------------------------------------------------------------------

;; Clay packs min/max and percent into a C union, so for a :percent axis `min`
;; is really the percent and `max` is 0.  Lisp structs have no unions, and
;; separate slots avoid reading reinterpreted memory.  Clay mostly skips
;; min/max on percent axes anyway; the one place it doesn't (height
;; propagation, clay.h:2679/2689) is reproduced explicitly in PROPAGATE-HEIGHTS.
;;
;; The library never modifies a configuration object it was given, so one
;; instance can be shared by any number of elements and reused every frame.
;; Define styles once (DEFPARAMETER) rather than per element per frame.
;; Most configuration structs have read-only slots.  SIZING, COLOR and BORDER
;; slots are writable, so that a transition can animate its own private
;; copies in place (no allocation per frame).  Writing to one of these
;; objects from outside changes every element that uses it, from the next
;; layout on.
(defstruct (sizing (:constructor %make-sizing (type min max percent)))
  (type :fit :type (member :fit :grow :percent :fixed))
  (min 0.0 :type single-float)
  (max +max-float+ :type single-float)
  (percent 0.0 :type single-float))

(defvar *fit* (%make-sizing :fit 0.0 +max-float+ 0.0))
(defvar *grow* (%make-sizing :grow 0.0 +max-float+ 0.0))

;; The CLAY_SIZING_* macros (clay.h:70-76).  Argument-less (FIT) and (GROW)
;; return shared instances, so they allocate nothing.
(defun fit (&key (min 0.0) (max +max-float+))
  "Return a sizing that fits the element's content, clamped to MIN and MAX.
With no arguments, return a shared instance."
  (if (and (zerop min) (= max +max-float+))
      *fit*
      (%make-sizing :fit (float min) (float max) 0.0)))
(defun grow (&key (min 0.0) (max +max-float+))
  "Return a sizing that fits the content, then takes a share of the parent's
spare space, clamped to MIN and MAX.  With no arguments, return a shared
instance."
  (if (and (zerop min) (= max +max-float+))
      *grow*
      (%make-sizing :grow (float min) (float max) 0.0)))
(defun fixed (px)
  "Return a sizing of exactly PX layout units."
  (%make-sizing :fixed (float px) (float px) 0.0))
(defun percent (p)
  "Return a sizing of P (0 to 1) times the parent's size along that axis,
less the parent's padding and child gaps."
  (%make-sizing :percent 0.0 +max-float+ (float p)))

(defstruct layout
  "How an element sizes itself and arranges its children.  Read-only and
shared: build each layout once and reuse it.  The slots have no exported
accessors; a layout is only passed to WITH-ELEMENT's :LAYOUT."
  (width *fit* :type sizing :read-only t)
  (height *fit* :type sizing :read-only t)
  (padding-left 0.0 :type single-float :read-only t)
  (padding-right 0.0 :type single-float :read-only t)
  (padding-top 0.0 :type single-float :read-only t)
  (padding-bottom 0.0 :type single-float :read-only t)
  (child-gap 0.0 :type single-float :read-only t)
  (align-x :left :type (member :left :center :right) :read-only t)
  (align-y :top :type (member :top :center :bottom) :read-only t)
  (direction :left-to-right :type (member :left-to-right :top-to-bottom) :read-only t)
  ;; Clay_ClipElementConfig folded in here, since it changes layout behaviour.
  (clip-x nil :type boolean :read-only t)
  (clip-y nil :type boolean :read-only t)
  ;; A fixed offset for the children of a clipping element.
  (child-offset-x 0.0 :type single-float :read-only t)
  (child-offset-y 0.0 :type single-float :read-only t)
  ;; Managed scrolling: the library keeps this element's scroll position across
  ;; frames (wheel, drag, momentum; see UPDATE-SCROLL-CONTAINERS) and offsets
  ;; the children by it, along the clipped axes.  Needs an explicit id.
  ;; Clay's equivalent is `.childOffset = Clay_GetScrollOffset()`.
  (scroll nil :type boolean :read-only t))

(setf (documentation 'make-layout 'function)
      "Return a layout.  Keyword arguments, with their defaults:
  :WIDTH, :HEIGHT        a sizing from FIT, GROW, FIXED or PERCENT; (FIT)
  :PADDING-LEFT, :PADDING-RIGHT, :PADDING-TOP, :PADDING-BOTTOM   0.0
  :CHILD-GAP             space between children; 0.0
  :DIRECTION             :LEFT-TO-RIGHT or :TOP-TO-BOTTOM
  :ALIGN-X               :LEFT, :CENTER or :RIGHT
  :ALIGN-Y               :TOP, :CENTER or :BOTTOM
  :CLIP-X, :CLIP-Y       clip the children to the element on that axis; NIL
  :CHILD-OFFSET-X, :CHILD-OFFSET-Y   shift the children of a clipping
                         element; 0.0
  :SCROLL                keep a scroll position for a clipping element and
                         shift its children by it (see
                         UPDATE-SCROLL-CONTAINERS); NIL
Padding, gaps and offsets must be single-floats.")

(defvar *default-layout* (make-layout)
  "Shared by every WITH-ELEMENT given no :LAYOUT.")

;;; Floating (Clay_FloatingElementConfig, clay.h:484).  An element with a
;;; FLOATING config is taken out of its parent's layout: it doesn't count
;;; towards the parent's size or push its siblings, it is placed relative to
;;; the element it attaches to, it escapes its ancestors' clipping (unless
;;; CLIP-TO says otherwise), and it and its descendants are drawn in Z-INDEX
;;; order above or below the rest.

(deftype attach-point ()
  '(member :left-top :left-center :left-bottom :center-top :center-center :center-bottom
    :right-top :right-center :right-bottom))

(defstruct (floating (:constructor make-floating
                         (&key (attach-to :parent) parent-id (offset-x 0.0) (offset-y 0.0)
                               (expand-w 0.0) (expand-h 0.0) (z-index 0)
                               (element-point :left-top) (parent-point :left-top)
                               (pointer-capture :capture) (clip-to :none)
                          &aux (offset-x (float offset-x 1.0)) (offset-y (float offset-y 1.0))
                               (expand-w (float expand-w 1.0)) (expand-h (float expand-h 1.0)))))
  "Where a floating element is placed and how it is drawn and hit-tested.
Read-only and shared; see MAKE-FLOATING."
  ;; :PARENT (the enclosing element), :ROOT (the window: absolute
  ;; positioning) or :ELEMENT (the element whose id is PARENT-ID; it may be
  ;; declared anywhere in the same layout, before or after this one).
  (attach-to :parent :type (member :parent :root :element) :read-only t)
  (parent-id nil :read-only t)
  ;; Added to the attach position.
  (offset-x 0.0 :type single-float :read-only t)
  (offset-y 0.0 :type single-float :read-only t)
  ;; Grows the element's box (background, border, hit area) by this much on
  ;; each side, without moving or resizing its children.
  (expand-w 0.0 :type single-float :read-only t)
  (expand-h 0.0 :type single-float :read-only t)
  ;; Drawing order: trees are drawn in ascending Z-INDEX, the main tree being
  ;; 0; equal values keep declaration order.  Every render command inside
  ;; carries it as RENDER-COMMAND-Z-INDEX.
  (z-index 0 :type fixnum :read-only t)
  ;; Which point of this element is put on which point of the attach target.
  ;; E.g. a dropdown below its button: element :LEFT-TOP, parent :LEFT-BOTTOM.
  (element-point :left-top :type attach-point :read-only t)
  (parent-point :left-top :type attach-point :read-only t)
  ;; :CAPTURE: elements underneath don't get hover or clicks where this
  ;; covers them.  :PASSTHROUGH: they do.
  (pointer-capture :capture :type (member :capture :passthrough) :read-only t)
  ;; :NONE: not clipped.  :ATTACHED-PARENT: clipped like the attach target's
  ;; contents, e.g. a badge on a row inside a scrolling list.
  (clip-to :none :type (member :none :attached-parent) :read-only t))

(setf (documentation 'make-floating 'function)
      "Return a floating config for WITH-ELEMENT's :FLOATING.  An element with
one is taken out of its parent's layout and placed relative to a target.
Keyword arguments, with their defaults:
  :ATTACH-TO        :PARENT, :ROOT (the window) or :ELEMENT (the element
                    whose id is :PARENT-ID); :PARENT
  :ELEMENT-POINT, :PARENT-POINT   which point of the element goes on which
                    point of the target: :LEFT-TOP, :CENTER-CENTER,
                    :RIGHT-BOTTOM and the other six; :LEFT-TOP
  :OFFSET-X, :OFFSET-Y   added to that position; 0
  :EXPAND-W, :EXPAND-H   grow the element's box on each side without moving
                    its children; 0
  :Z-INDEX          drawing order among trees (the main tree is 0); 0
  :POINTER-CAPTURE  :CAPTURE (elements underneath get no pointer events
                    where this tree is hit) or :PASSTHROUGH; :CAPTURE
  :CLIP-TO          :NONE or :ATTACHED-PARENT (clipped like the target's
                    contents); :NONE")

;;; Visual configuration (Clay_Color, Clay_CornerRadius, Clay_BorderElementConfig).
;;; These only affect render commands, never layout.

(defstruct (color (:constructor rgba (red green blue &optional (alpha 255)
                                      &aux (r (float red)) (g (float green))
                                           (b (float blue)) (a (float alpha)))))
  "A color with channels R, G, B and A, each 0 to 255.  The renderer
decides how to interpret them.  The slots can be set with SETF; the
library never does so to a color it was given, and setting one changes
every element that uses it."
  (r 0.0 :type single-float)
  (g 0.0 :type single-float)
  (b 0.0 :type single-float)
  (a 255.0 :type single-float))

(setf (documentation 'rgba 'function)
      "Return a color with channels RED, GREEN, BLUE and ALPHA, each 0 to 255.
ALPHA defaults to 255.")

(defvar *black* (rgba 0 0 0))

(defstruct (corner-radius (:constructor make-corner-radius
                              (&key ((:top-left tl) 0) ((:top-right tr) 0)
                                    ((:bottom-left bl) 0) ((:bottom-right br) 0)
                               &aux (top-left (float tl)) (top-right (float tr))
                                    (bottom-left (float bl)) (bottom-right (float br)))))
  "The radius of each corner of an element, in layout units."
  (top-left 0.0 :type single-float :read-only t)
  (top-right 0.0 :type single-float :read-only t)
  (bottom-left 0.0 :type single-float :read-only t)
  (bottom-right 0.0 :type single-float :read-only t))

(setf (documentation 'make-corner-radius 'function)
      "Return a corner radius.  :TOP-LEFT, :TOP-RIGHT, :BOTTOM-LEFT and
:BOTTOM-RIGHT are radii in layout units, each 0 by default.")

(defun corner-radius (r)
  "Return a corner radius of R on all four corners."
  (make-corner-radius :top-left r :top-right r :bottom-left r :bottom-right r))

(defstruct (border (:constructor make-border
                       (&key (color *black*) ((:left l) 0) ((:right r) 0) ((:top tp) 0)
                             ((:bottom bt) 0) ((:between-children bc) 0)
                        &aux (left (float l)) (right (float r)) (top (float tp))
                             (bottom (float bt)) (between-children (float bc)))))
  "Border widths and a color.  Borders are drawn inside the element's box.
BETWEEN-CHILDREN draws dividers between children, along the layout direction.
The slots can be set with SETF; the library never does so to a border it was
given, and setting one changes every element that uses it."
  (color *black* :type color)
  (left 0.0 :type single-float)
  (right 0.0 :type single-float)
  (top 0.0 :type single-float)
  (bottom 0.0 :type single-float)
  (between-children 0.0 :type single-float))

(setf (documentation 'make-border 'function)
      "Return a border.  :COLOR (black by default) and the widths :LEFT,
:RIGHT, :TOP, :BOTTOM and :BETWEEN-CHILDREN (each 0 by default).")

;;; Fonts.  Clay's fontId is a uint16 that the measure function and renderer
;;; agree on, so every family/weight/style combination needs its own number.
;;; Here a font is a struct with ONE canonical instance per combination
;;; (always obtained through FONT), which gives:
;;;  * cheap, correct text-cache keys: EQUAL compares structs with EQ, and
;;;    because instances are canonical, EQ means "same face";
;;;  * a HANDLE slot where the measure function / renderer can keep the loaded
;;;    face, so the renderer doesn't have to look the face up per text line.
;;; Invariant: a font plus FONT-SIZE and LETTER-SPACING must fully determine
;;; how wide a string measures, since that is the text cache's key.

(defstruct (font (:constructor %make-font (family weight style features)))
  "A font face: FAMILY, WEIGHT, STYLE and OpenType FEATURES.  There is one
instance per combination; get it with FONT.  FONT-HANDLE is free for the
renderer's own data, such as the loaded face."
  (family :default :read-only t)
  (weight :regular :read-only t)  ; keyword (:regular, :bold ...) or a number for variable fonts
  (style :normal :read-only t)    ; :normal, :italic, :oblique ...
  (features '() :read-only t)     ; OpenType features, e.g. (:tnum :smcp), kept sorted
  (handle nil))                   ; caller's loaded face; filled in lazily

(defvar *fonts* (make-hash-table :test 'equal)
  "Registry of canonical FONT instances.  Shared by all contexts.")

(defun font (family &key (weight :regular) (style :normal) features)
  "Return the canonical font for FAMILY, WEIGHT, STYLE and FEATURES,
creating it on first use.  The same arguments always return the same
object, so it can be called anywhere, including every frame."
  (let* ((features (sort (remove-duplicates features) #'string< :key #'symbol-name))
         (key (list family weight style features)))
    (or (gethash key *fonts*)
        (setf (gethash key *fonts*) (%make-font family weight style features)))))

(defmethod print-object ((f font) stream)
  (print-unreadable-object (f stream :type t)
    (format stream "~s ~s ~s~@[ ~s~]" (font-family f) (font-weight f) (font-style f)
            (font-features f))))

(defstruct text-config
  "How a text element is measured and drawn.  Read-only and shared: build
each one once and reuse it.  The wrap mode and alignment, set with
MAKE-TEXT-CONFIG's :WRAP and :ALIGN, have no exported accessors."
  (font (font :default) :type font :read-only t)
  (font-size 16 :type fixnum :read-only t)
  (letter-spacing 0 :type fixnum :read-only t)
  (line-height 0 :type fixnum :read-only t)
  (wrap :words :type (member :words :newlines :none) :read-only t)
  (align :left :type (member :left :center :right) :read-only t)
  ;; Clay's default text color is all zeros (transparent); opaque black is the
  ;; friendlier default.
  (color *black* :type color :read-only t))

(setf (documentation 'make-text-config 'function)
      "Return a text config.  Keyword arguments, with their defaults:
  :FONT            a FONT; (FONT :DEFAULT)
  :FONT-SIZE       a fixnum; 16
  :LETTER-SPACING  extra space between characters, a fixnum; 0
  :LINE-HEIGHT     a fixnum, or 0 for the font's own; 0
  :WRAP            :WORDS: the element can be narrowed below its text's
                   width, and then wraps at spaces; :NEWLINES or :NONE:
                   the element keeps its text's full width.  Text breaks
                   at newline characters in every mode, so :NEWLINES and
                   :NONE behave identically (as in Clay); :WORDS
  :ALIGN           :LEFT, :CENTER or :RIGHT within the element; :LEFT
  :COLOR           a COLOR; opaque black")

;;; ------------------------------------------------------------------
;;; Elements (Clay_LayoutElement, clay.h:1212) -- internal and pooled
;;; ------------------------------------------------------------------
;;; Each context owns a pool of element structs.  BEGIN-LAYOUT rewinds it, and
;;; every WITH-ELEMENT / TEXT overwrites the next one, so steady-state frames
;;; allocate no elements.  Elements never leave the library.
;;;
;;; Children are not stored per element.  While a parent is open they collect
;;; in CHILD-BUF; when it closes they are copied into the next free stretch of
;;; the context's CHILDREN array, and the element keeps just CHILD-START and
;;; CHILD-COUNT (Clay's layoutElementChildrenBuffer -> layoutElementChildren).
;;; Children close before their parent, so every element's children are
;;; contiguous.

(eval-when (:compile-toplevel :load-toplevel :execute)
  (defparameter *element-slots* '()
    "The names of the ELEMENT struct's slots, in order, recorded by
DEFINE-ELEMENT-STRUCT for COPY-ELEMENT-INTO."))

(defmacro define-element-struct (name-and-options &rest slots)
  "Expand to (DEFSTRUCT NAME-AND-OPTIONS . SLOTS), and record the slot names
in *ELEMENT-SLOTS* at compile time.  Standard Common Lisp has no portable way
to list a structure's slots, and COPY-ELEMENT-INTO needs them all."
  `(progn
     (eval-when (:compile-toplevel :load-toplevel :execute)
       (setf *element-slots* ',(mapcar (lambda (s) (if (consp s) (first s) s)) slots)))
     (defstruct ,name-and-options ,@slots)))

(define-element-struct (element (:constructor %make-element ()))
  ;; The element's full, resolved id: what the user passed, resolved against
  ;; the parent for LOCAL-ID, or an automatic fixnum when no id was given.
  (key nil)
  (rec nil)                         ; this frame's ELEMENT-RECORD (saves a hash lookup)
  ;; NIL exactly when TEXT is non-NIL: the Lisp counterpart of Clay's
  ;; `union { Clay_ElementDeclaration config; struct { textConfig; ... } }`.
  (layout nil :type (or null layout))
  (text nil :type (or null simple-string))        ; non-NIL => text leaf
  (text-config nil :type (or null text-config))
  (child-start 0 :type fixnum)
  (child-count 0 :type fixnum)
  ;; --- visual config (Clay_ElementDeclaration), only read when emitting commands ---
  (background nil :type (or null color))
  (corner-radius nil :type (or null corner-radius))
  (border nil :type (or null border))
  (overlay nil :type (or null color))
  (image nil)                        ; Clay_ImageElementConfig.imageData: anything non-NIL
  (custom nil)                       ; Clay_CustomElementConfig.customData
  (user-data nil)
  ;; Clay_AspectRatioElementConfig: width / height, or 0.0 for none.
  (aspect-ratio 0.0 :type single-float)
  ;; This frame's cap on the height pass, set from the aspect ratio once widths
  ;; are known.  Clay writes it into its per-frame config copy
  ;; (sizing.height.max); configs here are shared and read-only, hence a slot.
  (height-cap most-positive-single-float :type single-float)
  ;; This frame's SCROLL-STATE when the layout has :SCROLL T and clips.
  (scroll nil)
  ;; WITH-ELEMENT's :OFFSET-X / :OFFSET-Y: a per-frame child offset, added to
  ;; the layout's CHILD-OFFSET and the managed scroll position.
  (offset-x 0.0 :type single-float)
  (offset-y 0.0 :type single-float)
  ;; Clay_OnHover: called by SET-POINTER-STATE while the pointer is over it.
  (on-hover nil :type (or null function symbol))
  (hover-data nil)
  ;; --- floating ---
  (floating nil :type (or null floating))
  (float-x 0.0 :type single-float)         ; WITH-ELEMENT's :FLOAT-X/Y, added to the offset
  (float-y 0.0 :type single-float)
  (z-index 0 :type fixnum)                 ; this tree's z (0 for the main tree)
  (float-parent nil)                       ; the enclosing element (for :PARENT)
  (float-target nil)                       ; resolved attach target this frame, or NIL
  (float-clip nil)                         ; the element whose box clips this tree, or NIL
  ;; Nearest ancestor that clips or floats: where this element's clipping
  ;; comes from (Clay's layoutElementClipElementIds, resolved lazily since an
  ;; :ELEMENT target is only known at the end of the layout).
  (clip-anchor nil)
  (placed nil :type boolean)               ; positioned yet this frame?
  ;; --- transitions ---
  (animation nil)                          ; this element's ANIMATION, if it has :TRANSITION
  ;; NIL; T for the retained copy of an element playing its exit transition
  ;; (it takes no space and gets no pointer events); :DONE once that ends.
  (exiting nil)
  ;; Sizing overrides (FIXED, animated width/height), consulted before the layout's.
  (sizing-w nil)
  (sizing-h nil)
  ;; --- computed by the layout pass ---
  (w 0.0 :type single-float)
  (h 0.0 :type single-float)
  (min-w 0.0 :type single-float)
  (min-h 0.0 :type single-float)
  (x 0.0 :type single-float)
  (y 0.0 :type single-float)
  (preferred-w 0.0 :type single-float)   ; unwrapped text size
  (preferred-h 0.0 :type single-float)
  ;; Wrapped lines (Clay__WrappedTextLine) live in the context's line buffer:
  ;; this element's lines are entries [LINE-START, LINE-START + LINE-COUNT).
  (line-start 0 :type fixnum)
  (line-count 0 :type fixnum)
  ;; Text-cache memo.  MEASURED is this frame's cache entry, found once in
  ;; FIT-TEXT and reused by WRAP-TEXT.  ACQUIRE-ELEMENT does NOT reset these
  ;; three slots: in a stable UI the same pool slot holds the same text every
  ;; frame, so if LAST-TEXT and LAST-CONFIG are EQ to this frame's, MEASURED
  ;; is still right and no hashing is needed (Clay gets the same effect by
  ;; hashing static strings by pointer).
  (last-text nil)
  (last-config nil)
  (measured nil))

;;; Axis-generic accessors.  Clay passes `bool xAxis` and writes
;;; `xAxis ? &el->width : &el->height`; in Lisp a SETF-able function does it.

(declaim (inline size min-size other-axis))
(defun size (e axis) (if (eq axis :x) (element-w e) (element-h e)))
(defun (setf size) (v e axis)
  (if (eq axis :x) (setf (element-w e) v) (setf (element-h e) v)))
(defun min-size (e axis) (if (eq axis :x) (element-min-w e) (element-min-h e)))
(defun (setf min-size) (v e axis)
  (if (eq axis :x) (setf (element-min-w e) v) (setf (element-min-h e) v)))
(defun other-axis (axis) (if (eq axis :x) :y :x))

(declaim (inline element-sizing))
(defun element-sizing (e axis)
  "Clay__GetElementSizing: an element with no layout (a text leaf) is FIT."
  (let ((l (element-layout e)))
    (cond ((null l) *fit*)
          ((eq axis :x) (or (element-sizing-w e) (layout-width l)))
          (t (or (element-sizing-h e) (layout-height l))))))

(defun layout-axis (l)
  (if (eq (layout-direction l) :left-to-right) :x :y))

(defun padding-start (l axis)
  (if (eq axis :x) (layout-padding-left l) (layout-padding-top l)))

(defun padding-sum (l axis)
  (if (eq axis :x)
      (+ (layout-padding-left l) (layout-padding-right l))
      (+ (layout-padding-top l) (layout-padding-bottom l))))

(defun clips-p (l axis)
  (if (eq axis :x) (layout-clip-x l) (layout-clip-y l)))
(defun clips-any-p (l) (or (layout-clip-x l) (layout-clip-y l)))

(defun alignment (l axis)
  "Normalise :left/:top -> :start, :right/:bottom -> :end."
  (case (if (eq axis :x) (layout-align-x l) (layout-align-y l))
    ((:left :top) :start)
    (:center :center)
    (t :end)))

(declaim (inline clamp float=))
(defun clamp (v lo hi) (min (max v lo) hi))
(defun float= (a b) (< (abs (- a b)) +epsilon+))   ; Clay__FloatEqual

;;; ------------------------------------------------------------------
;;; Render commands (Clay_RenderCommand, clay.h:700-800) -- also pooled
;;; ------------------------------------------------------------------
;;; One struct type covers every command; which slots are meaningful depends
;;; on TYPE (Clay uses a union, Clay_RenderData):
;;;   :rectangle      COLOR, CORNER-RADIUS
;;;   :border         BORDER (its color and widths), CORNER-RADIUS
;;;   :text           TEXT + TEXT-START + TEXT-LENGTH (a slice, never copied),
;;;                   TEXT-CONFIG (font, size, spacing, line height), COLOR
;;;   :image          DATA (your image), COLOR (tint), CORNER-RADIUS
;;;   :custom         DATA, COLOR, CORNER-RADIUS
;;;   :scissor-start  CLIP-X, CLIP-Y: clip what follows to this box
;;;   :scissor-end    pop the clip
;;;   :overlay-start  COLOR: tint what follows (mix(color, overlay.rgb, overlay.a))
;;;   :overlay-end
;;; ID is the element's key.  PART tells apart several commands from one
;;; element: the line index for :text, the child index for between-children
;;; dividers, 0 otherwise.  Draw them in order; that is already back to front.

(defstruct (render-command (:constructor %make-render-command ()))
  "One drawing instruction from the last layout.  The context reuses these
structs every frame, so read them before the next WITH-LAYOUT.  Fields:
  TYPE         :RECTANGLE, :BORDER, :TEXT, :IMAGE, :CUSTOM, :SCISSOR-START,
               :SCISSOR-END, :OVERLAY-START or :OVERLAY-END
  ID           the element's key; PART numbers its text lines and dividers
  X Y W H      the box, in layout units
  COLOR        fill, text, tint or overlay color, or NIL
  CORNER-RADIUS, BORDER   for :RECTANGLE, :BORDER and :IMAGE
  CLIP-X CLIP-Y           the clipped axes of a :SCISSOR-START
  TEXT TEXT-START TEXT-LENGTH TEXT-CONFIG   one line of a :TEXT
  DATA         WITH-ELEMENT's :IMAGE or :CUSTOM object
  USER-DATA    WITH-ELEMENT's or TEXT's :USER-DATA
  Z-INDEX      the z-index of the tree the element belongs to"
  (type :rectangle :type keyword)
  (id nil)
  (part 0 :type fixnum)
  (x 0.0 :type single-float)
  (y 0.0 :type single-float)
  (w 0.0 :type single-float)
  (h 0.0 :type single-float)
  (color nil)
  (corner-radius nil)
  (border nil)
  (clip-x nil :type boolean)
  (clip-y nil :type boolean)
  (text nil)
  (text-start 0 :type fixnum)
  (text-length 0 :type fixnum)
  (text-config nil)
  (data nil)
  (user-data nil)
  (z-index 0 :type fixnum))

(defmethod print-object ((c render-command) stream)
  (print-unreadable-object (c stream :type t)
    (format stream "~s ~s~@[/~a~] ~,1f ~,1f ~,1f ~,1f~@[ ~s~]"
            (render-command-type c) (render-command-id c)
            (and (plusp (render-command-part c)) (render-command-part c))
            (render-command-x c) (render-command-y c) (render-command-w c) (render-command-h c)
            (and (eq (render-command-type c) :text)
                 (subseq (render-command-text c) (render-command-text-start c)
                         (+ (render-command-text-start c) (render-command-text-length c)))))))

;;; ------------------------------------------------------------------
;;; Context + text measurement cache (clay.h:1286-1306, 1639-1778)
;;; ------------------------------------------------------------------
;;; Clay hand-builds a hash map, a word pool and free lists inside its arena.
;;; Here an EQUAL hash table does the job, and each entry holds a vector of
;;; words.  Eviction keeps Clay's rule (unused for > 2 frames), but sweeps
;;; once per frame instead of lazily while walking hash chains.

(defstruct word
  (start 0 :type fixnum)
  (length 0 :type fixnum)           ; 0 => a newline marker
  (width 0.0 :type single-float))

(defstruct measured-text
  (words #() :type simple-vector)
  (width 0.0 :type single-float)    ; unwrapped
  (height 0.0 :type single-float)
  (min-width 0.0 :type single-float) ; widest single word
  (space-width 0.0 :type single-float) ; width of " " in this font, for wrapping
  (newlines-p nil :type boolean)
  (generation 0 :type fixnum))

(defstruct (pointer-button (:constructor make-pointer-button ()))
  (state :released :type (member :pressed-this-frame :pressed :released-this-frame :released))
  ;; Keys under the pointer when this button went down, for CLICKED-P / HELD-P.
  (press-keys (make-array 16 :initial-element nil) :type simple-vector)
  (press-fill 0 :type fixnum)
  ;; --- event-driven input (POINTER-BUTTON-EVENT) ---
  ;; True once events have been sent for this button; SET-POINTER-STATE then
  ;; ignores its polled argument for it.
  (events-p nil :type boolean)
  ;; The button's level after every event so far.
  (down nil :type boolean)
  ;; Changes not yet reported, oldest first.  They alternate (down, up,
  ;; down, ...), so the first one and a count describe them all.
  (queued-first nil :type boolean)
  (queued-count 0 :type fixnum)
  ;; What was under the pointer at the most recent press event, hit-tested
  ;; then; swapped into PRESS-KEYS when that press is reported.
  (pending-keys (make-array 16 :initial-element nil) :type simple-vector)
  (pending-fill 0 :type fixnum)
  (pending-valid-p nil :type boolean))

(defstruct context
  ;; (lambda (string start end text-config)) => (values width height)
  ;; Clay_SetMeasureTextFunction.  Loading and rasterising fonts is entirely
  ;; the caller's business: read (TEXT-CONFIG-FONT tc), and cache the loaded
  ;; face in its FONT-HANDLE slot if useful.
  (measure-fn (error "measure-fn required") :type function)
  (cache (make-hash-table :test 'equal) :type hash-table)
  ;; Element id -> ELEMENT-RECORD.  Persistent across frames (see below).
  ;; Every key is canonical (see "Element ids"), so EQL suffices.
  (elements (make-hash-table :test 'eql) :type hash-table)
  ;; Parent key -> alist of (label . canonical (parent-key label) key).
  (local-keys (make-hash-table :test 'eql) :type hash-table)
  ;; Clay_ErrorHandler: (lambda (error-type message))
  (error-fn (lambda (type msg) (warn "clay-layout ~s: ~a" type msg)) :type function)
  (culling t :type boolean)            ; Clay_SetCullingEnabled
  (generation 0 :type fixnum)
  (width 0.0 :type single-float)       ; Clay_SetLayoutDimensions, for culling
  (height 0.0 :type single-float)
  ;; --- per-frame pools; rewound (not freed) by BEGIN-LAYOUT ---
  (pool (make-array 256 :initial-element nil) :type simple-vector)            ; element structs
  (pool-fill 0 :type fixnum)
  (children (make-array 256 :initial-element nil) :type simple-vector)        ; every element's children
  (children-fill 0 :type fixnum)
  (commands (make-array 256 :initial-element nil) :type simple-vector)        ; render-command structs
  (command-fill 0 :type fixnum)
  ;; --- building the tree (Clay's openLayoutElementStack + children buffer) ---
  ;; OPEN holds the open elements, innermost last; MARKS holds, for each, the
  ;; CHILD-BUF fill level when it opened.  Its children are everything pushed
  ;; onto CHILD-BUF after that mark.
  (open (make-array 32) :type simple-vector)
  (marks (make-array 32 :element-type 'fixnum) :type (simple-array fixnum (*)))
  ;; Floating children declared so far by each open element: they count
  ;; towards sibling indices (automatic ids) but aren't children.
  (floats (make-array 32 :element-type 'fixnum) :type (simple-array fixnum (*)))
  (open-fill 0 :type fixnum)
  (child-buf (make-array 256) :type simple-vector)
  (child-fill 0 :type fixnum)
  ;; --- other reusable scratch storage ---
  ;; Lookup key for the text cache: filled in place before each GETHASH, and
  ;; copied only when a miss inserts a new entry.
  (probe-key (list nil nil 0 0) :type cons)
  ;; Wrapped-line buffer, struct-of-arrays (Clay's wrappedTextLines array).
  (line-starts (make-array 1024 :element-type 'fixnum) :type (simple-array fixnum (*)))
  (line-lengths (make-array 1024 :element-type 'fixnum) :type (simple-array fixnum (*)))
  (line-widths (make-array 1024 :element-type 'single-float) :type (simple-array single-float (*)))
  (line-fill 0 :type fixnum)
  ;; Resizable-children list for SIZE-CHILDREN (Clay reuses openLayoutElementStack).
  (scratch (make-array 64) :type simple-vector)
  ;; Elements with an aspect ratio, collected during the width pass.
  (aspect (make-array 32 :initial-element nil) :type simple-vector)
  (aspect-fill 0 :type fixnum)
  ;; SCROLL-STATEs of this frame's scroll containers, in declaration order
  ;; (Clay's scrollContainerDatas).  Valid until the next BEGIN-LAYOUT, so
  ;; UPDATE-SCROLL-CONTAINERS, run between frames, sees the last layout's.
  (scrolls (make-array 8 :initial-element nil) :type simple-vector)
  (scrolls-fill 0 :type fixnum)
  ;; Pointer (Clay_PointerData), set by SET-POINTER-STATE.
  (pointer-x -1.0 :type single-float)
  (pointer-y -1.0 :type single-float)
  ;; :LEFT, :RIGHT, :MIDDLE.  Clay has one button; :LEFT is that one (drag
  ;; scrolling uses it).
  (buttons (vector (make-pointer-button) (make-pointer-button) (make-pointer-button))
   :type simple-vector)
  ;; Keys of the elements under the pointer, outermost first (pointerOverIds),
  ;; and the matching pooled elements, for the :ON-HOVER calls.
  (pointer-over (make-array 16 :initial-element nil) :type simple-vector)
  (pointer-over-elements (make-array 16 :initial-element nil) :type simple-vector)
  (pointer-over-fill 0 :type fixnum)
  ;; Tree roots (Clay's layoutElementTreeRoots): the window, then each
  ;; floating element in declaration order.  BY-Z is the same set sorted by
  ;; z-index (stable), for drawing and hit-testing.  Valid until the next
  ;; BEGIN-LAYOUT.
  (roots (make-array 8 :initial-element nil) :type simple-vector)
  (roots-fill 0 :type fixnum)
  (by-z (make-array 8 :initial-element nil) :type simple-vector)
  (current-z 0 :type fixnum)              ; z-index given to new render commands
  ;; Hit-testing visits trees top first; these put the result back in
  ;; bottom-to-top order.
  (segments (make-array 8 :element-type 'fixnum) :type (simple-array fixnum (*)))
  (pointer-over-tmp (make-array 16 :initial-element nil) :type simple-vector)
  (pointer-over-elements-tmp (make-array 16 :initial-element nil) :type simple-vector)
  ;; Transitions: every live ANIMATION (Clay's transitionDatas), including
  ;; those of elements no longer declared that are playing an exit.
  (animations (make-array 8 :initial-element nil) :type simple-vector)
  (animations-fill 0 :type fixnum)
  (dt 0.0 :type single-float)             ; seconds since the last layout
  (last-time 0 :type integer)             ; GET-INTERNAL-REAL-TIME of the last layout
  (root-resized nil :type boolean)        ; window size changed since the last layout
  ;; Layout of the implicit root container, rebuilt only when the size changes.
  (window-layout nil))

(defvar *ctx*)                       ; Clay_GetCurrentContext()

(setf (documentation 'make-context 'function)
      "Return a layout context, which keeps the text cache, element records
and pools across frames.  :MEASURE-FN is required: a function of (STRING
START END TEXT-CONFIG) returning the width and height of that part of
STRING.  :ERROR-FN, a function of (TYPE MESSAGE), receives problems such
as :DUPLICATE-ID; by default it signals a warning.  It can only be given
here: there is no exported accessor to read or change it later.  :CULLING (true by
default) omits render commands for elements outside the window.")

(defun grown (old n)
  "A copy of vector OLD, doubled until it can hold index N."
  (let* ((size (max (1+ n) (* 2 (length old))))
         (new (if (eq (array-element-type old) t)
                  (make-array size :initial-element nil)   ; pools test slots for NIL
                  (make-array size :element-type (array-element-type old)))))
    (replace new old)
    new))

(defmacro do-children ((var e) &body body)
  "Run BODY with VAR bound to each child of element E, in order."
  (let ((arr (gensym)) (i (gensym)) (start (gensym)) (el (gensym)))
    `(let* ((,el ,e)
            (,arr (context-children *ctx*))
            (,start (element-child-start ,el)))
       (loop for ,i of-type fixnum from ,start below (+ ,start (element-child-count ,el))
             do (let ((,var (svref ,arr ,i))) ,@body)))))

(defun measure (string start end tc)
  (multiple-value-bind (w h) (funcall (context-measure-fn *ctx*) string start end tc)
    (values (float w) (float h))))

(defun measure-text-cached (string tc)
  (let* ((probe (context-probe-key *ctx*))
         (cache (context-cache *ctx*))
         (hit (progn
                (setf (first probe) string
                      (second probe) (text-config-font tc)
                      (third probe) (text-config-font-size tc)
                      (fourth probe) (text-config-letter-spacing tc))
                (gethash probe cache))))
    (when hit
      (setf (measured-text-generation hit) (context-generation *ctx*))
      (return-from measure-text-cached hit))
    ;; Miss: split on ' ' and #\Newline, measure each word once.
    (let ((space-w (measure " " 0 1 tc))
          (words (make-array 16 :adjustable t :fill-pointer 0))
          (n (length string))
          (start 0) (line-w 0.0) (max-w 0.0) (max-h 0.0) (min-w 0.0) (newlines nil))
      (flet ((add (s len w) (vector-push-extend (make-word :start s :length len :width w) words)))
        (loop for end from 0 below n
              for ch = (char string end)
              when (or (char= ch #\Space) (char= ch #\Newline))
                do (let ((len (- end start)) (w 0.0))
                     (when (> len 0)
                       (multiple-value-bind (ww hh) (measure string start end tc)
                         (setf w ww max-h (max max-h hh))))
                     (setf min-w (max min-w w))
                     (cond ((char= ch #\Space)
                            (incf w space-w)              ; word "owns" its trailing space
                            (add start (1+ len) w)
                            (incf line-w w))
                           (t
                            (when (> len 0) (add start len w))
                            (add (1+ end) 0 0.0)          ; newline marker
                            (incf line-w w)
                            (setf max-w (max max-w line-w) line-w 0.0 newlines t)))
                     (setf start (1+ end))))
        (when (> n start)
          (multiple-value-bind (w h) (measure string start n tc)
            (add start (- n start) w)
            (incf line-w w)
            (setf max-h (max max-h h) min-w (max min-w w)))))
      (setf (gethash (copy-list probe) cache)   ; the stored key must be a fresh list
            (make-measured-text
             :words (coerce words 'simple-vector)
             :width (- (max max-w line-w) (text-config-letter-spacing tc))
             :height max-h :min-width min-w :space-width space-w :newlines-p newlines
             :generation (context-generation *ctx*))))))

(defun evict-stale-text (ctx)
  (let ((gen (context-generation ctx)))
    (maphash (lambda (k v) (when (> (- gen (measured-text-generation v)) 2)
                             (remhash k (context-cache ctx))))
             (context-cache ctx))))

;;; ------------------------------------------------------------------
;;; Element ids + records  (Clay_LayoutElementHashMapItem, clay.h:1269;
;;;                         Clay__AddHashMapItem 1784; pruning 4786)
;;; ------------------------------------------------------------------
;;; Ids are symbols.  Every key is canonical, i.e. one object per distinct id:
;;;   'sidebar, :sidebar      the symbol itself
;;;   (IDI 'row 3)            a cached (row 3) list: the same object every call
;;;   (LOCAL-ID 'label)       resolved against the parent to a cached
;;;                           (parent-key label) list
;;;   no id                   an automatic fixnum
;;; so the record table compares keys with EQL, and resolving ids allocates
;;; nothing in steady state.  (Clay instead hashes string ids to uint32s, which
;;; is also allocation-free but can collide.)  The record table lives in the
;;; context, so it survives across frames.  Records are the only per-element
;;; state you can hold across frames.  Hit-testing (which Clay does BEFORE the
;;; next layout, against the previous frame's boxes), scroll state, transitions
;;; and floating-element attachment all look things up here.

(defstruct element-record
  "What the context remembers about an element id between frames: its box
from the most recent layout (X Y W H), the GENERATION it was last declared
in, whether it APPEARED-THIS-FRAME-P, and whether its id was declared twice
(COLLISION-P).  See FIND-RECORD and GET-ELEMENT-DATA."
  (key nil)
  ;; This frame's (pooled) element.  Internal: overwritten next frame.
  (element nil :type (or null element))
  ;; Bounding box from the most recent layout.  Copied, so it stays valid
  ;; after the pooled element is reused.
  (x 0.0 :type single-float)
  (y 0.0 :type single-float)
  (w 0.0 :type single-float)
  (h 0.0 :type single-float)
  (generation 0 :type fixnum)            ; last frame this id was declared
  (appeared-this-frame-p t :type boolean); absent last frame (enter transitions)
  (collision-p nil :type boolean)        ; id was declared twice this frame
  ;; Managed-scroll state (a SCROLL-STATE), kept while the element keeps
  ;; being declared as a :SCROLL container; it goes away with the record.
  (scroll nil)
  ;; Its ANIMATION, for a quick lookup (the context's list is authoritative:
  ;; an exiting element's animation outlives its record).
  (animation nil))

;;; ------------------------------------------------------------------
;;; Transitions: configuration and state (Clay_TransitionElementConfig,
;;; Clay_TransitionData, Clay__TransitionDataInternal; clay.h:562-642, 1251)
;;; ------------------------------------------------------------------
;;; An element declared with :TRANSITION animates changes to its box and
;;; colours instead of jumping, and can animate in when it first appears and
;;; out after it stops being declared.  The engine is further down, beside
;;; END-LAYOUT.

;; Property bits (Clay_TransitionProperty; 64, corner radius, is defined by
;; Clay but never animated there either).
(defconstant +tx-x+ 1)
(defconstant +tx-y+ 2)
(defconstant +tx-width+ 4)
(defconstant +tx-height+ 8)
(defconstant +tx-background+ 16)
(defconstant +tx-overlay+ 32)
(defconstant +tx-border-color+ 128)
(defconstant +tx-border-width+ 256)

(defun transition-mask (properties)
  "PROPERTIES (a keyword or a list of them) as a bit mask."
  (let ((mask 0))
    (dolist (p (if (listp properties) properties (list properties)) mask)
      (setf mask
            (logior mask
                    (ecase p
                      (:x +tx-x+) (:y +tx-y+) (:position (logior +tx-x+ +tx-y+))
                      (:width +tx-width+) (:height +tx-height+)
                      ((:size :dimensions) (logior +tx-width+ +tx-height+))
                      ((:bounds :bounding-box) (logior +tx-x+ +tx-y+ +tx-width+ +tx-height+))
                      (:background +tx-background+) (:overlay +tx-overlay+)
                      (:border-color +tx-border-color+) (:border-width +tx-border-width+)
                      (:border (logior +tx-border-color+ +tx-border-width+))))))))

(defstruct (transition (:constructor %make-transition))
  "How an element animates its changes, appearance and disappearance.
Read-only and shared; see MAKE-TRANSITION."
  (handler 'ease-out :type (or function symbol))
  (duration 0.25 :type single-float)
  (properties 0 :type fixnum)
  (interaction :disable-while-moving :type (member :disable-while-moving :allow))
  (enter nil :type (or null function symbol))
  (enter-trigger :skip-on-first-parent-frame
   :type (member :skip-on-first-parent-frame :trigger-on-first-parent-frame))
  (exit nil :type (or null function symbol))
  (exit-trigger :skip-when-parent-exits
   :type (member :skip-when-parent-exits :trigger-when-parent-exits))
  (exit-order :underneath :type (member :underneath :natural :above)))

(defun make-transition (&key (handler 'ease-out) (duration 0.25) (properties :position)
                          (interaction :disable-while-moving)
                          enter (enter-trigger :skip-on-first-parent-frame)
                          exit (exit-trigger :skip-when-parent-exits) (exit-order :underneath))
  "Return a transition config for WITH-ELEMENT's :TRANSITION.  Like the
other configs it is read-only and shared.
  PROPERTIES     what animates: :X :Y :POSITION :WIDTH :HEIGHT :SIZE :BOUNDS
                 :BACKGROUND :OVERLAY :BORDER-COLOR :BORDER-WIDTH :BORDER, or a
                 list of them.  Position animates when the element moves
                 within its parent (not when the parent moves, nor when the
                 window is resized); size when its size changes; colors and
                 border widths when the configured values change.
  DURATION       seconds, as passed to the handler.
  HANDLER        (fn animation) -> true when finished: sets the animation's
                 CURRENT state from its INITIAL and TARGET, ELAPSED and
                 DURATION.  EASE-OUT by default; see INTERPOLATE-ANIMATION.
  ENTER          (fn state properties) -> state: the state to animate FROM
                 when the element first appears (modify STATE, a copy of the
                 target, and return it).  NIL: appear without animating.
  ENTER-TRIGGER  :SKIP-ON-FIRST-PARENT-FRAME (no enter animation if the
                 parent appeared in the same frame, e.g. the whole panel
                 opened) or :TRIGGER-ON-FIRST-PARENT-FRAME.
  EXIT           (fn state properties) -> state: the state to animate TO after
                 the element stops being declared; it stays on screen
                 (without taking space or getting pointer events) until the
                 handler finishes.  NIL: disappear at once.
  EXIT-TRIGGER   :SKIP-WHEN-PARENT-EXITS or :TRIGGER-WHEN-PARENT-EXITS.
  EXIT-ORDER     where the exiting element is drawn among its old siblings:
                 :UNDERNEATH, :NATURAL (its old place) or :ABOVE.
  INTERACTION    :DISABLE-WHILE-MOVING (no pointer events while entering,
                 exiting or changing position) or :ALLOW (only while exiting)."
  (%make-transition :handler handler :duration (float duration 1.0)
                    :properties (transition-mask properties) :interaction interaction
                    :enter enter :enter-trigger enter-trigger
                    :exit exit :exit-trigger exit-trigger :exit-order exit-order))

;;; Everything a transition animates (Clay_TransitionData), as floats so it
;;; interpolates without allocating.  Colours are 0-255 per channel.
(defstruct (transition-state (:conc-name state-))
  "The values a transition animates, as single-floats: the box (STATE-X,
STATE-Y, STATE-WIDTH, STATE-HEIGHT), the background, overlay and border
colors (STATE-BG-R .. STATE-BG-A, STATE-OVERLAY-R .. -A, STATE-BORDER-R ..
-A, each 0 to 255) and the border widths (STATE-BORDER-LEFT, -RIGHT, -TOP,
-BOTTOM, -BETWEEN).  Enter and exit functions receive one and return it."
  (x 0.0 :type single-float) (y 0.0 :type single-float)
  (width 0.0 :type single-float) (height 0.0 :type single-float)
  (bg-r 0.0 :type single-float) (bg-g 0.0 :type single-float)
  (bg-b 0.0 :type single-float) (bg-a 0.0 :type single-float)
  (overlay-r 0.0 :type single-float) (overlay-g 0.0 :type single-float)
  (overlay-b 0.0 :type single-float) (overlay-a 0.0 :type single-float)
  (border-r 0.0 :type single-float) (border-g 0.0 :type single-float)
  (border-b 0.0 :type single-float) (border-a 0.0 :type single-float)
  (border-left 0.0 :type single-float) (border-right 0.0 :type single-float)
  (border-top 0.0 :type single-float) (border-bottom 0.0 :type single-float)
  (border-between 0.0 :type single-float))

(setf (documentation 'make-transition-state 'function)
      "Return a transition state with every value 0.0 (or as given by the
keyword argument named after the slot).")

(defun copy-state-into (dst src)
  (setf (state-x dst) (state-x src) (state-y dst) (state-y src)
        (state-width dst) (state-width src) (state-height dst) (state-height src)
        (state-bg-r dst) (state-bg-r src) (state-bg-g dst) (state-bg-g src)
        (state-bg-b dst) (state-bg-b src) (state-bg-a dst) (state-bg-a src)
        (state-overlay-r dst) (state-overlay-r src) (state-overlay-g dst) (state-overlay-g src)
        (state-overlay-b dst) (state-overlay-b src) (state-overlay-a dst) (state-overlay-a src)
        (state-border-r dst) (state-border-r src) (state-border-g dst) (state-border-g src)
        (state-border-b dst) (state-border-b src) (state-border-a dst) (state-border-a src)
        (state-border-left dst) (state-border-left src) (state-border-right dst) (state-border-right src)
        (state-border-top dst) (state-border-top src) (state-border-bottom dst) (state-border-bottom src)
        (state-border-between dst) (state-border-between src))
  dst)

;;; One per element with a transition (Clay__TransitionDataInternal).  The
;;; handler receives it: ANIMATION-PHASE, -INITIAL, -CURRENT, -TARGET,
;;; -ELAPSED, -DURATION and ANIMATES-P are its public readers.
(defstruct (animation (:constructor make-animation (key)))
  "The running state of one element's transition, passed to its handler.
ANIMATION-PHASE is :IDLE, :ENTERING, :TRANSITIONING or :EXITING.  The
handler sets ANIMATION-CURRENT from ANIMATION-INITIAL and ANIMATION-TARGET
(each a TRANSITION-STATE), ANIMATION-ELAPSED and ANIMATION-DURATION, for
the properties ANIMATES-P reports."
  (key nil)
  (element nil)                            ; this frame's element, or the exiting copy
  (parent-key nil)
  (sibling-index 0 :type fixnum)           ; for EXIT-ORDER :NATURAL
  (config nil)                             ; this frame's TRANSITION
  (phase :idle :type (member :idle :entering :transitioning :exiting))
  (initial (make-transition-state) :type transition-state)
  (current (make-transition-state) :type transition-state)
  (target (make-transition-state) :type transition-state)
  (scratch (make-transition-state) :type transition-state)
  (elapsed 0.0 :type single-float)
  (active 0 :type fixnum)                  ; properties animating now
  (old-rel-x 0.0 :type single-float)       ; position within the parent last frame
  (old-rel-y 0.0 :type single-float)
  (reparented nil :type boolean)
  (seen -1 :type fixnum)                   ; generation it was last declared with :TRANSITION
  (override nil :type boolean)             ; apply CURRENT in this frame's second pass
  (gone nil :type boolean)                 ; scratch flags for END-LAYOUT
  (doomed nil :type boolean)
  ;; Private, mutable stand-ins for the element's configs while animating.
  (sizing-w nil) (sizing-h nil) (background nil) (overlay nil) (border nil)
  (exit-floating nil)
  ;; Copy of the element's subtree from the last frame it was declared, for
  ;; the exit transition: SNAP holds element structs (pre-order, root first,
  ;; reused frame to frame); element I's children are SNAP indices
  ;; KIDS[KID-START[I] .. KID-START[I]+KID-COUNT[I]).
  (snap (make-array 4 :initial-element nil) :type simple-vector)
  (snap-n 0 :type fixnum)
  (kid-start (make-array 4 :element-type 'fixnum) :type (simple-array fixnum (*)))
  (kid-count (make-array 4 :element-type 'fixnum) :type (simple-array fixnum (*)))
  (kids (make-array 4 :element-type 'fixnum) :type (simple-array fixnum (*)))
  (kids-fill 0 :type fixnum))

(defun animation-duration (a)
  "Return the duration in seconds of A's transition."
  (transition-duration (animation-config a)))

(defun animates-p (a property)
  "Return true if PROPERTY of A is animating now.  PROPERTY is one of :X :Y
:WIDTH :HEIGHT :BACKGROUND :OVERLAY :BORDER-COLOR :BORDER-WIDTH, or a group
such as :POSITION.  For handlers."
  (logtest (animation-active a) (transition-mask property)))

(defun animation-blocks-pointer-p (a)
  (let ((phase (animation-phase a)))
    (or (eq phase :exiting)
        (and (eq (transition-interaction (animation-config a)) :disable-while-moving)
             (or (eq phase :entering)
                 (and (eq phase :transitioning)
                      (logtest (animation-active a) (logior +tx-x+ +tx-y+))))))))


;;; Id constructors, the equivalents of Clay's id macros.

(deftype id-symbol () '(and symbol (not null)))

(defvar *indexed-ids* (make-hash-table :test 'eq)
  "SYMBOL -> simple-vector whose Ith entry is the canonical (SYMBOL I) key.
Shared by all contexts; grows to the largest index used per symbol.")

(defun idi (symbol index)
  "Return the canonical key (SYMBOL INDEX), for one id per item of a loop
(CLAY_IDI).  The same arguments return the same object, so only the first
call allocates."
  (check-type symbol id-symbol)
  (check-type index (and fixnum (integer 0)))
  (let ((v (gethash symbol *indexed-ids*)))
    (when (or (null v) (>= index (length v)))
      (setf v (setf (gethash symbol *indexed-ids*)
                    (if v (grown v index) (make-array (max 8 (1+ index)) :initial-element nil)))))
    (or (svref v index) (setf (svref v index) (list symbol index)))))

(defun canonical-idi-p (id)
  (and (consp id) (typep (car id) 'id-symbol) (consp (cdr id)) (typep (cadr id) 'fixnum)
       (let ((v (gethash (car id) *indexed-ids*)))
         (and v (< -1 (cadr id) (length v)) (eq id (svref v (cadr id)))))))

(defstruct (local-id-marker (:constructor %make-local-id-marker (label))
                            (:print-function (lambda (m s d) (declare (ignore d))
                                               (format s "#<LOCAL-ID ~s>" (local-id-marker-label m)))))
  (label nil :read-only t))

(defvar *local-id-markers* (make-hash-table :test 'eq))

(defun local-id (symbol)
  "Return a marker for an id that is unique only within its parent
(CLAY_ID_LOCAL).  The element's key becomes (parent-key SYMBOL), which
LOCAL-KEY looks up.  Only the first call allocates."
  (check-type symbol id-symbol)
  (or (gethash symbol *local-id-markers*)
      (setf (gethash symbol *local-id-markers*) (%make-local-id-marker symbol))))

(defun intern-local-key (ctx parent-key label)
  "The canonical (PARENT-KEY LABEL) key, creating it on first use.  Kept per
context and dropped with the parent's record, since automatic parent keys
change whenever the tree's shape does."
  (let* ((table (context-local-keys ctx))
         (entries (gethash parent-key table)))
    (or (cdr (assoc label entries :test #'eq))
        (let ((key (list parent-key label)))
          (setf (gethash parent-key table) (acons label key entries))
          key))))

(defun local-key (ctx parent-id label)
  "Return the key of the element declared with (LOCAL-ID LABEL) under
PARENT-ID, for FIND-RECORD and GET-ELEMENT-DATA, or NIL if there is none."
  (cdr (assoc label (gethash parent-id (context-local-keys ctx)) :test #'eq)))

(defun mix-hash (seed n)
  "Clay__HashNumber (clay.h:1424): Jenkins one-at-a-time over two integers."
  (let ((h (ldb (byte 32 0) (+ seed n 48))))
    (setf h (ldb (byte 32 0) (+ h (ash h 10))))
    (setf h (logxor h (ash h -6)))
    (setf h (ldb (byte 32 0) (+ h (ash h 3))))
    (setf h (logxor h (ash h -11)))
    (setf h (ldb (byte 32 0) (+ h (ash h 15))))
    (1+ h)))                               ; 0 is reserved as "no id", as in Clay

(defun resolve-key (id parent-key sibling-index)
  "The full key for an element opened with ID under a parent whose key is
PARENT-KEY, as its SIBLING-INDEX'th child.  Clay__OpenElement does the same."
  (cond ((null id)
         ;; Automatic: stable while the tree shape is stable.  A plain fixnum
         ;; (no allocation).
         (mix-hash (if (typep parent-key 'fixnum) parent-key (sxhash parent-key))
                   sibling-index))
        ((symbolp id) id)
        ((local-id-marker-p id)
         (intern-local-key *ctx* parent-key (local-id-marker-label id)))
        ((canonical-idi-p id) id)
        (t
         (error "Invalid element id ~s: ids are symbols, (IDI symbol index) or (LOCAL-ID symbol)."
                id))))

(defun register-element (ctx e key)
  "Clay__AddHashMapItem: insert or refresh E's record under KEY."
  (let* ((table (context-elements ctx))
         (gen (context-generation ctx))
         (rec (gethash key table)))
    (cond ((null rec)
           (setf (element-rec e)
                 (setf (gethash key table)
                       (make-element-record :key key :element e :generation gen
                                            :appeared-this-frame-p t))))
          ((= (element-record-generation rec) gen)
           ;; Second declaration this frame: keep the first, flag it.  This
           ;; element gets no record, so its box isn't stored.
           (setf (element-record-collision-p rec) t)
           (funcall (context-error-fn ctx) :duplicate-id
                    (format nil "An element with id ~s was already declared during this layout." key)))
          (t
           (setf (element-record-appeared-this-frame-p rec)
                 (< (element-record-generation rec) (1- gen))
                 (element-record-element rec) e
                 (element-record-generation rec) gen
                 (element-record-collision-p rec) nil
                 (element-rec e) rec)))))

(defun prune-records (ctx)
  "Drop ids that weren't declared this frame (clay.h:4786)."
  (let ((gen (context-generation ctx))
        (table (context-elements ctx))
        (local-keys (context-local-keys ctx)))
    (maphash (lambda (k rec)
               (when (< (element-record-generation rec) gen)
                 (remhash k table)
                 (remhash k local-keys)))     ; its children's local keys go too
             table)))

;;; Public lookups
(defun find-record (ctx id)
  "Return the ELEMENT-RECORD for ID, or NIL.  ID is a symbol, an IDI key, a
key from LOCAL-KEY, or a key returned by WITH-ELEMENT or TEXT."
  (values (gethash id (context-elements ctx))))

(defun get-element-data (ctx id)
  "Return element ID's box from the most recent layout as five values: X,
Y, W, H and whether ID was found (Clay_GetElementData)."
  (let ((rec (find-record ctx id)))
    (if rec
        (values (element-record-x rec) (element-record-y rec)
                (element-record-w rec) (element-record-h rec) t)
        (values 0.0 0.0 0.0 0.0 nil))))

;;; ------------------------------------------------------------------
;;; Pass 1 happens while declaring: bottom-up "fit" sizing on close
;;; (Clay__CloseElement, clay.h:1867; Clay__OpenTextElement, 2083)
;;; ------------------------------------------------------------------
;;; Children always close before their parent, so when an element closes all
;;; its children already have their fit sizes.  No separate traversal needed.

(defun element-measured-text (e)
  "E's text-cache entry: from the pool slot's memo when the string and config
objects are the ones it held last frame, else from the cache (hashing the
string's contents)."
  (let ((text (element-text e))
        (tc (element-text-config e))
        (m (element-measured e)))
    (if (and m (eq text (element-last-text e)) (eq tc (element-last-config e)))
        (setf (measured-text-generation m) (context-generation *ctx*))  ; keep it from eviction
        (setf m (measure-text-cached text tc)
              (element-measured e) m
              (element-last-text e) text
              (element-last-config e) tc))
    m))

(defun fit-text (e)
  (let* ((tc (element-text-config e))
         (m (element-measured-text e))
         (h (if (plusp (text-config-line-height tc))
                (float (text-config-line-height tc))
                (measured-text-height m))))
    (setf (element-w e) (measured-text-width m)
          (element-h e) h
          (element-min-w e) (measured-text-min-width m)
          (element-min-h e) h
          (element-preferred-w e) (measured-text-width m)
          (element-preferred-h e) (measured-text-height m))))

(defun update-aspect-ratio-box (e)
  "Clay__UpdateAspectRatioBox (clay.h:1857): if exactly one of E's dimensions
is still 0, derive it from the other and the aspect ratio."
  (let ((ratio (element-aspect-ratio e)))
    (when (/= ratio 0.0)
      (cond ((and (zerop (element-w e)) (/= (element-h e) 0.0))
             (setf (element-w e) (* (element-h e) ratio)))
            ((and (/= (element-w e) 0.0) (zerop (element-h e)))
             (setf (element-h e) (/ (element-w e) ratio)))))))

(defun laid-out-child-count (e)
  "E's children that take up space: all but exiting ones (see transitions)."
  (let ((n 0))
    (declare (fixnum n))
    (do-children (c e) (unless (element-exiting c) (incf n)))
    n))

(defun fit-element (e)
  "Fit size of container E from its (already sized) children."
  (let* ((l (element-layout e))
         (along (layout-axis l))
         (across (other-axis along))
         (pad-along (padding-sum l along))
         (pad-across (padding-sum l across)))
    (declare (single-float pad-along pad-across))
    ;; Along the layout axis: sum.  Across it: max.  Clip containers don't
    ;; propagate their children's minimum size (they can shrink and scroll).
    ;; (Faithful to Clay: a childless element's cross size starts at 0.)
    (let ((dim-along pad-along) (min-along pad-along) (dim-across 0.0) (min-across 0.0) (n 0))
      (declare (single-float dim-along min-along dim-across min-across) (fixnum n))
      (do-children (c e)
        (unless (element-exiting c)            ; an exiting element takes no space
          (incf n)
          (incf dim-along (size c along))
          (setf dim-across (max dim-across (+ (size c across) pad-across)))
          (unless (clips-p l along) (incf min-along (min-size c along)))
          (unless (clips-p l across)
            (setf min-across (max min-across (+ (min-size c across) pad-across))))))
      (let ((gaps (* (max 0 (1- n)) (layout-child-gap l))))
        (incf dim-along gaps)
        (unless (clips-p l along) (incf min-along gaps)))
      (setf (size e along) dim-along (min-size e along) min-along
            (size e across) dim-across (min-size e across) min-across))
    ;; Clamp to the configured min/max; percent axes are resolved later.
    (dolist (axis '(:x :y))
      (let ((s (element-sizing e axis)))
        (if (eq (sizing-type s) :percent)
            (setf (size e axis) 0.0)
            (setf (size e axis) (clamp (size e axis) (sizing-min s) (sizing-max s))
                  (min-size e axis) (clamp (min-size e axis) (sizing-min s) (sizing-max s))))))
    (update-aspect-ratio-box e)))

;;; ------------------------------------------------------------------
;;; Building: the element pool and the open-element stack
;;; ------------------------------------------------------------------

(defun acquire-element (ctx key)
  "The next pooled element, with every slot reset.  Allocates only when this
frame has more elements than any frame before it."
  (let ((i (context-pool-fill ctx)))
    (when (>= i (length (context-pool ctx)))
      (setf (context-pool ctx) (grown (context-pool ctx) i)))
    (let ((e (or (svref (context-pool ctx) i)
                 (setf (svref (context-pool ctx) i) (%make-element)))))
      (setf (context-pool-fill ctx) (1+ i))
      (setf (element-key e) key (element-rec e) nil
            (element-layout e) nil (element-text e) nil (element-text-config e) nil
            (element-child-start e) 0 (element-child-count e) 0
            (element-background e) nil (element-corner-radius e) nil
            (element-border e) nil (element-overlay e) nil
            (element-image e) nil (element-custom e) nil (element-user-data e) nil
            (element-w e) 0.0 (element-h e) 0.0 (element-min-w e) 0.0 (element-min-h e) 0.0
            (element-x e) 0.0 (element-y e) 0.0
            (element-preferred-w e) 0.0 (element-preferred-h e) 0.0
            (element-line-start e) 0 (element-line-count e) 0
            (element-aspect-ratio e) 0.0 (element-height-cap e) +max-float+
            (element-scroll e) nil (element-offset-x e) 0.0 (element-offset-y e) 0.0
            (element-on-hover e) nil (element-hover-data e) nil
            (element-floating e) nil (element-float-x e) 0.0 (element-float-y e) 0.0
            (element-z-index e) 0 (element-float-parent e) nil (element-float-target e) nil
            (element-float-clip e) nil (element-clip-anchor e) nil (element-placed e) nil
            (element-animation e) nil (element-exiting e) nil (element-sizing-w e) nil (element-sizing-h e) nil)
      (register-element ctx e key)
      e)))

(defun push-child (ctx e)
  "Record E as a child of whichever element is currently open."
  (let ((i (context-child-fill ctx)))
    (when (>= i (length (context-child-buf ctx)))
      (setf (context-child-buf ctx) (grown (context-child-buf ctx) i)))
    (setf (svref (context-child-buf ctx) i) e
          (context-child-fill ctx) (1+ i))))

(defun parent-and-index (ctx)
  "The open parent and the sibling index the next child will get."
  (let ((top (1- (context-open-fill ctx))))
    (when (minusp top)
      (error "WITH-ELEMENT and TEXT may only be used inside WITH-LAYOUT."))
    ;; Floating children count too, as in Clay (children.length +
    ;; floatingChildrenCount): they aren't children, but they still need
    ;; their own automatic ids, distinct from their siblings'.
    (values (svref (context-open ctx) top)
            (+ (- (context-child-fill ctx) (aref (context-marks ctx) top))
               (aref (context-floats ctx) top)))))

;;; Managed scroll containers (Clay__ScrollContainerDataInternal, clay.h:1233)

(defstruct (scroll-state (:constructor make-scroll-state (key)))
  (key nil)
  ;; The scroll position: <= 0, and the children are offset by it.
  (x 0.0 :type single-float)
  (y 0.0 :type single-float)
  (momentum-x 0.0 :type single-float)
  (momentum-y 0.0 :type single-float)
  ;; Drag scrolling: where the drag (re)started, and for how long.
  (origin-x 0.0 :type single-float)
  (origin-y 0.0 :type single-float)
  (pointer-origin-x 0.0 :type single-float)
  (pointer-origin-y 0.0 :type single-float)
  (momentum-time 0.0 :type single-float)
  (dragging-p nil :type boolean)          ; pointerScrollActive
  ;; From the most recent layout.
  (clip-x nil :type boolean)
  (clip-y nil :type boolean)
  (w 0.0 :type single-float)              ; the container's size
  (h 0.0 :type single-float)
  (content-w 0.0 :type single-float)      ; its children's extent, padding included
  (content-h 0.0 :type single-float))

(defun register-scroll (ctx e)
  "Attach E's persistent SCROLL-STATE (creating it on first sight) and list it
for UPDATE-SCROLL-CONTAINERS.  Clay__ConfigureOpenElement, clay.h:2163."
  (let* ((rec (element-rec e))
         (s (or (element-record-scroll rec)
                (setf (element-record-scroll rec) (make-scroll-state (element-key e)))))
         (l (element-layout e))
         (i (context-scrolls-fill ctx)))
    (setf (scroll-state-clip-x s) (layout-clip-x l)
          (scroll-state-clip-y s) (layout-clip-y l)
          (element-scroll e) s)
    (when (>= i (length (context-scrolls ctx)))
      (setf (context-scrolls ctx) (grown (context-scrolls ctx) i)))
    (setf (svref (context-scrolls ctx) i) s
          (context-scrolls-fill ctx) (1+ i))))

(defun open-element (id &optional (parent-required t))
  "Clay__OpenElementWithId: resolve the id, take a pooled element and push it
on the open stack.  CONFIGURE-ELEMENT follows; in between, the element's
configuration is evaluated with it open, so HOVERED etc. can be used there
(as Clay's CLAY() macro allows)."
  (let* ((ctx *ctx*)
         (key (if parent-required
                  (multiple-value-bind (parent index) (parent-and-index ctx)
                    (resolve-key id (element-key parent) index))
                  id))                          ; the root container
         (e (acquire-element ctx key))
         (i (context-open-fill ctx)))
    (setf (element-layout e) *default-layout*)
    (when (>= i (length (context-open ctx)))
      (setf (context-open ctx) (grown (context-open ctx) i)
            (context-marks ctx) (grown (context-marks ctx) i)
            (context-floats ctx) (grown (context-floats ctx) i)))
    (setf (svref (context-open ctx) i) e
          (aref (context-marks ctx) i) (context-child-fill ctx)
          (aref (context-floats ctx) i) 0
          (context-open-fill ctx) (1+ i))
    e))

(defun push-root (ctx e)
  (let ((i (context-roots-fill ctx)))
    (when (>= i (length (context-roots ctx)))
      (setf (context-roots ctx) (grown (context-roots ctx) i)))
    (setf (svref (context-roots ctx) i) e
          (context-roots-fill ctx) (1+ i))))

(defun configure-element (e layout background corner-radius border overlay image custom user-data
                          aspect-ratio offset-x offset-y on-hover hover-data
                          floating float-x float-y z-index transition)
  "Clay__ConfigureOpenElement."
  (let* ((ctx *ctx*)
         (top (1- (context-open-fill ctx)))
         (parent (and (plusp top) (svref (context-open ctx) (1- top)))))
    (setf (element-layout e) (or layout *default-layout*)
          (element-background e) background
          (element-corner-radius e) corner-radius
          (element-border e) border
          (element-overlay e) overlay
          (element-image e) image
          (element-custom e) custom
          (element-user-data e) user-data
          (element-aspect-ratio e) (if aspect-ratio (float aspect-ratio 1.0) 0.0)
          (element-offset-x e) (if offset-x (float offset-x 1.0) 0.0)
          (element-offset-y e) (if offset-y (float offset-y 1.0) 0.0)
          (element-on-hover e) on-hover
          (element-hover-data e) hover-data)
    (when parent
      (setf (element-clip-anchor e)
            (if (or (clips-any-p (element-layout parent)) (element-floating parent))
                parent
                (element-clip-anchor parent))))
    (cond (floating
           (unless parent
             (error "The root container can't float."))
           (setf (element-floating e) floating
                 (element-float-parent e) parent
                 (element-float-x e) (if float-x (float float-x 1.0) 0.0)
                 (element-float-y e) (if float-y (float float-y 1.0) 0.0)
                 (element-z-index e) (or z-index (floating-z-index floating)))
           (push-root ctx e))
          ((or float-x float-y z-index)
           (error ":FLOAT-X, :FLOAT-Y and :Z-INDEX need a :FLOATING config.")))
    (when transition
      (register-animation ctx e parent transition))
    (let ((l (element-layout e)) (rec (element-rec e)))
      (when rec                         ; NIL for the losing side of a duplicate id
        (if (and (layout-scroll l) (or (layout-clip-x l) (layout-clip-y l)))
            (register-scroll ctx e)
            ;; No longer a scroll container: forget the position, as Clay does.
            (when (element-record-scroll rec) (setf (element-record-scroll rec) nil)))))
    e))

(defun close-element ()
  "Clay__CloseElement: move children into the shared array, compute the fit
size, attach to the parent.  Returns the element's key."
  (let* ((ctx *ctx*)
         (top (1- (context-open-fill ctx)))
         (e (svref (context-open ctx) top))
         (mark (aref (context-marks ctx) top))
         (end (context-child-fill ctx))
         (n (- end mark))
         (start (context-children-fill ctx)))
    (when (> (+ start n) (length (context-children ctx)))
      (setf (context-children ctx) (grown (context-children ctx) (+ start n))))
    (replace (context-children ctx) (context-child-buf ctx) :start1 start :start2 mark :end2 end)
    (fill (context-child-buf ctx) nil :start mark :end end)
    (setf (element-child-start e) start
          (element-child-count e) n
          (context-children-fill ctx) (+ start n)
          (svref (context-open ctx) top) nil
          (context-open-fill ctx) top
          (context-child-fill ctx) mark)
    (fit-element e)
    (when (plusp top)                                 ; the root container has no parent
      (if (element-floating e)
          (incf (aref (context-floats ctx) (1- top))) ; its own tree, not a child
          (push-child ctx e)))
    (element-key e)))

(defmacro with-element ((&key id layout background corner-radius border overlay
                              image custom user-data aspect-ratio offset-x offset-y
                              on-hover hover-data floating float-x float-y z-index transition)
                        &body body)
  "Declare an element: open it, evaluate the options and BODY (which
declares its children), then close it (CLAY()).  Return the element's key.  The element is open while these options are
evaluated, so they may use HOVERED, PRESSED, CLICKED and HELD:
  (with-element (:id :ok :background (if (hovered) *light* *dark*)) ...)
  ID          a symbol ('sidebar or :sidebar), (IDI 'row i), (LOCAL-ID 'label),
              or NIL for an automatic id
  LAYOUT      a LAYOUT (defaults to a shared default)
  BACKGROUND  a COLOR: emits a :rectangle command
  ASPECT-RATIO  width / height (e.g. 16/9): the element keeps this shape.
              Size one axis (FIXED, GROW, PERCENT) and the other follows.
  OFFSET-X, OFFSET-Y  numbers: shift the children of a clipping element by
              this much this frame, on top of the layout's CHILD-OFFSET and
              any managed scroll position (Clay's clip.childOffset, but
              without building a new LAYOUT each frame).  For a header that
              follows another container's scroll, parallax, eased scrolling,
              overscroll.  Ignored when the layout doesn't clip, as in Clay.
  FLOATING    a FLOATING config (MAKE-FLOATING): take this element out of the
              layout and place it relative to its parent, another element or
              the window, drawn in z order (tooltips, menus, dialogs).
  FLOAT-X, FLOAT-Y  numbers added to the floating offset this frame (e.g.
              a tooltip at the mouse, a dragged window), and Z-INDEX, a
              fixnum replacing the config's (e.g. raise a clicked window),
              without making a new FLOATING config each frame.
  TRANSITION  a TRANSITION config (MAKE-TRANSITION): animate changes to this
              element's position, size, colors and border, and optionally
              its appearance and disappearance.  Give the element an explicit
              id: the animation is kept by id across frames.
  ON-HOVER    a function (or symbol) called as (fn ctx key hover-data) by
              SET-POINTER-STATE whenever the pointer is over this element
              (Clay_OnHover).  HOVER-DATA is passed through, so a shared,
              non-closure function needs no per-frame allocation.
  CORNER-RADIUS, BORDER, OVERLAY (a COLOR), IMAGE and CUSTOM (anything
  non-NIL, passed through to the renderer), USER-DATA (copied to every
  command this element emits)."
  `(progn
     ;; Opened before the configuration is evaluated, so HOVERED, CLICKED
     ;; etc. work in it: (with-element (:background (if (hovered) a b)) ...).
     (configure-element (open-element ,id)
                        ,layout ,background ,corner-radius ,border ,overlay ,image ,custom ,user-data
                        ,aspect-ratio ,offset-x ,offset-y ,on-hover ,hover-data
                        ,floating ,float-x ,float-y ,z-index ,transition)
     ,@body
     (close-element)))

(defun text (string text-config &key user-data)
  "Declare a text element under the open element and return its automatic
key (CLAY_TEXT).  STRING is not copied: render commands
point into it, so don't modify it until they have been drawn."
  (let ((ctx *ctx*))
    (multiple-value-bind (parent index) (parent-and-index ctx)
      (let ((e (acquire-element ctx (resolve-key nil (element-key parent) index))))
        (setf (element-text e) (if (simple-string-p string) string (coerce string 'simple-string))
              (element-text-config e) text-config
              (element-user-data e) user-data)
        (fit-text e)
        (push-child ctx e)
        (element-key e)))))

;;; ------------------------------------------------------------------
;;; Pass 2/5: top-down size distribution
;;;           (Clay__SizeContainersAlongAxis, clay.h:2281)
;;; ------------------------------------------------------------------
;;; The candidate children live in the first N slots of a scratch vector
;;; owned by the context.  Removing one swaps the last candidate into its
;;; place (Clay's RemoveSwapback): O(1), no allocation.  Order doesn't matter,
;;; because every candidate of the same size is treated the same way.

(declaim (inline sizing-max-of))
(defun sizing-max-of (c axis s)
  "C's maximum along AXIS: its sizing's max, capped by the aspect-ratio height
cap in the height pass."
  (if (eq axis :y) (min (sizing-max s) (element-height-cap c)) (sizing-max s)))

(defun shrink-children (v n axis to-distribute)
  "Overflow: repeatedly shave the LARGEST children down toward the
second-largest, never below their min size."
  (declare (simple-vector v) (fixnum n) (single-float to-distribute))
  (loop while (and (< to-distribute (- +epsilon+)) (plusp n))
        do (let ((largest 0.0) (second 0.0) (to-add to-distribute))
             (declare (single-float largest second to-add))
             (dotimes (i n)
               (let ((s (size (svref v i) axis)))
                 (unless (float= s largest)
                   (when (> s largest) (setf second largest largest s))
                   (when (< s largest) (setf second (max second s)
                                             to-add (- second largest))))))
             (setf to-add (max to-add (/ to-distribute n)))
             (let ((i 0))
               (loop while (< i n)
                     do (let* ((c (svref v i)) (old (size c axis)) (removed nil))
                          (when (float= old largest)
                            (let ((new (+ old to-add)))
                              (when (<= new (min-size c axis))
                                (setf new (min-size c axis) removed t)
                                (decf n)
                                (setf (svref v i) (svref v n)))
                              (setf (size c axis) new)
                              (decf to-distribute (- new old))))
                          (unless removed (incf i))))))))

(defun grow-children (v n axis to-distribute)
  "Spare space: repeatedly raise the SMALLEST GROW children toward the
second-smallest, never above their max size.  Tends to equalise siblings."
  (declare (simple-vector v) (fixnum n) (single-float to-distribute))
  (loop while (and (> to-distribute +epsilon+) (plusp n))
        do (let ((smallest +max-float+) (second +max-float+) (to-add to-distribute))
             (declare (single-float smallest second to-add))
             (dotimes (i n)
               (let ((s (size (svref v i) axis)))
                 (unless (float= s smallest)
                   (when (< s smallest) (setf second smallest smallest s))
                   (when (> s smallest) (setf second (min second s)
                                              to-add (- second smallest))))))
             (setf to-add (min to-add (/ to-distribute n)))
             (let ((i 0))
               (loop while (< i n)
                     do (let* ((c (svref v i)) (old (size c axis)) (removed nil)
                               (max (sizing-max-of c axis (element-sizing c axis))))
                          (when (float= old smallest)
                            (let ((new (+ old to-add)))
                              (when (>= new max)
                                (setf new max removed t)
                                (decf n)
                                (setf (svref v i) (svref v n)))
                              (setf (size c axis) new)
                              (decf to-distribute (- new old))))
                          (unless removed (incf i))))))))

(defun scratch-vector (ctx n)
  "The context's scratch vector, grown (rarely) to hold at least N items."
  (let ((v (context-scratch ctx)))
    (if (>= (length v) n)
        v
        (setf (context-scratch ctx) (make-array (max n (* 2 (length v))))))))

(defun size-children (parent axis)
  "Resolve PERCENT/GROW/shrinking for PARENT's children along AXIS, then
recurse.  Clay uses an explicit BFS queue; pre-order recursion visits parents
before children too, which is all the algorithm needs.  The scratch vector is
finished with before recursing, so one vector serves the whole tree."
  (let* ((l (element-layout parent))
         (parent-size (size parent axis))
         (pad (padding-sum l axis))
         (along (eq axis (layout-axis l)))
         (gap (layout-child-gap l))
         (v (scratch-vector *ctx* (element-child-count parent)))
         (n 0) (i 0)
         (inner 0.0) (pad-and-gaps pad) (grow-count 0))
    (declare (fixnum n i grow-count) (single-float parent-size pad gap inner pad-and-gaps))
    (do-children (c parent)
      (let ((s (element-sizing c axis)))
        (when (and (eq axis :x) (/= (element-aspect-ratio c) 0.0))
          (push-aspect-element *ctx* c))
        ;; An exiting element keeps its size and takes no space (clay.h:2360).
        (unless (element-exiting c)
          (when (and (not (member (sizing-type s) '(:percent :fixed)))
                     (or (null (element-text c))
                         (eq (text-config-wrap (element-text-config c)) :words)))
            (setf (svref v n) c)
            (incf n))
          (cond (along
                 (unless (eq (sizing-type s) :percent) (incf inner (size c axis)))
                 (when (eq (sizing-type s) :grow) (incf grow-count))
                 (when (plusp i) (incf inner gap) (incf pad-and-gaps gap)))
                (t (setf inner (max inner (size c axis)))))
          (incf i))))
    ;; PERCENT children: share of the parent minus padding and gaps.
    (do-children (c parent)
      (let ((s (element-sizing c axis)))
        (when (and (eq (sizing-type s) :percent) (not (element-exiting c)))
          (setf (size c axis) (* (- parent-size pad-and-gaps) (sizing-percent s)))
          (when along (incf inner (size c axis)))
          (update-aspect-ratio-box c))))
    (if along
        (let ((to-distribute (- parent-size pad inner)))
          (declare (single-float to-distribute))
          (cond ((and (minusp to-distribute) (not (clips-p l axis)))
                 (shrink-children v n axis to-distribute))
                ((and (plusp to-distribute) (plusp grow-count))
                 ;; Keep only GROW candidates, compacting in place.
                 (let ((m 0))
                   (declare (fixnum m))
                   (dotimes (j n)
                     (when (eq (sizing-type (element-sizing (svref v j) axis)) :grow)
                       (setf (svref v m) (svref v j))
                       (incf m)))
                   (grow-children v m axis to-distribute)))))
        ;; Cross axis: GROW fills the parent; everything is clamped to it.
        (let ((max-size (- parent-size pad)))
          (declare (single-float max-size))
          (when (clips-p l axis) (setf max-size (max max-size inner)))
          (dotimes (j n)
            (let* ((c (svref v j))
                   (s (element-sizing c axis)))
              (when (eq (sizing-type s) :grow)
                (setf (size c axis) (min max-size (sizing-max-of c axis s))))
              (setf (size c axis) (max (min-size c axis) (min (size c axis) max-size)))))))
    ;; Drop references so the scratch vector doesn't keep this frame's tree alive.
    (fill v nil :end n)
    (do-children (c parent)
      (unless (or (element-text c) (zerop (element-child-count c)))
        (size-children c axis)))))

;;; ------------------------------------------------------------------
;;; Pass 3: text wrapping (clay.h:2584-2636)
;;; ------------------------------------------------------------------

(defun push-line (ctx start length width)
  "Append one wrapped line to the context's buffer, doubling it when full."
  (let ((i (context-line-fill ctx)))
    (when (>= i (length (context-line-starts ctx)))
      (setf (context-line-starts ctx) (grown (context-line-starts ctx) i)
            (context-line-lengths ctx) (grown (context-line-lengths ctx) i)
            (context-line-widths ctx) (grown (context-line-widths ctx) i)))
    (setf (aref (context-line-starts ctx) i) start
          (aref (context-line-lengths ctx) i) length
          (aref (context-line-widths ctx) i) width
          (context-line-fill ctx) (1+ i))))

(defun wrap-text (e)
  (let* ((text (element-text e))
         (tc (element-text-config e))
         (m (element-measured e))               ; found once, in FIT-TEXT
         (cw (element-w e))
         (lh (if (plusp (text-config-line-height tc))
                 (float (text-config-line-height tc))
                 (element-preferred-h e)))
         (ls (float (text-config-letter-spacing tc)))
         (first-line (context-line-fill *ctx*)))
    (declare (single-float cw lh ls) (fixnum first-line))
    (flet ((emit (start len w) (push-line *ctx* start len w)))
      (if (and (not (measured-text-newlines-p m)) (<= (element-preferred-w e) cw))
          (emit 0 (length text) cw)                     ; fast path: fits on one line
          (let ((space-w (measured-text-space-width m))
                (words (measured-text-words m))
                (line-w 0.0) (line-len 0) (line-start 0) (i 0))
            (declare (single-float space-w line-w) (fixnum line-len line-start i))
            (loop while (< i (length words))
                  do (let ((w (svref words i)))
                       (cond
                         ;; A lone word wider than the box: emit it anyway (overflows)
                         ((and (zerop line-len) (> (+ line-w (word-width w)) cw))
                          (emit (word-start w) (word-length w) (word-width w))
                          (incf i)
                          (setf line-start (+ (word-start w) (word-length w))))
                         ;; Newline marker, or this word doesn't fit: close the line
                         ((or (zerop (word-length w)) (> (+ line-w (word-width w)) cw))
                          (let ((trailing-space
                                  (char= (char text (max (+ line-start line-len -1) 0)) #\Space)))
                            (emit line-start
                                  (- line-len (if trailing-space 1 0))
                                  (- line-w (if trailing-space space-w 0.0))))
                          (when (or (zerop line-len) (zerop (word-length w))) (incf i))
                          (setf line-w 0.0 line-len 0 line-start (word-start w)))
                         (t
                          (incf line-w (+ (word-width w) ls))
                          (incf line-len (word-length w))
                          (incf i)))))
            (when (plusp line-len) (emit line-start line-len (- line-w ls))))))
    (let ((count (- (context-line-fill *ctx*) first-line)))
      (setf (element-line-start e) first-line
            (element-line-count e) count
            (element-h e) (* lh count)))))

(defun map-text-elements (fn e)
  (if (element-text e)
      (funcall fn e)
      (do-children (c e) (map-text-elements fn c))))

;;; ------------------------------------------------------------------
;;; Pass 4: push new text heights back up the tree (clay.h:2645-2691)
;;; ------------------------------------------------------------------

(defun propagate-heights (e)
  (unless (or (element-text e) (zerop (element-child-count e)))
    (do-children (c e) (propagate-heights c))
    (let* ((l (element-layout e))
           (s (element-sizing e :y))
           (pad (padding-sum l :y)))
      (declare (single-float pad))
      ;; A PERCENT height is decided by the Y pass, so its content must not
      ;; feed into the parent's fit height (FIT-ELEMENT zeroes it for the same
      ;; reason).  Clay gets this result indirectly: it clamps to the union's
      ;; min/max, where min aliases the percent and max is still 0, giving 0.
      (when (eq (sizing-type s) :percent)
        (setf (element-h e) 0.0)
        (return-from propagate-heights))
      (if (eq (layout-direction l) :left-to-right)
          (do-children (c e)
            (unless (element-exiting c)
              (setf (element-h e)
                    (clamp (max (+ (element-h c) pad) (element-h e)) (sizing-min s) (sizing-max-of e :y s)))))
          (let ((sum 0.0) (n 0))
            (declare (single-float sum) (fixnum n))
            (do-children (c e) (unless (element-exiting c) (incf n) (incf sum (element-h c))))
            (setf (element-h e)
                  (clamp (+ pad sum (* (max 0 (1- n)) (layout-child-gap l)))
                         (sizing-min s) (sizing-max-of e :y s))))))))

;;; ------------------------------------------------------------------
;;; Pass 6: positions (clay.h:3095-3183)
;;; ------------------------------------------------------------------

(defun child-offset (e axis)
  "How far E's children are shifted: the layout's CHILD-OFFSET, plus the
element's :OFFSET-X/Y, plus the managed scroll position, for clipping
elements only."
  (let ((l (element-layout e)) (s (element-scroll e)))
    (if (or (layout-clip-x l) (layout-clip-y l))
        (if (eq axis :x)
            (+ (layout-child-offset-x l) (element-offset-x e) (if s (scroll-state-x s) 0.0))
            (+ (layout-child-offset-y l) (element-offset-y e) (if s (scroll-state-y s) 0.0)))
        0.0)))

(defun record-scroll-extent (e along content)
  "Store E's size and its content size (Clay's contentSize, clay.h:3134) in its
SCROLL-STATE, for clamping by UPDATE-SCROLL-CONTAINERS."
  (let* ((s (element-scroll e))
         (l (element-layout e))
         (across (other-axis along))
         (widest 0.0))
    (declare (single-float widest))
    (do-children (c e) (unless (element-exiting c) (setf widest (max widest (size c across)))))
    (let ((along-extent (+ content (padding-sum l along)))
          (across-extent (+ widest (padding-sum l across))))
      (setf (scroll-state-w s) (element-w e)
            (scroll-state-h s) (element-h e)
            (scroll-state-content-w s) (if (eq along :x) along-extent across-extent)
            (scroll-state-content-h s) (if (eq along :x) across-extent along-extent)))))

(defun position-element (e x y)
  ;; A transitioning element is drawn where its animation says (absolute
  ;; position), and its children follow (clay.h:2918).
  (let ((a (element-animation e)))
    (when (and a (animation-override a))
      (let ((m (animation-active a)) (cur (animation-current a)))
        (when (logtest m +tx-x+) (setf x (state-x cur)))
        (when (logtest m +tx-y+) (setf y (state-y cur))))))
  (setf (element-x e) x (element-y e) y (element-placed e) t)
  (when (element-text e) (return-from position-element))
  (let* ((l (element-layout e))
         (along (layout-axis l))
         (across (other-axis along))
         (gap (layout-child-gap l))
         (sx (child-offset e :x))
         (sy (child-offset e :y))
         (content (let ((sum 0.0) (n 0))
                    (declare (single-float sum) (fixnum n))
                    (do-children (c e) (unless (element-exiting c) (incf n) (incf sum (size c along))))
                    (+ sum (* (max 0 (1- n)) gap))))
         (extra (- (size e along) (padding-sum l along) content))
         (cursor (+ (padding-start l along)
                    (max 0.0 (ecase (alignment l along)
                               (:start 0.0) (:center (/ extra 2)) (:end extra))))))
    (declare (single-float gap sx sy content extra cursor))
    (when (element-scroll e) (record-scroll-extent e along content))
    (do-children (c e)
      (let* ((space (- (size e across) (padding-sum l across) (size c across)))
             (cross (+ (padding-start l across)
                       (ecase (alignment l across)
                         (:start 0.0) (:center (/ space 2)) (:end space)))))
        (if (eq along :x)
            (position-element c (+ x cursor sx) (+ y cross sy))
            (position-element c (+ x cross sx) (+ y cursor sy)))
        ;; An exiting element sits where it falls but doesn't push its siblings.
        (unless (element-exiting c)
          (incf cursor (+ (size c along) gap)))))))

;;; ------------------------------------------------------------------
;;; Pass 7: render commands + stored boxes (clay.h:2808-3093)
;;; ------------------------------------------------------------------

(defun add-command (ctx type e x y w h &optional (part 0))
  "The next pooled render command, reset and filled with the common fields."
  (let ((i (context-command-fill ctx)))
    (when (>= i (length (context-commands ctx)))
      (setf (context-commands ctx) (grown (context-commands ctx) i)))
    (let ((c (or (svref (context-commands ctx) i)
                 (setf (svref (context-commands ctx) i) (%make-render-command)))))
      (setf (context-command-fill ctx) (1+ i))
      (setf (render-command-type c) type (render-command-id c) (element-key e)
            (render-command-part c) part
            (render-command-x c) x (render-command-y c) y
            (render-command-w c) w (render-command-h c) h
            (render-command-color c) nil (render-command-corner-radius c) nil
            (render-command-border c) nil
            (render-command-clip-x c) nil (render-command-clip-y c) nil
            (render-command-text c) nil (render-command-text-start c) 0
            (render-command-text-length c) 0 (render-command-text-config c) nil
            (render-command-data c) nil (render-command-user-data c) (element-user-data e)
            (render-command-z-index c) (context-current-z ctx))
      c)))

(defun offscreen-p (ctx x y w h)
  "Clay__ElementIsOffscreen."
  (and (context-culling ctx)
       (or (> x (context-width ctx)) (> y (context-height ctx))
           (< (+ x w) 0) (< (+ y h) 0))))

(defun emit-text (ctx e)
  (let* ((tc (element-text-config e))
         (natural (element-preferred-h e))
         (lh (if (plusp (text-config-line-height tc)) (float (text-config-line-height tc)) natural))
         (y (/ (- lh natural) 2)))
    (dotimes (i (element-line-count e))
      (let* ((j (+ (element-line-start e) i))
             (len (aref (context-line-lengths ctx) j))
             (width (aref (context-line-widths ctx) j)))
        (unless (zerop len)
          (let* ((dx (- (element-w e) width))
                 (c (add-command ctx :text e
                                 (+ (element-x e) (ecase (text-config-align tc)
                                                    (:left 0.0) (:center (/ dx 2)) (:right dx)))
                                 (+ (element-y e) y) width lh i)))
            (setf (render-command-text c) (element-text e)
                  (render-command-text-start c) (aref (context-line-starts ctx) j)
                  (render-command-text-length c) len
                  (render-command-text-config c) tc
                  (render-command-color c) (text-config-color tc))))
        (incf y lh)
        ;; Stop once lines are below the window (clay.h:3006).
        (when (and (context-culling ctx) (> (+ (element-y e) y) (context-height ctx)))
          (return))))))

(defun emit-dividers (ctx e b)
  "BETWEEN-CHILDREN borders as :rectangle commands (clay.h:2852-2889)."
  (let* ((l (element-layout e))
         (half-gap (/ (layout-child-gap l) 2))
         (thickness (border-between-children b))
         (half (/ thickness 2))
         (sx (child-offset e :x)) (sy (child-offset e :y))
         (ox (- (layout-padding-left l) half-gap))
         (oy (- (layout-padding-top l) half-gap))
         (i 0))
    (do-children (c e)
     (unless (element-exiting c)               ; takes no space, so no divider either
      (when (plusp i)
        (let ((cmd (if (eq (layout-direction l) :left-to-right)
                       (add-command ctx :rectangle e (+ (element-x e) ox sx (- half)) (+ (element-y e) sy)
                                    thickness (element-h e) i)
                       (add-command ctx :rectangle e (+ (element-x e) sx) (+ (element-y e) oy sy (- half))
                                    (element-w e) thickness i))))
          (setf (render-command-color cmd) (border-color b))))
      (if (eq (layout-direction l) :left-to-right)
          (incf ox (+ (element-w c) (layout-child-gap l)))
          (incf oy (+ (element-h c) (layout-child-gap l))))
      (incf i)))))

(defun border-has-width-p (b)
  (and b (or (plusp (border-left b)) (plusp (border-right b)) (plusp (border-top b))
             (plusp (border-bottom b)) (plusp (border-between-children b)))))

(defun emit-commands (ctx e)
  "Emit E's commands in Clay's order and store its box in its record: on the
way down overlay-start, image, custom, scissor-start, rectangle; then the
children; on the way back up border, dividers, overlay-end, scissor-end."
  (when (eq (element-exiting e) :done)       ; exit transition finished this frame
    (return-from emit-commands))
  (multiple-value-bind (x y w h) (element-box e)
   (let* ((visible (not (offscreen-p ctx x y w h)))
         (rec (element-rec e)))
    (when rec                               ; NIL for the losing side of a duplicate id
      (setf (element-record-x rec) x (element-record-y rec) y
            (element-record-w rec) w (element-record-h rec) h))
    (cond
      ((element-text e)
       (when visible (emit-text ctx e)))
      (t
       (let* ((l (element-layout e))
              (clips (or (layout-clip-x l) (layout-clip-y l)))
              (overlay (element-overlay e))
              (bg (element-background e))
              (radius (element-corner-radius e)))
         (when visible
           (when (and overlay (plusp (color-a overlay)))
             (setf (render-command-color (add-command ctx :overlay-start e 0.0 0.0 0.0 0.0)) overlay))
           (when (element-image e)
             (let ((c (add-command ctx :image e x y w h)))
               (setf (render-command-data c) (element-image e)
                     (render-command-color c) bg (render-command-corner-radius c) radius)))
           (when (element-custom e)
             (let ((c (add-command ctx :custom e x y w h)))
               (setf (render-command-data c) (element-custom e)
                     (render-command-color c) bg (render-command-corner-radius c) radius)))
           (when clips
             (let ((c (add-command ctx :scissor-start e x y w h)))
               (setf (render-command-clip-x c) (layout-clip-x l)
                     (render-command-clip-y c) (layout-clip-y l))))
           ;; Deliberate difference from Clay (clay.h:3073), which also emits
           ;; this rectangle for image and custom elements, after them, so it
           ;; paints over the image or custom drawing.  Here BACKGROUND reaches
           ;; those commands as their COLOR (tint / background) instead.
           (when (and bg (plusp (color-a bg)) (not (element-image e)) (not (element-custom e)))
             (let ((c (add-command ctx :rectangle e x y w h)))
               (setf (render-command-color c) bg (render-command-corner-radius c) radius))))
         (do-children (c e) (emit-commands ctx c))
         (when visible
           (let ((b (element-border e)))
             (when (border-has-width-p b)
               (let ((c (add-command ctx :border e x y w h)))
                 (setf (render-command-border c) b
                       (render-command-color c) (border-color b)
                       (render-command-corner-radius c) radius))
               (when (and (plusp (border-between-children b)) (plusp (color-a (border-color b))))
                 (emit-dividers ctx e b))))
           (when (and overlay (plusp (color-a overlay)))
             (add-command ctx :overlay-end e 0.0 0.0 0.0 0.0))
           ;; After the dividers, so they are clipped too.
           (when clips
             (add-command ctx :scissor-end e 0.0 0.0 0.0 0.0)))))))))

;;; ------------------------------------------------------------------
;;; Driver (Clay_BeginLayout / Clay_EndLayout / Clay__CalculateFinalLayout)
;;; ------------------------------------------------------------------

;;; Floating elements (clay.h:2123-2160, 2291-2325, 2701-2800, 3184)

(defun element-box (e)
  "E's box as drawn and hit-tested: for a floating element, grown by its
EXPAND on every side (its children stay where its unexpanded box puts them)."
  (let ((f (element-floating e)))
    (if f
        (let ((ew (floating-expand-w f)) (eh (floating-expand-h f)))
          (values (- (element-x e) ew) (- (element-y e) eh)
                  (+ (element-w e) ew ew) (+ (element-h e) eh eh)))
        (values (element-x e) (element-y e) (element-w e) (element-h e)))))

(defun resolve-anchor (a)
  "The element whose box clips everything under clip anchor A."
  (cond ((null a) nil)
        ((clips-any-p (element-layout a)) a)
        (t (element-float-clip a))))          ; a floating element that doesn't clip

(defun effective-clip (e)
  "What clips E itself (Clay's clip element id for E)."
  (if (element-floating e) (element-float-clip e) (resolve-anchor (element-clip-anchor e))))

(defun child-clip (p)
  "What clips P's children."
  (cond ((clips-any-p (element-layout p)) p)
        ((element-floating p) (element-float-clip p))
        (t (resolve-anchor (element-clip-anchor p)))))

(defun resolve-floating (ctx)
  "Find each floating tree's attach target and clip element, now that every
element of the frame is declared.  Roots are in declaration order, so a
:PARENT target's tree is always resolved first."
  (let ((gen (context-generation ctx)))
    (loop for i from 1 below (context-roots-fill ctx) do
      (let* ((e (svref (context-roots ctx) i))
             (f (element-floating e))
             (target
               (ecase (floating-attach-to f)
                 (:parent (element-float-parent e))
                 (:root (svref (context-roots ctx) 0))
                 (:element
                  (let ((rec (find-record ctx (floating-parent-id f))))
                    (if (and rec (= (element-record-generation rec) gen))
                        (element-record-element rec)
                        (progn
                          (funcall (context-error-fn ctx) :floating-parent-not-found
                                   (format nil "A floating element is attached to ~s, which wasn't declared in this layout."
                                           (floating-parent-id f)))
                          nil)))))))
        (setf (element-float-target e) target
              (element-float-clip e)
              (if (eq (floating-clip-to f) :none)
                  nil
                  (ecase (floating-attach-to f)
                    (:parent (child-clip (element-float-parent e)))
                    (:element (and target (effective-clip target)))
                    (:root nil))))))))

(defun size-root (root axis)
  "Size a tree root along AXIS, then its subtree (Clay__SizeContainersAlongAxis,
clay.h:2291).  A floating root that GROWs takes its target's size; a PERCENT
one, that share of it."
  (let ((target (element-float-target root))
        (s (element-sizing root axis)))
    (when (and (element-floating root) target)
      (case (sizing-type s)
        (:grow (setf (size root axis) (size target axis)))
        (:percent (setf (size root axis) (* (size target axis) (sizing-percent s))))))
    (unless (eq (sizing-type s) :percent)
      (setf (size root axis) (clamp (size root axis) (sizing-min s) (sizing-max s))))
    (unless (or (element-text root) (zerop (element-child-count root)))
      (size-children root axis))))

(defun attach-fraction (point axis)
  "Where ATTACH-POINT lies along AXIS: 0, 1/2 or 1 of the size."
  (if (eq axis :x)
      (case point ((:left-top :left-center :left-bottom) 0.0)
                  ((:center-top :center-center :center-bottom) 0.5) (t 1.0))
      (case point ((:left-top :center-top :right-top) 0.0)
                  ((:left-center :center-center :right-center) 0.5) (t 1.0))))

(defun position-roots (ctx)
  "Place each tree, in declaration order: the window at 0,0, each floating
element by its attach points and offset relative to its target's box (this
frame's when already placed, otherwise last frame's, as Clay does)."
  (dotimes (i (context-roots-fill ctx))
    (let ((e (svref (context-roots ctx) i)))
      (if (zerop i)
          (position-element e 0.0 0.0)
          (let* ((f (element-floating e))
                 (target (element-float-target e))
                 (tx 0.0) (ty 0.0) (tw 0.0) (th 0.0))
            (declare (single-float tx ty tw th))
            (when target
              (if (element-placed target)
                  (multiple-value-setq (tx ty tw th) (element-box target))
                  (let ((rec (element-rec target)))
                    (when rec
                      (setf tx (element-record-x rec) ty (element-record-y rec)
                            tw (element-record-w rec) th (element-record-h rec))))))
            (position-element
             e
             (+ tx (* tw (attach-fraction (floating-parent-point f) :x))
                (- (* (element-w e) (attach-fraction (floating-element-point f) :x)))
                (floating-offset-x f) (element-float-x e))
             (+ ty (* th (attach-fraction (floating-parent-point f) :y))
                (- (* (element-h e) (attach-fraction (floating-element-point f) :y)))
                (floating-offset-y f) (element-float-y e))))))))

(defun sort-roots-by-z (ctx)
  "BY-Z := the roots in ascending z-index, ties in declaration order."
  (let ((n (context-roots-fill ctx)))
    (when (> n (length (context-by-z ctx)))
      (setf (context-by-z ctx) (grown (context-by-z ctx) n)))
    (let ((v (context-by-z ctx)))
      (replace v (context-roots ctx) :end2 n)
      ;; Insertion sort: stable, allocation-free, and there are few roots.
      (loop for i from 1 below n do
        (let ((e (svref v i)) (j (1- i)))
          (loop while (and (>= j 0) (> (element-z-index (svref v j)) (element-z-index e)))
                do (setf (svref v (1+ j)) (svref v j)) (decf j))
          (setf (svref v (1+ j)) e))))))

(defun emit-roots (ctx)
  "Render commands for every tree, in z order; a tree clipped to its attach
target's clip is wrapped in that element's scissor."
  (dotimes (i (context-roots-fill ctx))
    (let* ((root (svref (context-by-z ctx) i))
           (clip (element-float-clip root)))
      (setf (context-current-z ctx) (element-z-index root))
      (let ((scissor (and clip
                          (multiple-value-bind (x y w h) (element-box clip)
                            (unless (offscreen-p ctx x y w h)
                              (add-command ctx :scissor-start root x y w h -1)
                              t)))))
        (emit-commands ctx root)
        (when scissor
          (add-command ctx :scissor-end root 0.0 0.0 0.0 0.0 -1)))))
  (setf (context-current-z ctx) 0))

;;; Aspect ratio (clay.h:2639-2700)

(defun push-aspect-element (ctx e)
  (let ((i (context-aspect-fill ctx)))
    (when (>= i (length (context-aspect ctx)))
      (setf (context-aspect ctx) (grown (context-aspect ctx) i)))
    (setf (svref (context-aspect ctx) i) e
          (context-aspect-fill ctx) (1+ i))))

(defun aspect-heights (ctx)
  "Once widths are final: height = width / ratio, and the height pass may not
grow it beyond that (it may still shrink it)."
  (dotimes (i (context-aspect-fill ctx))
    (let ((e (svref (context-aspect ctx) i)))
      (setf (element-h e) (/ (element-w e) (element-aspect-ratio e))
            (element-height-cap e) (element-h e)))))

(defun aspect-widths (ctx)
  "After the height pass: width = ratio * height, so an element whose height
was shrunk keeps its shape."
  (dotimes (i (context-aspect-fill ctx))
    (let ((e (svref (context-aspect ctx) i)))
      (setf (element-w e) (* (element-aspect-ratio e) (element-h e)))))
  (fill (context-aspect ctx) nil :end (context-aspect-fill ctx)))

;;; ------------------------------------------------------------------
;;; Transitions: the engine (clay.h:2182-2213, 4374-4744, 4977)
;;; ------------------------------------------------------------------
;;; A frame with live animations runs the layout twice.  The first pass
;;; finds each element's TARGET state; STEP-ANIMATIONS then runs the
;;; handlers and installs each animating element's CURRENT state (sizes as
;;; FIXED overrides, colours and borders as private objects, positions as
;;; overrides read by POSITION-ELEMENT); the second pass lays out again with
;;; them, so siblings and parents follow an animating size.  When nothing is
;;; animating, the second pass is skipped (Clay runs it whenever any element
;;; has a transition).
;;;
;;; Exit transitions need the element after the user stops declaring it.
;;; At the end of every frame each element with an EXIT function has its
;;; subtree copied into its animation (reusing the copies, so no allocation
;;; in a steady state); when it disappears, that copy is put back into its
;;; old parent (or floated at its old position if the parent went too) and
;;; animated to the exit state, then dropped.

(defun push-animation (ctx a)
  (let ((i (context-animations-fill ctx)))
    (when (>= i (length (context-animations ctx)))
      (setf (context-animations ctx) (grown (context-animations ctx) i)))
    (setf (svref (context-animations ctx) i) a
          (context-animations-fill ctx) (1+ i))))

(defun remove-animation-at (ctx i)
  "Swap-remove the Ith animation."
  (let* ((v (context-animations ctx)) (last (1- (context-animations-fill ctx)))
         (a (svref v i)) (rec (find-record ctx (animation-key a))))
    (when (and rec (eq (element-record-animation rec) a))
      (setf (element-record-animation rec) nil))
    (setf (svref v i) (svref v last) (svref v last) nil
          (context-animations-fill ctx) last)))

(defun find-animation (ctx key)
  (let ((v (context-animations ctx)))
    (dotimes (i (context-animations-fill ctx) nil)
      (when (eql (animation-key (svref v i)) key) (return (svref v i))))))

(defun register-animation (ctx e parent config)
  "Clay__ConfigureOpenElement's transition part (clay.h:2182): find or make
E's animation and note where E sits this frame."
  (let ((rec (element-rec e)))
    (when (and rec parent)                    ; no animation for a duplicate id
      (let ((a (or (element-record-animation rec) (find-animation ctx (element-key e)))))
        (cond ((null a)
               (setf a (make-animation (element-key e)))
               (push-animation ctx a))
              (t
               ;; Declared again while playing its exit: stop exiting, don't
               ;; treat it as newly appeared (no enter animation), and animate
               ;; back from wherever it is.  (Clay goes idle here, which snaps
               ;; it back unless its position within the parent changed.)
               (when (eq (animation-phase a) :exiting)
                 (copy-state-into (animation-initial a) (animation-current a))
                 (setf (animation-phase a) :transitioning
                       (animation-active a) (transition-properties config)
                       (animation-elapsed a) 0.0
                       (element-record-appeared-this-frame-p rec) nil))
               (unless (eql (animation-parent-key a) (element-key parent))
                 (setf (animation-reparented a) t))))
        (setf (element-record-animation rec) a
              (element-animation e) a
              (animation-element a) e
              (animation-parent-key a) (element-key parent)
              (animation-sibling-index a)
              (- (context-child-fill ctx) (aref (context-marks ctx) (- (context-open-fill ctx) 2)))
              (animation-config a) config
              (animation-seen a) (context-generation ctx))))))

(defun declared-p (ctx key)
  "Was KEY declared in this frame's layout?  Returns its record if so."
  (let ((rec (find-record ctx key)))
    (and rec (= (element-record-generation rec) (context-generation ctx)) rec)))

;;; Exits (clay.h:4475-4600)

(defun ensure-snap-capacity (a n kids)
  (when (> n (length (animation-snap a)))
    (let ((new (make-array (max n (* 2 (length (animation-snap a)))) :initial-element nil)))
      (replace new (animation-snap a))
      (setf (animation-snap a) new
            (animation-kid-start a) (grown (animation-kid-start a) (length new))
            (animation-kid-count a) (grown (animation-kid-count a) (length new)))))
  (when (> kids (length (animation-kids a)))
    (setf (animation-kids a) (grown (animation-kids a) kids))))

(defun copy-element-into (dst src)
  "Copy every slot of element SRC into element DST."
  ;; One SETF per slot, generated from the names DEFINE-ELEMENT-STRUCT
  ;; recorded, so a slot added to ELEMENT is copied too.
  (macrolet ((copy-all ()
               `(setf ,@(loop for slot in *element-slots*
                              for acc = (intern (format nil "ELEMENT-~a" slot) :clay-layout)
                              append `((,acc dst) (,acc src))))))
    (copy-all)
    dst))

(defun snap-copy (a e)
  "Copy E and its subtree into A's snapshot; returns E's index."
  (let ((i (animation-snap-n a))
        (n (laid-out-child-count e)))
    (ensure-snap-capacity a (1+ i) (+ (animation-kids-fill a) n))
    (let ((copy (or (svref (animation-snap a) i)
                    (setf (svref (animation-snap a) i) (%make-element)))))
      (copy-element-into copy e)
      (setf (element-rec copy) nil (element-exiting copy) nil (element-placed copy) nil)
      (setf (animation-snap-n a) (1+ i)
            (aref (animation-kid-start a) i) (animation-kids-fill a)
            (aref (animation-kid-count a) i) n)
      (incf (animation-kids-fill a) n)
      (let ((k (aref (animation-kid-start a) i)))
        (declare (fixnum k))
        (do-children (c e)
          (unless (element-exiting c)            ; not someone else's exiting copy
            (let ((j (snap-copy a c)))
              (setf (aref (animation-kids a) k) j)
              (incf k))))))
    i))

(defun take-snapshot (a)
  (setf (animation-snap-n a) 0 (animation-kids-fill a) 0)
  (snap-copy a (animation-element a)))

(defun snapshot-animations (ctx)
  "Keep a copy of every exit-capable element declared this frame (Clay__CloneElementsWithExitTransition)."
  (let ((gen (context-generation ctx)) (v (context-animations ctx)))
    (dotimes (i (context-animations-fill ctx))
      (let ((a (svref v i)))
        (when (and (transition-exit (animation-config a))
                   (= (animation-seen a) gen)
                   (not (eq (animation-phase a) :exiting)))
          (take-snapshot a))))))

(defun mark-nested-doomed (ctx a)
  "Animations of elements inside A's exiting copy that aren't declared any
more are dropped: the subtree exits as one (clay.h:4528)."
  (loop for i from 1 below (animation-snap-n a)
        do (let* ((c (svref (animation-snap a) i)) (inner (element-animation c)))
             (when (and inner (not (eq inner a)) (not (declared-p ctx (element-key c))))
               (setf (animation-doomed inner) t)))))

(defun push-final-child (ctx e)
  "Append E to the shared children array (where closed elements' child lists
live; CHILD-BUF is only the scratch stack used while elements are open)."
  (let ((i (context-children-fill ctx)))
    (when (>= i (length (context-children ctx)))
      (setf (context-children ctx) (grown (context-children ctx) i)))
    (setf (svref (context-children ctx) i) e
          (context-children-fill ctx) (1+ i))))

(defun relink-snapshot (ctx a)
  "Rebuild the child lists of A's exiting copy in this frame's child buffer,
leaving out elements now declared elsewhere (moved, not gone)."
  (let ((snap (animation-snap a)))
    (dotimes (i (animation-snap-n a))
      (let ((e (svref snap i)) (count 0))
        (declare (fixnum count))
        (setf (element-placed e) nil
              (element-height-cap e) +max-float+
              (element-child-start e) (context-children-fill ctx))
        (when (and (plusp i) (element-animation e))
          (setf (element-animation e) nil))     ; nested animations exit with the root
        (loop for k from (aref (animation-kid-start a) i)
                below (+ (aref (animation-kid-start a) i) (aref (animation-kid-count a) i))
              do (let ((c (svref snap (aref (animation-kids a) k))))
                   (unless (declared-p ctx (element-key c))
                     (push-final-child ctx c)
                     (incf count))))
        (setf (element-child-count e) count)))))

(defun splice-child (ctx parent child order index)
  "Give PARENT a new child list with CHILD inserted per ORDER."
  (let ((start (context-children-fill ctx))
        (old-start (element-child-start parent))
        (old-count (element-child-count parent)))
    (when (eq order :underneath) (push-final-child ctx child))
    (dotimes (j old-count)
      (when (and (eq order :natural) (= j index)) (push-final-child ctx child))
      ;; Re-read the array each time: PUSH-FINAL-CHILD may have grown it.
      (push-final-child ctx (svref (context-children ctx) (+ old-start j))))
    (when (or (eq order :above) (and (eq order :natural) (>= index old-count)))
      (push-final-child ctx child))
    (setf (element-child-start parent) start
          (element-child-count parent) (1+ old-count))))

(defun continue-exit (ctx a)
  "Start (first frame) or continue A's exit: put its copy back in the tree."
  (let* ((cfg (animation-config a))
         (root (svref (animation-snap a) 0))
         (prec (declared-p ctx (animation-parent-key a)))
         (parent (and prec (element-record-element prec))))
    (unless (eq (animation-phase a) :exiting)
      ;; First frame gone (clay.h:4489): fix its size, animate from where it is.
      (let ((mask (transition-properties cfg)))
        (setf (animation-phase a) :exiting
              (animation-active a) mask
              (animation-elapsed a) 0.0
              (animation-element a) root)
        (copy-state-into (animation-initial a) (animation-current a))
        (copy-state-into (animation-scratch a) (animation-target a))
        (copy-state-into (animation-target a)
                         (funcall (transition-exit cfg) (animation-scratch a) mask))
        (setf (element-sizing-w root) (fixed-sizing (or (animation-sizing-w a)
                                                        (setf (animation-sizing-w a) (fixed 0)))
                                                    (element-w root))
              (element-sizing-h root) (fixed-sizing (or (animation-sizing-h a)
                                                        (setf (animation-sizing-h a) (fixed 0)))
                                                    (element-h root)))))
    (relink-snapshot ctx a)
    (setf (element-exiting root) t
          (element-animation root) a)
    (if (and parent (null (element-floating root)))
        (splice-child ctx parent root (transition-exit-order cfg) (animation-sibling-index a))
        (progn
          ;; Parent gone too (or it was floating): float it where it was.
          (unless (element-floating root)
            (setf (element-floating root)
                  (or (animation-exit-floating a)
                      (setf (animation-exit-floating a)
                            (make-floating :attach-to :root :offset-x (element-x root)
                                           :offset-y (element-y root)
                                           :pointer-capture :passthrough)))
                  (element-float-x root) 0.0 (element-float-y root) 0.0))
          (setf (element-float-parent root) (or parent (svref (context-pool ctx) 0)))
          (push-root ctx root)))))

(defun fixed-sizing (s value)
  "Turn private sizing S into FIXED VALUE (in place) and return it."
  (setf (sizing-type s) :fixed (sizing-min s) value (sizing-max s) value (sizing-percent s) 0.0)
  s)

(defun prepare-animations (ctx)
  "Before the layout passes (clay.h:4459-4600): forget animations of elements
gone without an exit (or declared without :TRANSITION), and put exiting
elements back into the tree."
  (let ((v (context-animations ctx)) (gen (context-generation ctx)) (i 0))
    (declare (fixnum i))
    ;; 1. Classify.
    (loop while (< i (context-animations-fill ctx))
          do (let* ((a (svref v i)) (present (declared-p ctx (animation-key a))))
               (setf (animation-override a) nil (animation-gone a) nil (animation-doomed a) nil)
               (cond ((and present (/= (animation-seen a) gen)) (remove-animation-at ctx i))
                     (present (incf i))
                     ((or (null (transition-exit (animation-config a)))
                          (zerop (animation-snap-n a))
                          (not (or (eq (transition-exit-trigger (animation-config a)) :trigger-when-parent-exits)
                                   (declared-p ctx (animation-parent-key a)))))
                      (remove-animation-at ctx i))
                     (t (setf (animation-gone a) t) (incf i)))))
    ;; 2. Exiting subtrees take their nested animations with them.
    (dotimes (j (context-animations-fill ctx))
      (when (animation-gone (svref v j)) (mark-nested-doomed ctx (svref v j))))
    (setf i 0)
    (loop while (< i (context-animations-fill ctx))
          do (if (animation-doomed (svref v i)) (remove-animation-at ctx i) (incf i)))
    ;; 3. Exits.
    (dotimes (j (context-animations-fill ctx))
      (when (animation-gone (svref v j)) (continue-exit ctx (svref v j))))))

;;; Each frame's step (clay.h:4616-4744)

(defun read-color-into (s which c)
  (let ((r (if c (color-r c) 0.0)) (g (if c (color-g c) 0.0))
        (b (if c (color-b c) 0.0)) (al (if c (color-a c) 0.0)))
    (ecase which
      (:bg (setf (state-bg-r s) r (state-bg-g s) g (state-bg-b s) b (state-bg-a s) al))
      (:overlay (setf (state-overlay-r s) r (state-overlay-g s) g (state-overlay-b s) b (state-overlay-a s) al))
      (:border (setf (state-border-r s) r (state-border-g s) g (state-border-b s) b (state-border-a s) al)))))

(defun read-target (a e)
  "E's laid-out box and configured colours, into A's TARGET."
  (let ((s (animation-target a)) (b (element-border e)))
    (setf (state-x s) (element-x e) (state-y s) (element-y e)
          (state-width s) (element-w e) (state-height s) (element-h e))
    (read-color-into s :bg (element-background e))
    (read-color-into s :overlay (element-overlay e))
    (read-color-into s :border (and b (border-color b)))
    (setf (state-border-left s) (if b (border-left b) 0.0)
          (state-border-right s) (if b (border-right b) 0.0)
          (state-border-top s) (if b (border-top b) 0.0)
          (state-border-bottom s) (if b (border-bottom b) 0.0)
          (state-border-between s) (if b (border-between-children b) 0.0))))

(defun color-changed-p (o n which)
  (ecase which
    (:bg (not (and (= (state-bg-r o) (state-bg-r n)) (= (state-bg-g o) (state-bg-g n))
                   (= (state-bg-b o) (state-bg-b n)) (= (state-bg-a o) (state-bg-a n)))))
    (:overlay (not (and (= (state-overlay-r o) (state-overlay-r n)) (= (state-overlay-g o) (state-overlay-g n))
                        (= (state-overlay-b o) (state-overlay-b n)) (= (state-overlay-a o) (state-overlay-a n)))))
    (:border (not (and (= (state-border-r o) (state-border-r n)) (= (state-border-g o) (state-border-g n))
                       (= (state-border-b o) (state-border-b n)) (= (state-border-a o) (state-border-a n)))))
    (:border-width (not (and (= (state-border-left o) (state-border-left n))
                             (= (state-border-right o) (state-border-right n))
                             (= (state-border-top o) (state-border-top n))
                             (= (state-border-bottom o) (state-border-bottom n))
                             (= (state-border-between o) (state-border-between n)))))))

(defun private-color (a slot r g b al)
  "A's private colour for SLOT (:background / :overlay), set to R G B AL."
  (let ((c (ecase slot
             (:background (or (animation-background a) (setf (animation-background a) (rgba 0 0 0 0))))
             (:overlay (or (animation-overlay a) (setf (animation-overlay a) (rgba 0 0 0 0)))))))
    (setf (color-r c) r (color-g c) g (color-b c) b (color-a c) al)
    c))

(defun apply-animation (a)
  "Install A's CURRENT state on its element for the second pass
(Clay_ApplyTransitionedPropertiesToElement, clay.h:4410)."
  (let ((e (animation-element a)) (m (animation-active a)) (cur (animation-current a)))
    (setf (animation-override a) t)
    (when (logtest m +tx-width+)
      (setf (element-sizing-w e)
            (fixed-sizing (or (animation-sizing-w a) (setf (animation-sizing-w a) (fixed 0)))
                          (max 0.0 (state-width cur)))))
    (when (logtest m +tx-height+)
      (setf (element-sizing-h e)
            (fixed-sizing (or (animation-sizing-h a) (setf (animation-sizing-h a) (fixed 0)))
                          (max 0.0 (state-height cur)))))
    (when (logtest m +tx-background+)
      (setf (element-background e)
            (private-color a :background (state-bg-r cur) (state-bg-g cur) (state-bg-b cur) (state-bg-a cur))))
    (when (logtest m +tx-overlay+)
      (setf (element-overlay e)
            (private-color a :overlay (state-overlay-r cur) (state-overlay-g cur)
                           (state-overlay-b cur) (state-overlay-a cur))))
    (when (logtest m (logior +tx-border-color+ +tx-border-width+))
      (let* ((configured (element-border e))
             (b (or (animation-border a) (setf (animation-border a) (make-border :color (rgba 0 0 0 0)))))
             (c (border-color b)))
        (unless (eq configured b)
          ;; Start from the configured border, then animate what's asked.
          (setf (color-r c) (if configured (color-r (border-color configured)) 0.0)
                (color-g c) (if configured (color-g (border-color configured)) 0.0)
                (color-b c) (if configured (color-b (border-color configured)) 0.0)
                (color-a c) (if configured (color-a (border-color configured)) 0.0)
                (border-left b) (if configured (border-left configured) 0.0)
                (border-right b) (if configured (border-right configured) 0.0)
                (border-top b) (if configured (border-top configured) 0.0)
                (border-bottom b) (if configured (border-bottom configured) 0.0)
                (border-between-children b) (if configured (border-between-children configured) 0.0)))
        (when (logtest m +tx-border-color+)
          (setf (color-r c) (state-border-r cur) (color-g c) (state-border-g cur)
                (color-b c) (state-border-b cur) (color-a c) (state-border-a cur)))
        (when (logtest m +tx-border-width+)
          (setf (border-left b) (state-border-left cur) (border-right b) (state-border-right cur)
                (border-top b) (state-border-top cur) (border-bottom b) (state-border-bottom cur)
                (border-between-children b) (state-border-between cur)))
        (setf (element-border e) b)))))

(defun step-animations (ctx)
  "Advance every animation by this frame's DT.  Returns true if any element
needs the second layout pass."
  (let ((v (context-animations ctx)) (dt (context-dt ctx))
        (resized (context-root-resized ctx)) (again nil))
    (loop for i from (1- (context-animations-fill ctx)) downto 0
          do (let* ((a (svref v i)) (cfg (animation-config a)) (e (animation-element a))
                    (exiting (eq (animation-phase a) :exiting))
                    (old (animation-scratch a)))
               (unless exiting
                 (copy-state-into old (animation-target a))   ; last frame's target
                 (read-target a e))
               (cond
                 ;; Newly declared (clay.h:4633).
                 ((and (not exiting) (element-record-appeared-this-frame-p (element-rec e)))
                  (let* ((prec (declared-p ctx (animation-parent-key a)))
                         (parent-new (and prec (element-record-appeared-this-frame-p prec)))
                         (pe (and prec (element-record-element prec))))
                    (when pe
                      (setf (animation-old-rel-x a) (- (element-x e) (element-x pe) (child-offset pe :x))
                            (animation-old-rel-y a) (- (element-y e) (element-y pe) (child-offset pe :y))))
                    (cond ((and (transition-enter cfg)
                                (not (and parent-new (eq (transition-enter-trigger cfg) :skip-on-first-parent-frame))))
                           (let ((mask (transition-properties cfg)))
                             (copy-state-into (animation-scratch a) (animation-target a))
                             (copy-state-into (animation-initial a)
                                              (funcall (transition-enter cfg) (animation-scratch a) mask))
                             (copy-state-into (animation-current a) (animation-initial a))
                             (setf (animation-phase a) :entering (animation-active a) mask
                                   (animation-elapsed a) 0.0)
                             (apply-animation a)
                             (setf again t)))
                          (t
                           (copy-state-into (animation-initial a) (animation-target a))
                           (copy-state-into (animation-current a) (animation-target a))
                           (setf (animation-phase a) :idle (animation-active a) 0)))))
                 (t
                  ;; What changed since last frame (clay.h:4648).
                  (unless exiting
                    (let* ((prec (declared-p ctx (animation-parent-key a)))
                           (pe (and prec (element-record-element prec)))
                           (new (animation-target a))
                           (rel-x (if pe (- (element-x e) (element-x pe) (child-offset pe :x)) 0.0))
                           (rel-y (if pe (- (element-y e) (element-y pe) (child-offset pe :y)) 0.0))
                           (props (transition-properties cfg))
                           (moved-within (animation-reparented a))
                           (start 0))
                      (declare (fixnum props start))
                      (when (and (logtest props +tx-x+) (not resized) (not (float= (state-x old) (state-x new)))
                                 (or moved-within (not (float= (animation-old-rel-x a) rel-x))))
                        (setf start (logior start +tx-x+)))
                      (when (and (logtest props +tx-y+) (not resized) (not (float= (state-y old) (state-y new)))
                                 (or moved-within (not (float= (animation-old-rel-y a) rel-y))))
                        (setf start (logior start +tx-y+)))
                      (when (and (logtest props +tx-width+) (not resized)
                                 (not (float= (state-width old) (state-width new))))
                        (setf start (logior start +tx-width+)))
                      (when (and (logtest props +tx-height+) (not resized)
                                 (not (float= (state-height old) (state-height new))))
                        (setf start (logior start +tx-height+)))
                      (when (and (logtest props +tx-background+) (color-changed-p old new :bg))
                        (setf start (logior start +tx-background+)))
                      (when (and (logtest props +tx-overlay+) (color-changed-p old new :overlay))
                        (setf start (logior start +tx-overlay+)))
                      (when (and (logtest props +tx-border-color+) (color-changed-p old new :border))
                        (setf start (logior start +tx-border-color+)))
                      (when (and (logtest props +tx-border-width+) (color-changed-p old new :border-width))
                        (setf start (logior start +tx-border-width+)))
                      (setf (animation-old-rel-x a) rel-x (animation-old-rel-y a) rel-y)
                      (when (plusp start)
                        (setf (animation-elapsed a) 0.0 (animation-phase a) :transitioning
                              (animation-active a) (logior (animation-active a) start))
                        (copy-state-into (animation-initial a) (animation-current a)))))
                  (cond
                    ((eq (animation-phase a) :idle)
                     (copy-state-into (animation-initial a) (animation-target a))
                     (copy-state-into (animation-current a) (animation-target a))
                     (setf (animation-active a) 0))
                    (t
                     (let ((done (funcall (transition-handler cfg) a)))
                       (apply-animation a)
                       (setf again t)
                       (incf (animation-elapsed a) dt)
                       (when done
                         (case (animation-phase a)
                           ((:entering :transitioning)
                            (setf (animation-phase a) :idle (animation-elapsed a) 0.0
                                  (animation-reparented a) nil (animation-active a) 0))
                           (:exiting
                            (setf (element-exiting e) :done)
                            (remove-animation-at ctx i)))))))))))
    again))

(defun refit (ctx)
  "Redo fit sizing bottom-up (children were pooled after their parents), now
with the animated sizes, so parents that fit their content follow them."
  (let ((pool (context-pool ctx)))
    (loop for i from (1- (context-pool-fill ctx)) downto 0
          do (let ((e (svref pool i)))
               (setf (element-height-cap e) +max-float+)
               (if (element-text e) (fit-text e) (fit-element e))))))

;;; Handlers

(declaim (inline lerp))
(defun lerp (from to amount) (+ from (* (- to from) amount)))

(defun interpolate-animation (a amount)
  "Set A's CURRENT state AMOUNT of the way (0 to 1) from INITIAL to TARGET,
for the properties animating now.  The building block for handlers:
  (lambda (a) (let ((r (min 1.0 (/ (animation-elapsed a) (animation-duration a)))))
                (interpolate-animation a (my-curve r))
                (>= r 1.0)))"
  (let ((m (animation-active a))
        (i (animation-initial a)) (c (animation-current a)) (g (animation-target a))
        (k (float amount 1.0)))
    (declare (single-float k))
    (macrolet ((lerp-slots (&rest accessors)
                 `(progn ,@(loop for acc in accessors collect `(setf (,acc c) (lerp (,acc i) (,acc g) k)))))
               ;; A fully transparent end takes its colour from the other end,
               ;; so fading in from (or out to) no colour changes only the
               ;; alpha instead of passing through grey (what premultiplied
               ;; interpolation, as in CSS, gives).  Clay lerps each channel.
               (lerp-color (r g b al)
                 `(let ((from-clear (zerop (,al i))) (to-clear (zerop (,al g))))
                    ,@(loop for acc in (list r g b)
                            collect `(setf (,acc c) (lerp (if from-clear (,acc g) (,acc i))
                                                          (if to-clear (,acc i) (,acc g)) k)))
                    (setf (,al c) (lerp (,al i) (,al g) k)))))
      (when (logtest m +tx-x+) (lerp-slots state-x))
      (when (logtest m +tx-y+) (lerp-slots state-y))
      (when (logtest m +tx-width+) (lerp-slots state-width))
      (when (logtest m +tx-height+) (lerp-slots state-height))
      (when (logtest m +tx-background+) (lerp-color state-bg-r state-bg-g state-bg-b state-bg-a))
      (when (logtest m +tx-overlay+) (lerp-color state-overlay-r state-overlay-g state-overlay-b state-overlay-a))
      (when (logtest m +tx-border-color+) (lerp-color state-border-r state-border-g state-border-b state-border-a))
      (when (logtest m +tx-border-width+)
        (lerp-slots state-border-left state-border-right state-border-top state-border-bottom
                    state-border-between))))
  a)

(defun ease-out (a)
  "Move A's current state along a cubic ease-out curve over the
transition's duration, and return true when it is finished.  The default
handler (Clay_EaseOut)."
  (let* ((d (animation-duration a))
         (ratio (if (plusp d) (min 1.0 (/ (animation-elapsed a) d)) 1.0))
         (inverse (- 1.0 ratio)))
    (interpolate-animation a (- 1.0 (* inverse inverse inverse)))
    (>= ratio 1.0)))

(defun begin-layout (ctx width height &optional dt)
  "Clay_BeginLayout: rewind the per-frame pools and open the root container.
DT is the time since the last layout in seconds (measured if NIL)."
  (let ((width (float width)) (height (float height))
        (now (get-internal-real-time)))
    (setf (context-dt ctx)
          (float (cond (dt dt)
                       ((zerop (context-last-time ctx)) 0.0)
                       ;; Measured: capped, so a long pause doesn't skip animations.
                       (t (min 0.1 (/ (- now (context-last-time ctx)) internal-time-units-per-second))))
                 1.0)
          (context-last-time ctx) now
          ;; Clay's rootResizedLastFrame: no position/size transitions then.
          (context-root-resized ctx) (and (plusp (context-generation ctx))
                                          (or (/= width (context-width ctx))
                                              (/= height (context-height ctx)))))
    ;; Clear anything a previous frame abandoned through a non-local exit.
    (fill (context-open ctx) nil :end (context-open-fill ctx))
    (fill (context-child-buf ctx) nil :end (context-child-fill ctx))
    (fill (context-scrolls ctx) nil :end (context-scrolls-fill ctx))
    (setf (context-scrolls-fill ctx) 0)
    (fill (context-roots ctx) nil :end (context-roots-fill ctx))
    (fill (context-by-z ctx) nil :end (min (length (context-by-z ctx)) (context-roots-fill ctx)))
    (setf (context-roots-fill ctx) 0)
    (setf (context-open-fill ctx) 0
          (context-child-fill ctx) 0
          (context-pool-fill ctx) 0
          (context-children-fill ctx) 0
          (context-command-fill ctx) 0
          (context-line-fill ctx) 0
          (context-aspect-fill ctx) 0)
    (incf (context-generation ctx))
    (unless (and (context-window-layout ctx)
                 (= width (context-width ctx))
                 (= height (context-height ctx)))
      (setf (context-window-layout ctx) (make-layout :width (fixed width) :height (fixed height))))
    (setf (context-width ctx) width
          (context-height ctx) height)
    (push-root ctx (configure-element (open-element :clay-root-container nil) (context-window-layout ctx)
                                      nil nil nil nil nil nil nil nil nil nil nil nil
                                      nil nil nil nil nil))))

(defun layout-pass (ctx)
  "Passes 2-6 over every tree, in declaration order, so a floating tree sees
its :PARENT target's final size (the main tree comes first)."
  (let ((n (context-roots-fill ctx)) (roots (context-roots ctx)))
    (setf (context-line-fill ctx) 0 (context-aspect-fill ctx) 0)
    (dotimes (i n) (size-root (svref roots i) :x))                    ; 2. widths
    (dotimes (i n) (map-text-elements #'wrap-text (svref roots i)))   ; 3. wrap text
    (aspect-heights ctx)                       ;    height = width / ratio, and cap it
    (dotimes (i n) (propagate-heights (svref roots i)))               ; 4. heights flow up
    (dotimes (i n) (size-root (svref roots i) :y))                    ; 5. heights
    (aspect-widths ctx)                        ;    width = ratio * final height
    (position-roots ctx)))                     ; 6. positions

(defun end-layout (ctx)
  "Clay_EndLayout: close the root and run the remaining passes.  Returns
(values commands count): the context's render-command vector, of which the
first COUNT entries are this frame's commands."
  (close-element)
  (unless (zerop (context-open-fill ctx))
    (funcall (context-error-fn ctx) :unbalanced-open-close
             "Elements were still open when the layout ended."))
  (let ((animating (plusp (context-animations-fill ctx))))
    (when animating (prepare-animations ctx))  ;    exits rejoin the tree
    (resolve-floating ctx)                     ;    floating targets + clips
    (layout-pass ctx)                          ; 2-6. sizes and positions
    (when (and animating (step-animations ctx))
      (refit ctx)                              ;    again, with animated values
      (layout-pass ctx))
    (sort-roots-by-z ctx)
    (emit-roots ctx)                           ; 7. render commands, z order
    (when animating (snapshot-animations ctx)));  copies for exit transitions
  (prune-records ctx)                          ;    forget ids not seen this frame
  (evict-stale-text ctx)
  (values (context-commands ctx) (context-command-fill ctx)))

(defmacro with-layout ((ctx width height &key dt) &body body)
  "Lay out the elements BODY declares inside a WIDTH by HEIGHT window and
return the render commands as two values, a vector and a count: draw (SVREF COMMANDS 0) .. (SVREF COMMANDS (1- COUNT))
in order, or use DO-RENDER-COMMANDS.  CTX persists across frames (it owns the
text cache, element records and pools).  Fit sizing runs as elements close;
the rest runs when BODY finishes.  DT is the time since the last frame in
seconds, which drives transitions; if omitted it is measured."
  `(let ((*ctx* ,ctx))
     (begin-layout *ctx* ,width ,height ,dt)
     ,@body
     (end-layout *ctx*)))

(defmacro do-render-commands ((var ctx) &body body)
  "Run BODY for each render command of CTX's most recent layout, in drawing order."
  (let ((c (gensym)) (i (gensym)))
    `(let ((,c ,ctx))
       (dotimes (,i (context-command-fill ,c))
         (let ((,var (svref (context-commands ,c) ,i))) ,@body)))))

;;; ------------------------------------------------------------------
;;; Pointer + managed scrolling (Clay_SetPointerState, clay.h:4084;
;;; Clay_UpdateScrollContainers, clay.h:4241)
;;; ------------------------------------------------------------------
;;; Call both between frames, before WITH-LAYOUT, like Clay:
;;;
;;;   (set-pointer-state ctx mouse-x mouse-y left-button-down-p)
;;;   (update-scroll-containers ctx wheel-x wheel-y :dt seconds-since-last-frame)
;;;   (with-layout (ctx w h) ...)
;;;
;;; They work on the previous layout, whose pooled elements are still intact
;;; until the next WITH-LAYOUT rewinds the pool.

(defun point-in-box-p (px py x y w h)
  "Clay__PointIsInsideRect (edges included)."
  (declare (single-float px py x y w h))
  (and (<= x px (+ x w)) (<= y py (+ y h))))

(defun push-pointer-over (ctx e)
  (let ((i (context-pointer-over-fill ctx)))
    (when (>= i (length (context-pointer-over ctx)))
      (setf (context-pointer-over ctx) (grown (context-pointer-over ctx) i)
            (context-pointer-over-elements ctx) (grown (context-pointer-over-elements ctx) i)))
    (setf (svref (context-pointer-over ctx) i) (element-key e)
          (svref (context-pointer-over-elements ctx) i) e
          (context-pointer-over-fill ctx) (1+ i))))

(defun push-pending-key (b key)
  (let ((i (pointer-button-pending-fill b)))
    (when (>= i (length (pointer-button-pending-keys b)))
      (setf (pointer-button-pending-keys b) (grown (pointer-button-pending-keys b) i)))
    (setf (svref (pointer-button-pending-keys b) i) key
          (pointer-button-pending-fill b) (1+ i))))

(defun hit-test (ctx e px py cx0 cy0 cx1 cy1 &optional target)
  "List every element of E's subtree under (PX, PY) that isn't clipped away,
parents before children: into the context's pointer-over list, or into the
pending press keys of the POINTER-BUTTON TARGET.  (CX0 CY0)-(CX1 CY1) is the
visible area left by the clipping ancestors."
  (declare (single-float px py cx0 cy0 cx1 cy1))
  ;; No pointer events for an element (and its subtree) playing its exit, or,
  ;; unless its transition allows it, entering or moving (clay.h:4110).
  (when (or (element-exiting e)
            (let ((a (element-animation e))) (and a (animation-blocks-pointer-p a))))
    (return-from hit-test))
  (multiple-value-bind (x y w h) (element-box e)
    (when (and (element-rec e) (point-in-box-p px py x y w h))
      (if target
          (push-pending-key target (element-key e))
          (push-pointer-over ctx e)))
    (unless (element-text e)
      (let ((l (element-layout e)))
        ;; Clipping narrows what the children can be hit through.
        (when (layout-clip-x l) (setf cx0 (max cx0 x) cx1 (min cx1 (+ x w))))
        (when (layout-clip-y l) (setf cy0 (max cy0 y) cy1 (min cy1 (+ y h))))
        ;; Clay walks every subtree; skipping one whose visible area misses
        ;; the pointer gives the same answer.
        (when (and (<= cx0 px cx1) (<= cy0 py cy1))
          (do-children (c e) (hit-test ctx c px py cx0 cy0 cx1 cy1 target)))))))

(defun hit-roots (ctx px py target)
  "Hit-test every tree, topmost z first (Clay_SetPointerState, clay.h:4092).
A floating tree with :CAPTURE that is hit hides the trees below it.  With
TARGET NIL the result goes to the pointer-over list, reordered bottom tree
first, so its last entry is the topmost, innermost element; otherwise into
TARGET's pending press keys."
  (declare (single-float px py))
  (let* ((n (context-roots-fill ctx))
         (segs (context-segments ctx))
         (nseg 0))
    (declare (fixnum nseg))
    (when (> (1+ n) (length segs))
      (setf segs (setf (context-segments ctx) (grown segs (1+ n)))))
    (loop for k from (1- n) downto 0 do
      (let* ((root (svref (context-by-z ctx) k))
             (clip (element-float-clip root))
             (before (if target (pointer-button-pending-fill target) (context-pointer-over-fill ctx))))
        (setf (aref segs nseg) before)
        (incf nseg)
        (if clip
            (multiple-value-bind (x y w h) (element-box clip)
              (hit-test ctx root px py x y (+ x w) (+ y h) target))
            (hit-test ctx root px py (- +max-float+) (- +max-float+) +max-float+ +max-float+ target))
        (let ((after (if target (pointer-button-pending-fill target) (context-pointer-over-fill ctx)))
              (f (element-floating root)))
          (when (and f (> after before) (eq (floating-pointer-capture f) :capture))
            (return)))))
    (when (and (null target) (> nseg 1))
      ;; Segments were appended top tree first; copy them back bottom first.
      (let* ((fill (context-pointer-over-fill ctx))
             (keys (context-pointer-over ctx)) (els (context-pointer-over-elements ctx))
             (tk (context-pointer-over-tmp ctx)) (te (context-pointer-over-elements-tmp ctx))
             (out 0))
        (declare (fixnum fill out))
        (when (> fill (length tk))
          (setf tk (setf (context-pointer-over-tmp ctx) (grown tk fill))
                te (setf (context-pointer-over-elements-tmp ctx) (grown te fill))))
        (loop for j from (1- nseg) downto 0 do
          (let ((start (aref segs j))
                (end (if (= j (1- nseg)) fill (aref segs (1+ j)))))
            (replace tk keys :start1 out :start2 start :end2 end)
            (replace te els :start1 out :start2 start :end2 end)
            (incf out (- end start))))
        (setf (context-pointer-over ctx) tk (context-pointer-over-tmp ctx) keys
              (context-pointer-over-elements ctx) te (context-pointer-over-elements-tmp ctx) els)
        (fill keys nil :end fill)
        (fill els nil :end fill)))))

(defun button-index (button)
  (ecase button (:left 0) (:right 1) (:middle 2)))

(declaim (inline find-button))
(defun find-button (ctx button)
  (svref (context-buttons ctx) (button-index button)))

(defun advance-button (ctx b down-p)
  "Clay's press state machine (clay.h:4163).  On a new press, remember what
was under the pointer: at the press event if there was one, else now."
  (setf (pointer-button-state b)
        (if down-p
            (if (member (pointer-button-state b) '(:pressed-this-frame :pressed))
                :pressed
                :pressed-this-frame)
            (if (member (pointer-button-state b) '(:released-this-frame :released))
                :released
                :released-this-frame)))
  (when (and (eq (pointer-button-state b) :pressed-this-frame) (pointer-button-pending-valid-p b))
    ;; Hit-tested when the press event arrived: swap it in (no copying).
    (rotatef (pointer-button-press-keys b) (pointer-button-pending-keys b))
    (rotatef (pointer-button-press-fill b) (pointer-button-pending-fill b))
    (setf (pointer-button-pending-valid-p b) nil)
    (return-from advance-button))
  (when (eq (pointer-button-state b) :pressed-this-frame)
    (let ((n (context-pointer-over-fill ctx)))
      (when (> n (length (pointer-button-press-keys b)))
        (setf (pointer-button-press-keys b) (grown (pointer-button-press-keys b) n)))
      ;; Drop keys left over from a longer previous list.
      (when (> (pointer-button-press-fill b) n)
        (fill (pointer-button-press-keys b) nil :start n :end (pointer-button-press-fill b)))
      (replace (pointer-button-press-keys b) (context-pointer-over ctx) :end2 n)
      (setf (pointer-button-press-fill b) n))))

(defun pointer-button-event (ctx button down-p &optional x y)
  "Report that BUTTON (:LEFT, :RIGHT or :MIDDLE) went down (DOWN-P true) or
up, at (X, Y) if given, else where the last SET-POINTER-STATE put the
pointer (pass the event's position when you have it).  Call from your
event loop as events arrive, between frames.  Once a button has had an
event, SET-POINTER-STATE takes its state from these events instead of its
argument, and no press is lost: changes are queued and reported one per
frame, so a click that starts and ends between two frames is seen as
:PRESSED-THIS-FRAME, then :RELEASED-THIS-FRAME on the next frame (a click
registers one frame late; CLICKED-P works).  Each press is hit-tested at
its own position against the layout on screen, so CLICKED-P and HELD-P use
what was under the pointer when the button went down.  A repeated event
(down while already down) is ignored."
  (let ((b (find-button ctx button)))
    (setf (pointer-button-events-p b) t)
    (unless (eq (not down-p) (not (pointer-button-down b)))          ; a real change
      (setf down-p (and down-p t))
      (when (zerop (pointer-button-queued-count b))
        (setf (pointer-button-queued-first b) down-p))
      (incf (pointer-button-queued-count b))
      (setf (pointer-button-down b) down-p)
      (when down-p
        ;; What's under the pointer now, in the layout on screen.  A second
        ;; press queued in the same frame replaces it (it is at nearly the
        ;; same spot; a double-click).
        (let ((n (pointer-button-pending-fill b)))
          (fill (pointer-button-pending-keys b) nil :end n)
          (setf (pointer-button-pending-fill b) 0))
        (setf (pointer-button-pending-valid-p b) nil)
        (when (and (plusp (context-roots-fill ctx)) (zerop (context-open-fill ctx)))
          (let ((*ctx* ctx))
            (hit-roots ctx (float (or x (context-pointer-x ctx)) 1.0)
                       (float (or y (context-pointer-y ctx)) 1.0) b))
          (setf (pointer-button-pending-valid-p b) t))))
    (values)))

(defun step-button (ctx b polled-down-p)
  "Advance B by one frame: from its next queued event if it has events, else
from POLLED-DOWN-P."
  (cond ((not (pointer-button-events-p b))
         (advance-button ctx b polled-down-p))
        ((plusp (pointer-button-queued-count b))
         (let ((edge (pointer-button-queued-first b)))
           (setf (pointer-button-queued-first b) (not edge))
           (decf (pointer-button-queued-count b))
           (advance-button ctx b edge)))
        (t
         (advance-button ctx b (pointer-button-down b)))))

(defun set-pointer-state (ctx x y down-p &key right-down-p middle-down-p)
  "Report the pointer at X, Y (layout coordinates) and whether each button
is down: the left if DOWN-P, the right and middle if RIGHT-DOWN-P and
MIDDLE-DOWN-P (Clay_SetPointerState).  Call once per frame, before
WITH-LAYOUT.
Finds the elements under the pointer in the last layout, advances each
button through :released -> :pressed-this-frame -> :pressed ->
:released-this-frame -> :released, then calls the :ON-HOVER functions of
the elements under the pointer, outermost first.  (Clay calls them before
advancing the button, so they see the previous state; here a hover function
can test CLICKED-P for this frame.)
A button can be polled through these arguments, as in Clay, or fed by
POINTER-BUTTON-EVENT, after which its argument here is ignored (pass NIL).
Events are better when the platform delivers them: a press and release
that both happen between two polls are invisible to polling."
  (let ((x (float x 1.0)) (y (float y 1.0)))
    (setf (context-pointer-x ctx) x (context-pointer-y ctx) y)
    (let ((n (context-pointer-over-fill ctx)))
      (fill (context-pointer-over ctx) nil :end n)
      (fill (context-pointer-over-elements ctx) nil :end n))
    (setf (context-pointer-over-fill ctx) 0)
    (when (and (plusp (context-roots-fill ctx)) (zerop (context-open-fill ctx)))
      (let ((*ctx* ctx))
        (hit-roots ctx x y nil)))
    (step-button ctx (find-button ctx :left) down-p)
    (step-button ctx (find-button ctx :right) right-down-p)
    (step-button ctx (find-button ctx :middle) middle-down-p)
    (let ((v (context-pointer-over-elements ctx)))
      (dotimes (i (context-pointer-over-fill ctx))
        (let ((e (svref v i)))
          (when (element-on-hover e)
            (funcall (element-on-hover e) ctx (element-key e) (element-hover-data e))))))
    (values)))

(defun pointer-state (ctx &optional (button :left))
  "Return the pointer's position and BUTTON's state as three values: X, Y
and one of :PRESSED-THIS-FRAME, :PRESSED, :RELEASED-THIS-FRAME or :RELEASED
(Clay_GetPointerState)."
  (values (context-pointer-x ctx) (context-pointer-y ctx)
          (pointer-button-state (find-button ctx button))))

(defun pointer-down-p (ctx &optional (button :left))
  "Return true if BUTTON is down (pressed this frame or earlier)."
  (member (pointer-button-state (find-button ctx button)) '(:pressed-this-frame :pressed)))

(defun pointer-pressed-p (ctx &optional (button :left))
  "Return true if BUTTON went down this frame."
  (eq (pointer-button-state (find-button ctx button)) :pressed-this-frame))

(defun pointer-released-p (ctx &optional (button :left))
  "Return true if BUTTON came up this frame."
  (eq (pointer-button-state (find-button ctx button)) :released-this-frame))

(defun pointer-over (ctx id)
  "Return true if element ID is under the pointer as of the last
SET-POINTER-STATE (Clay_PointerOver).  Clipped-away parts don't count."
  (let ((v (context-pointer-over ctx)))
    (dotimes (i (context-pointer-over-fill ctx) nil)
      (when (eql (svref v i) id) (return t)))))

(defun pointer-over-index (ctx id)
  "ID's position in the pointer-over list, or -1."
  (let ((v (context-pointer-over ctx)))
    (dotimes (i (context-pointer-over-fill ctx) -1)
      (when (eql (svref v i) id) (return i)))))

(defun pointer-over-ids (ctx)
  "Return the keys of the elements under the pointer as two values: a
vector KEYS and a COUNT (Clay_GetPointerOverIds).  The first COUNT entries
are the elements under the pointer: tree by tree from the
bottom z up, each tree outermost first, so the last is the topmost,
innermost element.  (Clay lists the top tree first.)  Valid until the next
SET-POINTER-STATE."
  (values (context-pointer-over ctx) (context-pointer-over-fill ctx)))

(defun pressed-at-p (ctx id button)
  (let* ((b (find-button ctx button)) (v (pointer-button-press-keys b)))
    (dotimes (i (pointer-button-press-fill b) nil)
      (when (eql (svref v i) id) (return t)))))

(defun pressed-p (ctx id &optional (button :left))
  "Return true if BUTTON went down this frame with the pointer over ID."
  (and (pointer-pressed-p ctx button) (pointer-over ctx id)))

(defun clicked-p (ctx id &optional (button :left))
  "Return true if BUTTON came up this frame over element ID after going
down over ID.  A press that starts on one element and is released on
another clicks neither; dragging off an element and back still clicks it."
  (and (pointer-released-p ctx button) (pointer-over ctx id) (pressed-at-p ctx id button)))

(defun held-p (ctx id &optional (button :left))
  "Return true if BUTTON is down after going down over element ID,
wherever the pointer is now.  For a pressed look, or for dragging a slider
thumb or a splitter."
  (and (pointer-down-p ctx button) (pressed-at-p ctx id button)))

(defun open-key (name)
  (let ((ctx (and (boundp '*ctx*) *ctx*)))
    (when (or (null ctx) (zerop (context-open-fill ctx)))
      (error "~a may only be used inside WITH-ELEMENT." name))
    (element-key (svref (context-open ctx) (1- (context-open-fill ctx))))))

(defun hovered ()
  "Return true if the element being declared is under the pointer.  Use
inside WITH-ELEMENT's options or body; answers from the last layout, like
POINTER-OVER (Clay_Hovered)."
  (let ((key (open-key 'hovered))) (pointer-over *ctx* key)))

(defun pressed (&optional (button :left))
  "Return true if BUTTON went down over the element being declared this
frame.  PRESSED-P for use inside WITH-ELEMENT's options or body."
  (let ((key (open-key 'pressed))) (pressed-p *ctx* key button)))

(defun clicked (&optional (button :left))
  "Return true if the element being declared was clicked with BUTTON.
CLICKED-P for use inside WITH-ELEMENT's options or body."
  (let ((key (open-key 'clicked))) (clicked-p *ctx* key button)))

(defun held (&optional (button :left))
  "Return true if BUTTON is held after a press on the element being
declared.  HELD-P for use inside WITH-ELEMENT's options or body."
  (let ((key (open-key 'held))) (held-p *ctx* key button)))

(defun clamp-scroll-axis (pos content size)
  "Clamp a scroll position to [-(CONTENT - SIZE), 0]."
  (declare (single-float pos content size))
  ;; Written as SIZE - CONTENT rather than -(CONTENT - SIZE), so an exactly
  ;; fitting container gives 0.0, not -0.0.
  (min (max pos (min (- size content) 0.0)) 0.0))

(defun can-scroll-x-p (s)
  (and (scroll-state-clip-x s) (> (scroll-state-content-w s) (scroll-state-w s))))
(defun can-scroll-y-p (s)
  (and (scroll-state-clip-y s) (> (scroll-state-content-h s) (scroll-state-h s))))

(defun apply-scroll-input (ctx s can-x can-y dx dy active dt)
  "Apply this frame's wheel (DX, DY) and drag to scroll container S, on the
axes CAN-X / CAN-Y it has been given (clay.h:4302-4351)."
  (declare (single-float dx dy dt))
  (let ((px (context-pointer-x ctx)) (py (context-pointer-y ctx)))
    (when can-y (incf (scroll-state-y s) (* dy 10.0)))
    (when can-x (incf (scroll-state-x s) (* dx 10.0)))
    (when active
      (setf (scroll-state-momentum-x s) 0.0 (scroll-state-momentum-y s) 0.0)
      (if (not (scroll-state-dragging-p s))
          (setf (scroll-state-pointer-origin-x s) px (scroll-state-pointer-origin-y s) py
                (scroll-state-origin-x s) (scroll-state-x s)
                (scroll-state-origin-y s) (scroll-state-y s)
                (scroll-state-dragging-p s) t)
          (let ((moved-x 0.0) (moved-y 0.0))
            (declare (single-float moved-x moved-y))
            (when can-x
              (let ((old (scroll-state-x s)))
                (setf (scroll-state-x s)
                      (clamp-scroll-axis (+ (scroll-state-origin-x s) (- px (scroll-state-pointer-origin-x s)))
                                         (scroll-state-content-w s) (scroll-state-w s))
                      moved-x (- (scroll-state-x s) old))))
            (when can-y
              (let ((old (scroll-state-y s)))
                (setf (scroll-state-y s)
                      (clamp-scroll-axis (+ (scroll-state-origin-y s) (- py (scroll-state-pointer-origin-y s)))
                                         (scroll-state-content-h s) (scroll-state-h s))
                      moved-y (- (scroll-state-y s) old))))
            ;; Held still for a while: restart the measurement, so the
            ;; fling speed reflects only the most recent movement.
            (if (and (< (abs moved-x) 0.1) (< (abs moved-y) 0.1)
                     (> (scroll-state-momentum-time s) 0.15))
                (setf (scroll-state-momentum-time s) 0.0
                      (scroll-state-pointer-origin-x s) px (scroll-state-pointer-origin-y s) py
                      (scroll-state-origin-x s) (scroll-state-x s)
                      (scroll-state-origin-y s) (scroll-state-y s))
                (incf (scroll-state-momentum-time s) dt)))))
    (when can-y
      (setf (scroll-state-y s) (clamp-scroll-axis (scroll-state-y s) (scroll-state-content-h s)
                                                  (scroll-state-h s))))
    (when can-x
      (setf (scroll-state-x s) (clamp-scroll-axis (scroll-state-x s) (scroll-state-content-w s)
                                                  (scroll-state-w s))))))

(defun update-scroll-containers (ctx delta-x delta-y &key (dt (/ 1.0 60)) (drag-scrolling t))
  "Move the managed scroll containers by this frame's wheel and drag input
(Clay_UpdateScrollContainers).  Call once per frame after SET-POINTER-STATE
and before WITH-LAYOUT.
  DELTA-X, DELTA-Y  this frame's wheel movement (each unit scrolls 10 points,
                    as in Clay; positive Y moves the content down, like SDL's
                    wheel and Clay)
  DT                seconds since the last frame (drag momentum timing)
  DRAG-SCROLLING    if true, pressing and dragging scrolls (touch style), with
                    momentum after release
Each axis of the wheel and drag goes to the innermost scroll container under
the pointer that can scroll on that axis (its content overflows it there).
Momentum decays by 5% per call, so it is frame-rate dependent, as in Clay."
  (let* ((dx (float delta-x 1.0)) (dy (float delta-y 1.0)) (dt (float dt 1.0))
         (active (and drag-scrolling
                      (pointer-down-p ctx :left)))
         (wheel (or (/= dx 0.0) (/= dy 0.0)))
         (target-x nil)
         (target-y nil)
         (best-x -1)
         (best-y -1))
    (declare (single-float dx dy dt) (fixnum best-x best-y))
    (dotimes (i (context-scrolls-fill ctx))
      (let ((s (svref (context-scrolls ctx) i)))
        ;; Released after a drag: fling with the drag's average speed.
        (when (and (not active) (scroll-state-dragging-p s))
          (let ((time (* (scroll-state-momentum-time s) 25.0))
                (xd (- (scroll-state-x s) (scroll-state-origin-x s)))
                (yd (- (scroll-state-y s) (scroll-state-origin-y s))))
            (when (plusp time)
              (when (> (abs xd) 10.0) (setf (scroll-state-momentum-x s) (/ xd time)))
              (when (> (abs yd) 10.0) (setf (scroll-state-momentum-y s) (/ yd time)))))
          (setf (scroll-state-dragging-p s) nil
                (scroll-state-pointer-origin-x s) 0.0 (scroll-state-pointer-origin-y s) 0.0
                (scroll-state-origin-x s) 0.0 (scroll-state-origin-y s) 0.0
                (scroll-state-momentum-time s) 0.0))
        ;; Momentum, stopped by any wheel movement.
        (incf (scroll-state-x s) (scroll-state-momentum-x s))
        (setf (scroll-state-momentum-x s) (* (scroll-state-momentum-x s) 0.95))
        (when (or (< (abs (scroll-state-momentum-x s)) 0.1) wheel)
          (setf (scroll-state-momentum-x s) 0.0))
        (let ((clamped (clamp-scroll-axis (scroll-state-x s) (scroll-state-content-w s) (scroll-state-w s))))
          ;; Pinned at an end: drop the momentum (Clay lets it decay with
          ;; nothing moving, so the container would look busy for ~2 s).
          (when (/= clamped (scroll-state-x s)) (setf (scroll-state-momentum-x s) 0.0))
          (setf (scroll-state-x s) clamped))
        (incf (scroll-state-y s) (scroll-state-momentum-y s))
        (setf (scroll-state-momentum-y s) (* (scroll-state-momentum-y s) 0.95))
        (when (or (< (abs (scroll-state-momentum-y s)) 0.1) wheel)
          (setf (scroll-state-momentum-y s) 0.0))
        (let ((clamped (clamp-scroll-axis (scroll-state-y s) (scroll-state-content-h s) (scroll-state-h s))))
          ;; Pinned at an end: drop the momentum (Clay lets it decay with
          ;; nothing moving, so the container would look busy for ~2 s).
          (when (/= clamped (scroll-state-y s)) (setf (scroll-state-momentum-y s) 0.0))
          (setf (scroll-state-y s) clamped))
        ;; The topmost, innermost container under the pointer: the one latest
        ;; in the pointer-over list.  (Within one tree that is the last in
        ;; declaration order, which is how Clay picks; across floating trees
        ;; it is the one drawn on top.)
        (let ((at (pointer-over-index ctx (scroll-state-key s))))
          (when (>= at 0)
            (when (and (can-scroll-x-p s) (> at best-x)) (setf target-x s best-x at))
            (when (and (can-scroll-y-p s) (> at best-y)) (setf target-y s best-y at))))))
    ;; Each axis goes to the innermost container under the pointer that can
    ;; move on it, so a horizontal strip inside a vertical list passes vertical
    ;; wheel and drag movement up to the list.  (Clay sends both axes to the
    ;; innermost container, and drops an axis it can't scroll on.)
    (cond ((eq target-x target-y)
           (when target-x (apply-scroll-input ctx target-x t t dx dy active dt)))
          (t
           (when target-x (apply-scroll-input ctx target-x t nil dx dy active dt))
           (when target-y (apply-scroll-input ctx target-y nil t dx dy active dt))))
    (values)))

(defun find-scroll-state (ctx id)
  (let ((rec (find-record ctx id)))
    (and rec (element-record-scroll rec))))

(defun get-scroll-container-data (ctx id)
  "Return ten values describing scroll container ID: SCROLL-X SCROLL-Y
WIDTH HEIGHT CONTENT-WIDTH CONTENT-HEIGHT FOUND-P DRAGGING-P MOMENTUM-X
MOMENTUM-Y (Clay_GetScrollContainerData).  The scroll position is <= 0 on each axis.  Sizes
are from the last layout; position and motion are as of the last
UPDATE-SCROLL-CONTAINERS.  DRAGGING-P is true while a press-and-drag is
scrolling it; MOMENTUM-X/Y are the fling speed, in points per update."
  (let ((s (find-scroll-state ctx id)))
    (if s
        (values (scroll-state-x s) (scroll-state-y s) (scroll-state-w s) (scroll-state-h s)
                (scroll-state-content-w s) (scroll-state-content-h s) t
                (scroll-state-dragging-p s) (scroll-state-momentum-x s) (scroll-state-momentum-y s))
        (values 0.0 0.0 0.0 0.0 0.0 0.0 nil nil 0.0 0.0))))

(defun scroll-settled-p (ctx id)
  "Return true if scroll container ID is neither being dragged nor
coasting: the moment to snap it, e.g. to a page, with SET-SCROLL-POSITION.
Return NIL if ID isn't a scroll container."
  (let ((s (find-scroll-state ctx id)))
    (and s
         (not (scroll-state-dragging-p s))
         (zerop (scroll-state-momentum-x s))
         (zerop (scroll-state-momentum-y s)))))

(defun animating-p (ctx)
  "Return true if the last layout left something in motion that needs more
frames without any new input: a transition in progress (including an
element's exit) or a scroll container being dragged or coasting.  A program
that draws only when events arrive keeps drawing while this is true."
  (or (let ((v (context-animations ctx)))
        ;; A finished animation stays in the list, :IDLE, while its element
        ;; exists, to catch the element's next change.
        (dotimes (i (context-animations-fill ctx) nil)
          (unless (eq (animation-phase (svref v i)) :idle)
            (return t))))
      (let ((v (context-scrolls ctx)))
        (dotimes (i (context-scrolls-fill ctx) nil)
          (let ((s (svref v i)))
            (when (or (scroll-state-dragging-p s)
                      (/= 0.0 (scroll-state-momentum-x s))
                      (/= 0.0 (scroll-state-momentum-y s)))
              (return t)))))))

(defun set-scroll-position (ctx id x y)
  "Scroll container ID to (X, Y) (each <= 0; e.g. y = -(content-height -
height) for the bottom), clamped to its last-known content size, stopping
any momentum.  Takes effect at the next layout.  Returns T if ID is a scroll
container.  (Clay hands out a pointer to its scroll position instead.)"
  (let ((s (find-scroll-state ctx id)))
    (when s
      (setf (scroll-state-x s) (clamp-scroll-axis (float x 1.0) (scroll-state-content-w s) (scroll-state-w s))
            (scroll-state-y s) (clamp-scroll-axis (float y 1.0) (scroll-state-content-h s) (scroll-state-h s))
            (scroll-state-momentum-x s) 0.0 (scroll-state-momentum-y s) 0.0)
      t)))
