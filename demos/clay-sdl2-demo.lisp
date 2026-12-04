;;;; clay-sdl2-demo.lisp — a window, an event loop and a tour of clay-layout + SDL2
;;;;
;;;;   (asdf:load-system "clay-layout/demo")
;;;;   (clay-sdl2-demo:run)
;;;;
;;;; Five pages, chosen in the sidebar (pages slide in and out: transitions):
;;;;   Overview   wrapping text, a text field filtering a managed scroll list
;;;;              whose rows animate out, in and into place
;;;;   Layout     aspect-ratio tiles; an accordion whose height animates (and
;;;;              its container follows); a table whose header follows the
;;;;              body's horizontal scroll (:OFFSET-X)
;;;;   Scrolling  a horizontal strip inside a vertical list (scroll axes pass
;;;;              between them); jump to top/bottom; a carousel that snaps
;;;;   Floating   a dropdown; a modal over a backdrop; a tooltip that follows
;;;;              the mouse (:PASSTHROUGH); draggable windows that come to the
;;;;              front; badges clipped to a scrolling list
;;;;   Widgets    text, password and length-limited fields; a live graph drawn
;;;;              by a custom element, with hover readout and right-click
;;;; The status line under the page names the element under the pointer.
;;;;
;;;; Fonts: found automatically on Linux (DejaVu), macOS (SF Pro) and Windows
;;;; (Segoe UI / Arial); see *FONT-CANDIDATES*.  Or pass your own:
;;;;   (run :regular-font "/path/Regular.ttf" :bold-font "/path/Bold.ttf")
;;;; On macOS, bold is synthetic, because the system's SF Pro is a single
;;;; variable font.  For SF Pro's real bold, install SF Pro from
;;;; https://developer.apple.com/fonts/ (check its license) and pass its bold
;;;; file from /Library/Fonts as :bold-font.

(defpackage :clay-sdl2-demo
  (:use :cl :clay-layout :clay-sdl2 :clay-widgets :clay-widgets-sdl2)
  (:export #:run #:*font-dir* #:*font-candidates*))

(in-package :clay-sdl2-demo)

;;; ------------------------------------------------------------------
;;; Fonts
;;; ------------------------------------------------------------------

(defparameter *font-dir* nil
  "Optional folder holding DejaVuSans.ttf and DejaVuSans-Bold.ttf, tried first.
With or without a trailing slash.")

(defparameter *font-candidates*
  '(;; Linux
    ("/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf" "/usr/share/fonts/truetype/dejavu/DejaVuSans-Bold.ttf")
    ("/usr/share/fonts/TTF/DejaVuSans.ttf" "/usr/share/fonts/TTF/DejaVuSans-Bold.ttf")
    ("/usr/share/fonts/dejavu/DejaVuSans.ttf" "/usr/share/fonts/dejavu/DejaVuSans-Bold.ttf")
    ;; macOS: SF Pro, the system font.  It is one variable font, which SDL2_ttf
    ;; draws at its regular weight, so the same file gives bold through
    ;; synthetic bold (see REGISTER-FONTS).
    ("/System/Library/Fonts/SFNS.ttf" "/System/Library/Fonts/SFNS.ttf")
    ("~/Library/Fonts/DejaVuSans.ttf" "~/Library/Fonts/DejaVuSans-Bold.ttf")
    ;; Windows
    ("C:/Windows/Fonts/segoeui.ttf" "C:/Windows/Fonts/segoeuib.ttf")
    ("C:/Windows/Fonts/arial.ttf" "C:/Windows/Fonts/arialbd.ttf"))
  "(regular bold) font file pairs, tried in order; the first pair whose files
both exist is used.  When both are the same file, bold is drawn with
synthetic bold.")

(defun expand (path)
  "PATH as a pathname, with a leading ~ expanded to the home directory."
  (let ((s (namestring path)))
    (if (and (plusp (length s)) (char= (char s 0) #\~))
        (merge-pathnames (string-left-trim "~/" s) (user-homedir-pathname))
        (pathname s))))

(defun find-font-files (regular bold)
  "The (regular bold) pair to use: REGULAR and BOLD if given, else the files
in *FONT-DIR*, else the first existing pair in *FONT-CANDIDATES*."
  (let ((tried '()))
    (flet ((try (r b)
             (let ((r (expand r)) (b (expand b)))
               (push (namestring r) tried)
               (when (and (probe-file r) (probe-file b))
                 (return-from find-font-files (values r b))))))
      (when regular (try regular (or bold regular)))
      (when *font-dir*
        ;; ENSURE-DIRECTORY-PATHNAME: "/x/Fonts" and "/x/Fonts/" both mean the folder.
        (let ((dir (uiop:ensure-directory-pathname (expand *font-dir*))))
          (try (merge-pathnames "DejaVuSans.ttf" dir) (merge-pathnames "DejaVuSans-Bold.ttf" dir))))
      (loop for (r b) in *font-candidates* do (try r b))
      (error "No usable font files found. Tried (regular file of each pair):~%~{  ~a~%~}~
              Pass them explicitly, e.g. (run :regular-font \"/path/Regular.ttf\" :bold-font \"/path/Bold.ttf\")."
             (reverse tried)))))

(defun register-fonts (&optional regular bold)
  (multiple-value-bind (r b) (find-font-files regular bold)
    (register-font-file (font :ui) r)
    (register-font-file (font :ui :weight :bold) b :bold (equal r b))
    (values r b)))

;;; ------------------------------------------------------------------
;;; Styles: built once, shared by every element and every frame
;;; ------------------------------------------------------------------

(defun padded (n &rest args)
  (apply #'make-layout :padding-left (float n) :padding-right (float n)
         :padding-top (float n) :padding-bottom (float n) args))

(defparameter *app* (padded 16 :width (grow) :height (grow) :child-gap 16.0))
(defparameter *sidebar* (padded 12 :width (fixed 240) :height (grow) :direction :top-to-bottom :child-gap 8.0))
(defparameter *nav-item* (make-layout :width (grow) :padding-left 12.0 :padding-right 12.0
                                      :padding-top 10.0 :padding-bottom 10.0))
(defparameter *main* (make-layout :width (grow) :height (grow) :direction :top-to-bottom :child-gap 12.0))
(defparameter *page-body* (make-layout :width (grow) :height (grow) :direction :top-to-bottom :child-gap 14.0
                                       :clip-y t :scroll t))
;; A page whose content fills the height instead of scrolling as a whole (the
;; Overview list): a scrolling parent never shrinks its children to fit, so a
;; GROW child inside one would just take its full content height.
(defparameter *page-body-fill* (make-layout :width (grow) :height (grow) :direction :top-to-bottom
                                            :child-gap 14.0))
(defparameter *card* (padded 14 :width (grow) :direction :top-to-bottom :child-gap 8.0))
(defparameter *card-fill* (padded 14 :width (grow) :height (grow) :direction :top-to-bottom :child-gap 8.0))
(defparameter *hrow* (make-layout :width (grow) :child-gap 12.0 :align-y :center))
(defparameter *hrow-top* (make-layout :width (grow) :child-gap 14.0))
(defparameter *column* (make-layout :width (grow) :direction :top-to-bottom :child-gap 8.0))
(defparameter *button* (make-layout :padding-left 14.0 :padding-right 14.0 :padding-top 8.0 :padding-bottom 8.0))
(defparameter *status* (make-layout :width (grow) :padding-left 4.0))

(defparameter *round-8* (corner-radius 8))
(defparameter *round-5* (corner-radius 5))
(defparameter *round-12* (corner-radius 12))
(defparameter *white* (rgba 255 255 255))
(defparameter *bg* (rgba 236 238 244))
(defparameter *panel* (rgba 34 40 60))
(defparameter *hover* (rgba 58 68 100))
(defparameter *selected* (rgba 80 110 200))
(defparameter *selected-dark* (rgba 60 88 170))
(defparameter *row-hover* (rgba 235 240 255))
(defparameter *orange* (rgba 230 150 40))
(defparameter *green* (rgba 60 170 110))
(defparameter *red* (rgba 210 80 80))
(defparameter *soft* (rgba 244 245 250))
(defparameter *line* (rgba 220 222 230))
(defparameter *thin-border* (make-border :color *line* :left 1 :right 1 :top 1 :bottom 1))
(defparameter *list-border* (make-border :color *line* :left 1 :right 1 :top 1 :bottom 1 :between-children 1))

(defparameter *title* (make-text-config :font (font :ui :weight :bold) :font-size 20 :color *white*))
(defparameter *nav* (make-text-config :font (font :ui) :font-size 15 :color (rgba 220 225 240)))
(defparameter *h* (make-text-config :font (font :ui :weight :bold) :font-size 17 :color (rgba 30 32 40)))
(defparameter *h2* (make-text-config :font (font :ui :weight :bold) :font-size 14 :color (rgba 30 32 40)))
(defparameter *body* (make-text-config :font (font :ui) :font-size 14 :color (rgba 70 72 85)))
(defparameter *small* (make-text-config :font (font :ui) :font-size 12 :color (rgba 110 114 130)))
(defparameter *on-dark* (make-text-config :font (font :ui) :font-size 14 :color *white*))
(defparameter *on-dark-bold* (make-text-config :font (font :ui :weight :bold) :font-size 13 :color *white*))

;;; ------------------------------------------------------------------
;;; Transitions shared by several pages
;;; ------------------------------------------------------------------

(defun washed (s r g b)
  "Cover the element (and everything in it) with an opaque overlay of R G B:
the closest thing to transparency the overlay model offers."
  (setf (state-overlay-r s) (float r) (state-overlay-g s) (float g) (state-overlay-b s) (float b)
        (state-overlay-a s) 255.0)
  s)

;; Pages: slide in from the right out of the background colour; the old page
;; fades into the background where it was (it takes no space while it does).
(defun page-enter (s props) (declare (ignore props)) (incf (state-x s) 40) (washed s 236 238 244))
(defun page-exit (s props) (declare (ignore props)) (decf (state-x s) 20) (washed s 236 238 244))
(defparameter *page-transition*
  (make-transition :properties '(:position :overlay) :duration 0.3
                   :enter #'page-enter :exit #'page-exit :interaction :allow))
(defparameter *nav-transition* (make-transition :properties :background :duration 0.15))

;;; ------------------------------------------------------------------
;;; State
;;; ------------------------------------------------------------------

(defconstant +samples+ 160)

(defstruct graph
  (values (make-array +samples+ :element-type 'single-float :initial-element 0.0)
   :type (simple-array single-float (*)))
  (head 0 :type fixnum)                  ; next slot to write (oldest sample)
  (time 0.0 :type single-float)
  (paused nil :type boolean)
  (hover nil))                           ; sample index under the pointer, set by :ON-HOVER

(defstruct state
  (ui nil)                               ; CLAY-WIDGETS state (text fields)
  (field-style nil)
  (mouse-x -1 :type fixnum)
  (mouse-y -1 :type fixnum)
  (wheel-x 0 :type fixnum)               ; wheel movement since the last frame
  (wheel-y 0 :type fixnum)
  (last-time 0 :type integer)            ; GET-INTERNAL-REAL-TIME of the last frame
  (dt 0.016 :type single-float)
  (selected 0 :type fixnum)              ; page
  ;; Layout page
  (open (make-array 3 :initial-element nil))      ; accordion sections
  ;; Scrolling page
  (carousel-goal nil)                    ; page index clicked in the dots, or NIL
  ;; Floating page
  (dropdown-open nil)
  (dropdown-choice 0 :type fixnum)
  (modal-open nil)
  (win-x (make-array 3 :element-type 'single-float :initial-contents '(24.0 200.0 376.0)))
  (win-y (make-array 3 :element-type 'single-float :initial-contents '(20.0 60.0 100.0)))
  (win-order (make-array 3 :initial-contents '(0 1 2)))      ; back to front
  (grab-dx 0.0 :type single-float)
  (grab-dy 0.0 :type single-float)
  ;; Widgets page
  (graph (make-graph))
  (greeting "Fill in the form and press Enter or Submit.")
  ;; Status line
  (status-key nil)
  (status-text "")
  (readout-key -1)
  (readout-text ""))

(defun ensure-ui (ctx state)
  "The widget state and text field style, made on first use (the style
measures the font, so fonts must be registered by then)."
  (unless (state-ui state)
    (setf (state-ui state) (make-sdl-widgets ctx)
          (state-field-style state) (make-text-field-style ctx *body*)))
  (state-ui state))

;;; Small pieces used across pages

(defparameter *button-transition* (make-transition :properties :background :duration 0.12))

(defun button (ctx id label &key (color *selected*) (pressed-color *selected-dark*))
  "A clickable button; returns true on the frame it is clicked."
  (with-element (:id id :layout *button* :corner-radius *round-5* :transition *button-transition*
                 :background (if (held) pressed-color color))
    (text label *on-dark*))
  (clicked-p ctx id))

(defun card-title (title &optional note)
  (text title *h2*)
  (when note (text note *small*)))

;;; ------------------------------------------------------------------
;;; Page: Overview
;;; ------------------------------------------------------------------

(defparameter *viewport* (make-layout :width (grow) :height (grow) :direction :top-to-bottom
                                      :clip-y t :scroll t))
(defparameter *row* (make-layout :width (grow) :padding-left 12.0 :padding-right 12.0
                                 :padding-top 9.0 :padding-bottom 9.0 :child-gap 10.0 :align-y :center))
(defparameter *dot* (make-layout :width (fixed 10) :height (fixed 10)))
(defparameter *row-labels* (coerce (loop for i below 60 collect (format nil "Row ~d: an item in a scrolling list" i))
                                   'vector))
(defparameter *blurb* "Everything here is laid out by a Common Lisp port of Clay and drawn by an SDL2 renderer. Resize the window and this paragraph re-wraps. Scroll the list with the wheel or by dragging it; type in the field to filter it, and watch rows slide out, in and into place. The other pages in the sidebar show the rest.")

;; Rows: fade (an overlay washing them to the list's white) and slide.
(defun row-enter (s props) (declare (ignore props)) (decf (state-x s) 24) (washed s 255 255 255))
(defun row-exit (s props) (declare (ignore props)) (incf (state-x s) 40) (washed s 255 255 255))
(defparameter *row-transition*
  (make-transition :properties '(:position :background :overlay) :duration 0.25
                   :enter #'row-enter :exit #'row-exit :interaction :allow))

(defun overview-page (ctx state)
  (with-element (:id :intro :layout *card* :background *white* :corner-radius *round-8*)
    (text "A tour of clay-layout" *h*)
    (text *blurb* *body*))
  (let ((filter (text-field (ensure-ui ctx state) :filter (state-field-style state)
                            :placeholder "Filter rows, e.g. 12")))
    (with-element (:id :viewport :layout *viewport*
                   :background *white* :corner-radius *round-8* :border *list-border*)
      (dotimes (i (length *row-labels*))
        (when (search filter (svref *row-labels* i) :test #'char-equal)
          (let ((key (idi 'row i)))
            (with-element (:id key :layout *row* :background (when (hovered) *row-hover*)
                           :transition *row-transition*)
              (with-element (:layout *dot* :corner-radius *round-5*
                             :background (if (evenp i) *selected* *orange*)))
              (text (svref *row-labels* i) *body*))))))))

;;; ------------------------------------------------------------------
;;; Page: Layout
;;; ------------------------------------------------------------------

(defparameter *tile-row* (make-layout :width (grow) :child-gap 12.0 :align-y :top))
(defparameter *tile* (make-layout :width (grow) :align-x :center :align-y :center))
(defparameter *tiles* (vector (list 16/9 "16:9" (rgba 90 120 210)) (list 1 "1:1" (rgba 60 170 140))
                              (list 4/3 "4:3" (rgba 220 140 60))))

;; Accordion: a closed body is FIXED 0 high and clips; an open one fits its
;; content.  The height transition animates between the two, and since the
;; container FITs its children it grows and shrinks with them.
(defparameter *acc* (make-layout :width (grow) :direction :top-to-bottom))
(defparameter *acc-head* (padded 12 :width (grow) :align-y :center :child-gap 10.0))
(defparameter *acc-open* (padded 12 :width (grow) :direction :top-to-bottom :child-gap 6.0 :clip-y t))
(defparameter *acc-closed* (make-layout :width (grow) :height (fixed 0) :direction :top-to-bottom
                                        :padding-left 12.0 :padding-right 12.0 :child-gap 6.0 :clip-y t))
(defparameter *acc-transition* (make-transition :properties :height :duration 0.3))
(defparameter *acc-sections*
  #(("What is Clay?" "A single-header C library that lays out boxes like a small flexbox: fit, grow, fixed and percent sizing, padding, gaps and alignment, in a few microseconds per frame.")
    ("Why a Lisp port?" "To get the same layout model in an image-based language, with zero allocation per frame in steady state, so it can drive a real-time UI without the garbage collector getting in the way.")
    ("How do transitions work?" "The layout runs once to find each element's target, a handler eases the current values toward it, and the layout runs again with those values, so this section's height animates and the container around it follows.")))
(defparameter *acc-head-hover* (rgba 246 247 252))

;; Table: the body scrolls both ways; the header is a separate clipping row
;; shifted by the body's horizontal scroll each frame with :OFFSET-X.
(defparameter *cols* 7)
(defparameter *col-width* 130)
(defparameter *cell* (make-layout :width (fixed *col-width*) :padding-left 10.0 :padding-top 8.0 :padding-bottom 8.0))
(defparameter *table-header* (make-layout :width (grow) :clip-x t))
(defparameter *table-body* (make-layout :width (grow) :height (fixed 170) :direction :top-to-bottom
                                        :clip-x t :clip-y t :scroll t))
(defparameter *table-row* (make-layout))
(defparameter *col-names* #("Name" "Region" "Units" "Price" "Revenue" "Margin" "Status"))
(defparameter *cells*
  (let ((names #("Ash" "Birch" "Cedar" "Elm" "Fir" "Hazel" "Larch" "Maple" "Oak" "Pine" "Rowan" "Yew"))
        (regions #("North" "South" "East" "West")))
    (coerce (loop for r below 12
                  collect (vector (svref names r) (svref regions (mod r 4))
                                  (format nil "~d" (* 37 (1+ r))) (format nil "$~,2f" (+ 4.5 (* 1.25 r)))
                                  (format nil "$~:d" (* 37 (1+ r) (+ 4 r))) (format nil "~d%" (+ 12 (* 3 r)))
                                  (if (evenp r) "Active" "Paused")))
            'vector)))
(defparameter *header-bg* (rgba 240 242 248))

(defun layout-page (ctx state)
  ;; Aspect ratio
  (with-element (:id :tiles-card :layout *card* :background *white* :corner-radius *round-8*)
    (card-title "Aspect ratio" "Each tile GROWs to a third of the width; :ASPECT-RATIO sets its height. Resize the window.")
    (with-element (:layout *tile-row*)
      (loop for (ratio label color) across *tiles*
            for i from 0
            do (with-element (:id (idi 'tile i) :layout *tile* :aspect-ratio ratio :background color
                              :corner-radius *round-8*)
                 (text label *on-dark-bold*)))))
  ;; Accordion
  (with-element (:id :acc-card :layout *card* :background *white* :corner-radius *round-8*)
    (card-title "Accordion" "The body's height animates; the container fits its content, so it follows.")
    (with-element (:id :acc :layout *acc* :corner-radius *round-5* :border *list-border*)
      (dotimes (i (length *acc-sections*))
        (let ((head (idi 'acc-head i)) (open (svref (state-open state) i)))
          (when (clicked-p ctx head) (setf (svref (state-open state) i) (not open) open (not open)))
          (with-element (:id head :layout *acc-head* :background (when (hovered) *acc-head-hover*))
            (text (if open "–" "+") *h2*)
            (text (first (svref *acc-sections* i)) *h2*))
          (with-element (:id (idi 'acc-body i) :layout (if open *acc-open* *acc-closed*)
                         :background *soft* :transition *acc-transition*)
            (text (second (svref *acc-sections* i)) *body*))))))
  ;; Table with a header that follows the body's horizontal scroll
  (with-element (:id :table-card :layout *card* :background *white* :corner-radius *round-8*)
    (card-title "Table with a fixed header"
                "Scroll the body sideways (shift+wheel, a trackpad, or drag): the header follows via :OFFSET-X.")
    (let ((scroll-x (nth-value 0 (get-scroll-container-data ctx :table-body))))
      (with-element (:id :table-header :layout *table-header* :background *header-bg* :offset-x scroll-x)
        (with-element (:layout *table-row*)
          (dotimes (c *cols*)
            (with-element (:layout *cell*) (text (svref *col-names* c) *h2*))))))
    (with-element (:id :table-body :layout *table-body* :border *thin-border*)
      (dotimes (r (length *cells*))
        (with-element (:id (idi 'trow r) :layout *table-row* :background (when (oddp r) *soft*))
          (dotimes (c *cols*)
            (with-element (:layout *cell*) (text (svref (svref *cells* r) c) *body*))))))))

;;; ------------------------------------------------------------------
;;; Page: Scrolling
;;; ------------------------------------------------------------------

(defparameter *scroll-split* (make-layout :width (grow) :height (fixed 240) :child-gap 14.0))
(defparameter *vlist* (make-layout :width (grow) :height (grow) :direction :top-to-bottom
                                   :clip-y t :scroll t :child-gap 6.0
                                   :padding-left 8.0 :padding-right 8.0 :padding-top 8.0 :padding-bottom 8.0))
(defparameter *vitem* (padded 10 :width (grow)))
(defparameter *strip* (make-layout :width (grow) :clip-x t :scroll t :child-gap 8.0
                                   :padding-left 8.0 :padding-right 8.0 :padding-top 8.0 :padding-bottom 8.0))
(defparameter *chip* (padded 12 :width (fixed 110) :align-x :center))
(defparameter *chip-colors* (vector (rgba 90 120 210) (rgba 60 170 140) (rgba 220 140 60) (rgba 170 90 200)))
(defparameter *vitems* (coerce (loop for i below 30 collect (format nil "List item ~d" i)) 'vector))
(defparameter *chips* (coerce (loop for i below 14 collect (format nil "Chip ~d" i)) 'vector))

(defparameter *carousel* (make-layout :width (grow) :height (fixed 130) :clip-x t :scroll t))
(defparameter *slide* (padded 20 :width (percent 1.0) :height (grow) :direction :top-to-bottom :child-gap 6.0
                                 :align-y :center))
(defparameter *slides* #(("One" "Drag or swipe sideways; let go and it settles on the nearest slide.")
                         ("Two" "SCROLL-SETTLED-P says when it stopped moving; then we ease it to a slide.")
                         ("Three" "The dots below jump to a slide (SET-SCROLL-POSITION, a little each frame).")
                         ("Four" "The vertical wheel passes through to the page: this only scrolls sideways.")
                         ("Five" "That's all of them.")))
(defparameter *slide-title* (make-text-config :font (font :ui :weight :bold) :font-size 22 :color *white*))
(defparameter *slide-colors* (vector (rgba 90 120 210) (rgba 60 170 140) (rgba 220 140 60)
                                     (rgba 170 90 200) (rgba 200 80 110)))
(defparameter *dots* (make-layout :child-gap 8.0 :align-y :center))
(defparameter *dot-on* (make-layout :width (fixed 22) :height (fixed 10)))
(defparameter *dot-off* (make-layout :width (fixed 10) :height (fixed 10)))
(defparameter *dot-transition* (make-transition :properties '(:width :background) :duration 0.2))

(defun snap-carousel (ctx state)
  "Before the layout: once the carousel stops moving, ease it onto a slide."
  (multiple-value-bind (x y w h cw ch found dragging) (get-scroll-container-data ctx :carousel)
    (declare (ignore y h cw ch))
    (when (and found (plusp w))
      (when dragging (setf (state-carousel-goal state) nil))
      (when (scroll-settled-p ctx :carousel)
        (let* ((page (or (state-carousel-goal state) (round (- x) w)))
               (target (- (* page w))))
          (if (< (abs (- x target)) 0.5)
              (progn (set-scroll-position ctx :carousel target 0)
                     (setf (state-carousel-goal state) nil))
              (set-scroll-position ctx :carousel (+ x (* 0.25 (- target x))) 0)))))))

(defun scrolling-page (ctx state)
  (with-element (:id :scroll-card :layout *card* :background *white* :corner-radius *round-8*)
    (card-title "Nested scrolling"
                "The coloured strip scrolls sideways inside a list that scrolls up and down. The wheel's vertical part goes to the list even over the strip; its horizontal part (or a sideways drag) goes to the strip.")
    (with-element (:layout *hrow*)
      (when (button ctx :to-top "Top")
        (set-scroll-position ctx :vlist 0 0))
      (when (button ctx :to-bottom "Bottom")
        (multiple-value-bind (x y w h cw ch) (get-scroll-container-data ctx :vlist)
          (declare (ignore x y w cw))
          (set-scroll-position ctx :vlist 0 (- h ch))))
      (text "SET-SCROLL-POSITION, using the content height from GET-SCROLL-CONTAINER-DATA." *small*))
    (with-element (:layout *scroll-split*)
      (with-element (:id :vlist :layout *vlist* :background *soft* :corner-radius *round-5*)
        (dotimes (i (length *vitems*))
          (if (= i 3)
              (with-element (:id :strip :layout *strip* :background *white* :corner-radius *round-5*)
                (dotimes (c (length *chips*))
                  (with-element (:id (idi 'chip c) :layout *chip* :corner-radius *round-5*
                                 :background (svref *chip-colors* (mod c 4)))
                    (text (svref *chips* c) *on-dark*))))
              (with-element (:id (idi 'vitem i) :layout *vitem* :background *white* :corner-radius *round-5*)
                (text (svref *vitems* i) *body*)))))))
  (with-element (:id :carousel-card :layout *card* :background *white* :corner-radius *round-8*)
    (card-title "Snapping carousel" "Drag it sideways and let go.")
    ;; Slides are 100% of the carousel's width each, side by side.
    (with-element (:id :carousel :layout *carousel* :corner-radius *round-8*)
      (dotimes (i (length *slides*))
        (with-element (:id (idi 'slide i) :layout *slide* :background (svref *slide-colors* i))
          (text (first (svref *slides* i)) *slide-title*)
          (text (second (svref *slides* i)) *on-dark*))))
    (multiple-value-bind (x y w) (get-scroll-container-data ctx :carousel)
      (declare (ignore y))
      (let ((current (if (plusp w) (round (- x) w) 0)))
        (with-element (:layout *hrow*)
          (with-element (:id :dots :layout *dots*)
            (dotimes (i (length *slides*))
              (let ((id (idi 'cdot i)))
                (when (clicked-p ctx id) (setf (state-carousel-goal state) i))
                (with-element (:id id :layout (if (= i current) *dot-on* *dot-off*) :corner-radius *round-5*
                               :background (if (= i current) *selected* *line*) :transition *dot-transition*)))))
          (text (cond ((nth-value 7 (get-scroll-container-data ctx :carousel)) "dragging")
                      ((scroll-settled-p ctx :carousel) "settled")
                      (t "coasting"))
                *small*))))))

;;; ------------------------------------------------------------------
;;; Page: Floating
;;; ------------------------------------------------------------------

(defparameter *choices* #("Apples" "Bananas" "Cherries" "Dates"))
(defparameter *dropdown-button* (make-layout :width (fixed 180) :padding-left 12.0 :padding-right 12.0
                                             :padding-top 8.0 :padding-bottom 8.0 :align-y :center))
(defparameter *menu-float* (make-floating :element-point :left-top :parent-point :left-bottom :offset-y 4 :z-index 40))
(defparameter *menu* (padded 4 :width (fixed 180) :direction :top-to-bottom))
(defparameter *menu-item* (padded 8 :width (grow)))
(defun menu-enter (s props) (declare (ignore props)) (decf (state-y s) 8) (washed s 255 255 255))
(defun menu-exit (s props) (declare (ignore props)) (decf (state-y s) 4) (washed s 255 255 255))
(defparameter *menu-transition*
  (make-transition :properties '(:position :overlay) :duration 0.15 :enter #'menu-enter :exit #'menu-exit
                   :interaction :allow))

(defparameter *backdrop-float* (make-floating :attach-to :root :z-index 50))
(defparameter *backdrop* (make-layout :width (grow) :height (grow)))
(defparameter *backdrop-color* (rgba 15 18 30 140))
(defun backdrop-clear (s props) (declare (ignore props)) (setf (state-bg-a s) 0.0) s)
(defparameter *backdrop-transition*
  (make-transition :properties :background :duration 0.2 :enter #'backdrop-clear :exit #'backdrop-clear))
(defparameter *dialog-float* (make-floating :attach-to :root :element-point :center-center
                                            :parent-point :center-center :z-index 51))
(defparameter *dialog* (padded 20 :width (fixed 380) :direction :top-to-bottom :child-gap 12.0))
(defun dialog-enter (s props) (declare (ignore props)) (incf (state-y s) 30) s)
(defun dialog-exit (s props) (declare (ignore props)) (incf (state-y s) 30) s)
(defparameter *dialog-transition*
  (make-transition :properties :position :duration 0.2 :enter #'dialog-enter :exit #'dialog-exit
                   :interaction :allow))

(defparameter *follow-zone* (padded 16 :width (grow) :height (fixed 90) :align-x :center :align-y :center))
(defparameter *follow-float* (make-floating :attach-to :root :z-index 60 :pointer-capture :passthrough))
(defparameter *tip* (make-layout :padding-left 10.0 :padding-right 10.0 :padding-top 6.0 :padding-bottom 6.0))
(defparameter *tip-bg* (rgba 20 22 30 235))
(defparameter *tip-text* (make-text-config :font (font :ui) :font-size 13 :color (rgba 240 242 250)))

(defparameter *badge-list* (make-layout :width (fixed 280) :height (fixed 160) :direction :top-to-bottom
                                        :clip-y t :scroll t))
(defparameter *badge-row* (make-layout :width (grow) :padding-left 10.0 :padding-top 8.0 :padding-bottom 8.0))
(defparameter *badge-float* (make-floating :element-point :right-center :parent-point :right-center
                                           :offset-x -10 :clip-to :attached-parent))
(defparameter *badge* (make-layout :padding-left 8.0 :padding-right 8.0 :padding-top 2.0 :padding-bottom 2.0))
(defparameter *badge-rows* (coerce (loop for i below 12 collect (format nil "Message ~d" i)) 'vector))

(defparameter *desk* (make-layout :width (grow) :height (fixed 230) :clip-x t :clip-y t))
(defparameter *window-float* (make-floating :attach-to :parent :clip-to :attached-parent))
(defparameter *window* (make-layout :width (fixed 220) :direction :top-to-bottom))
(defparameter *window-title* (padded 8 :width (grow) :align-y :center))
(defparameter *window-body* (padded 10 :width (grow) :direction :top-to-bottom :child-gap 4.0))
(defparameter *window-shadow* (make-border :color (rgba 30 34 50 60) :left 1 :right 1 :top 1 :bottom 1))
(defparameter *round-top* (make-corner-radius :top-left 8 :top-right 8))
(defparameter *window-names* #("Window A" "Window B" "Window C"))
(defparameter *window-colors* (vector (rgba 80 110 200) (rgba 60 150 120) (rgba 200 120 60)))

(defun raise-window (state i)
  (let ((order (state-win-order state)))
    (setf (state-win-order state)
          (concatenate 'vector (remove i order) (vector i)))))

(defun floating-page (ctx state)
  ;; Dropdown and dialog
  (with-element (:id :float-card :layout *card* :background *white* :corner-radius *round-8*)
    (card-title "Dropdown and dialog"
                "The menu floats under its button (attached to its parent); the dialog and its backdrop float over the whole window (attached to the root) and capture the pointer.")
    (with-element (:layout *hrow*)
      (with-element (:id :dd-button :layout *dropdown-button* :corner-radius *round-5* :border *thin-border*
                     :background (if (hovered) *row-hover* *white*))
        (text (svref *choices* (state-dropdown-choice state)) *body*)
        (when (state-dropdown-open state)
          (with-element (:id :dd-menu :layout *menu* :floating *menu-float* :background *white*
                         :corner-radius *round-5* :border *thin-border* :transition *menu-transition*)
            (dotimes (i (length *choices*))
              (let ((id (idi 'dd-item i)))
                (when (clicked-p ctx id)
                  (setf (state-dropdown-choice state) i (state-dropdown-open state) nil))
                (with-element (:id id :layout *menu-item* :corner-radius *round-5*
                               :background (when (hovered) *row-hover*))
                  (text (svref *choices* i) *body*)))))))
      (when (clicked-p ctx :dd-button)
        (setf (state-dropdown-open state) (not (state-dropdown-open state))))
      (when (and (state-dropdown-open state) (pointer-pressed-p ctx)
                 (not (pointer-over ctx :dd-button)) (not (pointer-over ctx :dd-menu)))
        (setf (state-dropdown-open state) nil))
      (when (button ctx :open-dialog "Open dialog")
        (setf (state-modal-open state) t))))
  (when (state-modal-open state)
    (with-element (:id :backdrop :layout *backdrop* :floating *backdrop-float* :background *backdrop-color*
                   :transition *backdrop-transition*))
    (with-element (:id :dialog :layout *dialog* :floating *dialog-float* :background *white*
                   :corner-radius *round-12* :transition *dialog-transition*)
      (text "A modal dialog" *h*)
      (text "It floats above everything at z-index 51, over a backdrop at 50. The backdrop captures the pointer, so nothing underneath reacts. Click it, or Close, to dismiss." *body*)
      (with-element (:layout *hrow*)
        (when (button ctx :close-dialog "Close") (setf (state-modal-open state) nil))))
    (when (clicked-p ctx :backdrop) (setf (state-modal-open state) nil)))
  ;; Tooltip following the mouse, and clipped badges
  (with-element (:layout *hrow-top*)
    (with-element (:id :follow-card :layout *card* :background *white* :corner-radius *round-8*)
      (card-title "Follow the pointer" "A floating tooltip at the mouse, moved with :FLOAT-X and :FLOAT-Y each frame. It's :PASSTHROUGH, so it never blocks the zone under it.")
      (with-element (:id :follow-zone :layout *follow-zone* :background (if (hovered) *row-hover* *soft*)
                     :corner-radius *round-5*)
        (text "Move the mouse here" *body*)
        (when (pointer-over ctx :follow-zone)
          (multiple-value-bind (mx my) (pointer-state ctx)
            (with-element (:layout *tip* :floating *follow-float* :float-x (+ mx 14) :float-y (+ my 18)
                           :background *tip-bg* :corner-radius *round-5*)
              (text "Following you" *tip-text*))))))
    (with-element (:id :badge-card :layout *card* :background *white* :corner-radius *round-8*)
      (card-title "Clipped badges" "Each badge floats on its row, clipped to the list (:CLIP-TO :ATTACHED-PARENT). Scroll it.")
      (with-element (:id :badge-list :layout *badge-list* :border *list-border* :corner-radius *round-5*)
        (dotimes (i (length *badge-rows*))
          (with-element (:id (idi 'brow i) :layout *badge-row*)
            (text (svref *badge-rows* i) *body*)
            (when (evenp i)
              (with-element (:layout *badge* :floating *badge-float* :background *red* :corner-radius *round-5*)
                (text "NEW" *on-dark-bold*))))))))
  ;; Draggable windows, floating on a clipped desk
  (with-element (:id :windows-card :layout *card* :background *white* :corner-radius *round-8*)
    (card-title "Windows" "Drag a window by its title bar; clicking one brings it to the front (its :Z-INDEX changes each frame). They float on the desk, attached to it and clipped to it.")
    (with-element (:id :desk :layout *desk* :background *soft* :corner-radius *round-5*)
      (multiple-value-bind (dx dy dw dh) (get-element-data ctx :desk)
        (multiple-value-bind (mx my) (pointer-state ctx)
          (let ((order (state-win-order state)))
            (dotimes (rank 3)
              (let* ((i (svref order rank))
                     (win (idi 'win i)) (title (idi 'win-title i)))
                (when (pressed-p ctx win) (raise-window state i))
                (when (pressed-p ctx title)
                  (setf (state-grab-dx state) (- mx dx (aref (state-win-x state) i))
                        (state-grab-dy state) (- my dy (aref (state-win-y state) i))))
                (when (held-p ctx title)
                  ;; Keep at least the title bar on the desk.
                  (setf (aref (state-win-x state) i)
                        (max 0.0 (min (- dw 220.0) (- mx dx (state-grab-dx state))))
                        (aref (state-win-y state) i)
                        (max 0.0 (min (- dh 32.0) (- my dy (state-grab-dy state))))))
                (with-element (:id win :layout *window* :floating *window-float* :z-index (+ 30 rank)
                               :float-x (aref (state-win-x state) i) :float-y (aref (state-win-y state) i)
                               :background *white* :corner-radius *round-8* :border *window-shadow*)
                  (with-element (:id title :layout *window-title* :background (svref *window-colors* i)
                                 :corner-radius *round-top*)
                    (text (svref *window-names* i) *on-dark-bold*))
                  (with-element (:layout *window-body*)
                    (text (if (= rank 2) "In front." "Click to bring forward.") *body*)))))))))))

;;; ------------------------------------------------------------------
;;; Page: Widgets
;;; ------------------------------------------------------------------

(defparameter *form* (make-layout :width (grow) :direction :top-to-bottom :child-gap 10.0))
(defparameter *label-col* (make-layout :width (fixed 120)))
(defparameter *counts* (coerce (loop for i from 0 to 6 collect (format nil "~d / 6" i)) 'vector))
(defparameter *graph-layout* (make-layout :width (grow) :height (fixed 190)))
(defparameter *readout-float* (make-floating :element-point :center-bottom :parent-point :left-top
                                             :offset-y -6 :z-index 20 :pointer-capture :passthrough))

(defun on-graph-hover (ctx key g)
  "ON-HOVER for the graph: which sample is under the pointer."
  (multiple-value-bind (x y w) (get-element-data ctx key)
    (declare (ignore y))
    (when (plusp w)
      (setf (graph-hover g)
            (max 0 (min (1- +samples+) (floor (* (- (nth-value 0 (pointer-state ctx)) x) +samples+) w)))))))

(defun graph-value (g i)
  "Sample I counted from the oldest."
  (aref (graph-values g) (mod (+ (graph-head g) i) +samples+)))

(defun advance-graph (g dt)
  (unless (graph-paused g)
    (let ((tm (incf (graph-time g) dt)))
      (setf (aref (graph-values g) (graph-head g))
            (+ 0.5 (* 0.28 (sin (* tm 2.1))) (* 0.12 (sin (* tm 7.3))) (* 0.05 (sin (* tm 23.0))))
            (graph-head g) (mod (1+ (graph-head g)) +samples+)))))

;;; The renderer calls this for :CUSTOM commands (see RUN).
(defgeneric draw-custom (data r cmd))
(defmethod draw-custom (data r cmd) (declare (ignore data r cmd)))
(defparameter *bar* (rgba 90 120 210))
(defparameter *bar-hover* (rgba 230 150 40))
(defparameter *grid* (rgba 230 232 240))
(defmethod draw-custom ((g graph) r cmd)
  (let* ((x (render-command-x cmd)) (y (render-command-y cmd))
         (w (render-command-w cmd)) (h (render-command-h cmd))
         (bw (/ w +samples+)))
    (when (render-command-color cmd) (fill-box r x y w h (render-command-color cmd)))
    (loop for k from 1 to 3 do (fill-box r x (+ y (* h (/ k 4))) w 1 *grid*))
    (dotimes (i +samples+)
      (let ((bh (* h (graph-value g i))))
        (fill-box r (+ x (* i bw)) (- (+ y h) bh) (max 1.0 (- bw 1)) bh
                  (if (eql i (graph-hover g)) *bar-hover* *bar*))))))

(defun readout (state g)
  "The hover label's text, remade only when the sample or its value changes."
  (let* ((i (graph-hover g)) (v (graph-value g i)) (key (+ (* i 10000) (round (* v 1000)))))
    (unless (eql key (state-readout-key state))
      (setf (state-readout-key state) key
            (state-readout-text state) (format nil "sample ~d: ~,3f" i v)))
    (state-readout-text state)))

(defun widgets-page (ctx state)
  (let ((ui (ensure-ui ctx state)) (style (state-field-style state)))
    (with-element (:id :form-card :layout *card* :background *white* :corner-radius *round-8*)
      (card-title "Text fields" "Click into a field and type. Selection, word movement, clipboard shortcuts and IME input all work.")
      (with-element (:layout *form*)
        (let (name submitted)
          (with-element (:layout *hrow*)
            (with-element (:layout *label-col*) (text "Name" *body*))
            (multiple-value-bind (text changed enter) (text-field ui :name style :placeholder "Your name")
              (declare (ignore changed))
              (setf name text submitted enter)))
          (with-element (:layout *hrow*)
            (with-element (:layout *label-col*) (text "Password" *body*))
            (text-field ui :password style :password t :placeholder "Shown as *, never copied"))
          (with-element (:layout *hrow*)
            (with-element (:layout *label-col*) (text "Code" *body*))
            (let ((code (text-field ui :code style :max-length 6 :placeholder "At most 6 characters")))
              (text (svref *counts* (length code)) *small*)))
          (with-element (:layout *hrow*)
            (when (or (button ctx :submit "Submit") submitted)
              (setf (state-greeting state)
                    (if (plusp (length name)) (format nil "Hello, ~a!" name) "Please enter a name first.")))
            (text (state-greeting state) *body*)))))
    (let ((g (state-graph state)))
      (when (clicked-p ctx :graph :right) (setf (graph-paused g) (not (graph-paused g))))
      (with-element (:id :graph-card :layout *card* :background *white* :corner-radius *round-8*)
        (card-title "A custom element"
                    (if (graph-paused g)
                        "Paused. Right-click the graph to resume."
                        "Drawn by your own function from a :CUSTOM render command. Hover for a readout (:ON-HOVER); right-click to pause."))
        (with-element (:id :graph :layout *graph-layout* :custom g :background *soft*
                       :on-hover #'on-graph-hover :hover-data g)
          (when (graph-hover g)
            (multiple-value-bind (gx gy gw) (get-element-data ctx :graph)
              (declare (ignore gx gy))
              (let ((sx (* (+ 0.5 (graph-hover g)) (/ gw +samples+)))
                    (sy (* 190 (- 1.0 (graph-value g (graph-hover g))))))
                (with-element (:layout *tip* :floating *readout-float* :float-x sx :float-y sy
                               :background *tip-bg* :corner-radius *round-5*)
                  (text (readout state g) *tip-text*))))))))))

;;; ------------------------------------------------------------------
;;; The frame
;;; ------------------------------------------------------------------

(defparameter *sections* #("Overview" "Layout" "Scrolling" "Floating" "Widgets"))
(defparameter *page-keys* #(:p-overview :p-layout :p-scrolling :p-floating :p-widgets))
(defparameter *tips* #("Text, filtering, animated rows" "Aspect ratio, accordion, sticky header"
                       "Nested axes, jumps, snapping" "Menus, dialogs, tooltips, windows"
                       "Text fields and a custom graph"))
(defparameter *tooltip-float* (make-floating :element-point :left-center :parent-point :right-center
                                             :offset-x 14 :z-index 10 :pointer-capture :passthrough))

(defun key-name (key)
  "A readable name for an element key, for the status line."
  (typecase key
    (symbol (string-downcase (symbol-name key)))
    (cons (format nil "~(~a~) ~d" (first key) (second key)))
    (t "an element without an id")))

(defun status-text (ctx state)
  "\"Pointer over: ...\", naming the topmost element under the pointer;
remade only when that element changes."
  (multiple-value-bind (keys n) (pointer-over-ids ctx)
    ;; The topmost element with an id of its own (text and other unnamed
    ;; elements have automatic fixnum keys).
    (let ((key (loop for i from (1- n) downto 0
                     unless (integerp (svref keys i)) return (svref keys i))))
      (unless (equal key (state-status-key state))
        (setf (state-status-key state) key
              (state-status-text state)
              (if key (format nil "Pointer over: ~a   (~d element~:p under it)" (key-name key) n) "")))
      (state-status-text state))))

(defun ui (ctx w h state)
  (advance-graph (state-graph state) (state-dt state))
  (when (= (state-selected state) 2) (snap-carousel ctx state))
  ;; One clock for everything: the DT FEED-POINTER measured (or was given).
  (with-layout (ctx w h :dt (state-dt state))
    (with-element (:id :app :layout *app*)
      ;; Sidebar
      (with-element (:id :sidebar :layout *sidebar* :background *panel* :corner-radius *round-8*)
        (text "clay-layout" *title*)
        (dotimes (i (length *sections*))
          (let ((key (idi 'nav i)))
            ;; Select on a full click (press and release on the same item).
            (when (clicked-p ctx key) (setf (state-selected state) i))
            (with-element (:id key :layout *nav-item* :corner-radius *round-5* :transition *nav-transition*
                           :background (cond ((= i (state-selected state)) *selected*)
                                             ((held) *selected*)
                                             ((hovered) *hover*)))
              (text (svref *sections* i) *nav*)
              (when (hovered)
                (with-element (:floating *tooltip-float* :layout *tip* :background *tip-bg*
                               :corner-radius *round-5*)
                  (text (svref *tips* i) *tip-text*)))))))
      ;; Page, then the status line
      (with-element (:id :main :layout *main*)
        (let ((page (state-selected state)))
          ;; Each page has its own id, so switching pages makes the old one
          ;; exit and the new one enter.
          (with-element (:id (svref *page-keys* page) :layout (if (zerop page) *page-body-fill* *page-body*)
                         :transition *page-transition*)
            (ecase page
              (0 (overview-page ctx state))
              (1 (layout-page ctx state))
              (2 (scrolling-page ctx state))
              (3 (floating-page ctx state))
              (4 (widgets-page ctx state)))))
        (with-element (:id :status :layout *status*)
          (text (status-text ctx state) *small*)))))
  ;; Set again by :ON-HOVER next frame if the pointer is still over the graph.
  (setf (graph-hover (state-graph state)) nil))

;;; ------------------------------------------------------------------
;;; Input and the window
;;; ------------------------------------------------------------------

(defun sdl-button (n)
  "SDL's button number as a clay-layout button, or NIL for extra buttons."
  (case n (1 :left) (2 :middle) (3 :right)))

(defun feed-pointer (ctx state &optional dt)
  "Hand this frame's mouse input to the layout context (before laying out).
DT, seconds since the last frame, is measured unless given."
  (let* ((now (get-internal-real-time))
         (dt (or dt
                 (if (zerop (state-last-time state))
                     (/ 1.0 60)
                     ;; Bounded: the clock can be coarser than a fast frame,
                     ;; and a zero DT would leave a drag with no fling.
                     (min 0.1 (max 0.001 (float (/ (- now (state-last-time state))
                                                   internal-time-units-per-second))))))))
    (setf (state-last-time state) now
          (state-dt state) (float dt 1.0))
    ;; Buttons come from POINTER-BUTTON-EVENT (see the event loop), so the
    ;; polled argument is NIL.
    (set-pointer-state ctx (state-mouse-x state) (state-mouse-y state) nil)
    ;; One wheel notch is 10 points in Clay; 4 notches' worth feels closer to
    ;; desktop scrolling.
    (update-scroll-containers ctx (* 4 (state-wheel-x state)) (* 4 (state-wheel-y state)) :dt dt)
    (setf (state-wheel-x state) 0 (state-wheel-y state) 0)))

;;; Optional screenshot (also how the demo is tested headlessly).
(defun renderer-name (renderer)
  "The SDL render driver in use, e.g. \"metal\", \"opengl\" or \"software\"."
  (cffi:with-foreign-object (info :uint8 128)        ; SDL_RendererInfo; NAME is its first field
    (cffi:foreign-funcall "SDL_GetRendererInfo" :pointer (autowrap:ptr renderer) :pointer info :int)
    (cffi:foreign-string-to-lisp (cffi:mem-ref info :pointer))))

(cffi:defcfun ("SDL_RenderReadPixels" %render-read-pixels) :int
  (renderer :pointer) (rect :pointer) (format :uint32) (pixels :pointer) (pitch :int))
(cffi:defcfun ("SDL_RWFromFile" %rw-from-file) :pointer (file :string) (mode :string))
(cffi:defcfun ("SDL_SaveBMP_RW" %save-bmp-rw) :int (surface :pointer) (dst :pointer) (freedst :int))

(defun save-screenshot (renderer w h path)
  (let ((surface (sdl2:create-rgb-surface w h 32 :r-mask #x00FF0000 :g-mask #x0000FF00
                                                 :b-mask #x000000FF :a-mask #xFF000000)))
    (%render-read-pixels (autowrap:ptr renderer) (cffi:null-pointer) sdl2:+pixelformat-argb8888+
                         (sdl2:surface-pixels surface) (sdl2:surface-pitch surface))
    (%save-bmp-rw (autowrap:ptr surface) (%rw-from-file (namestring path) "wb") 1)
    (sdl2:free-surface surface)))

(defun custom-dispatch (r cmd)
  (draw-custom (render-command-data cmd) r cmd))

(defun run (&key (width 1100) (height 720) regular-font bold-font (antialias :auto) max-frames screenshot)
  "Open a window and run the demo until it is closed.  REGULAR-FONT and
BOLD-FONT are font file paths (otherwise one is found; see FIND-FONT-FILES).
ANTIALIAS is passed to MAKE-SDL-RENDERER (T, NIL or :AUTO).
MAX-FRAMES stops after that many frames; SCREENSHOT saves the last frame as a
BMP at that path."
  (sdl2:with-init (:video)
    (sdl2-ttf:init)
    (multiple-value-bind (r b) (register-fonts regular-font bold-font)
      (format t "~&Fonts: ~a, ~a~%" (namestring r) (namestring b)))
    (sdl2:with-window (win :title "clay-layout + SDL2" :w width :h height :flags '(:shown :resizable :allow-highdpi))
      (sdl2:with-renderer (renderer win :flags '(:presentvsync))
        (format t "~&Renderer: ~a~%" (renderer-name renderer))
        (let* ((ctx (make-context :measure-fn #'measure-text))
               (r (make-sdl-renderer renderer ctx :antialias antialias :custom-fn #'custom-dispatch))
               (state (make-state))
               (frames 0))
          (unwind-protect
               (sdl2:with-event-loop (:method :poll)
                 (:mousemotion (:x x :y y)
                  (setf (state-mouse-x state) x (state-mouse-y state) y))
                 ;; Keyboard: typed text and editing keys go to the focused field.
                 (:textinput (:text text)
                  (when (state-ui state) (widget-text-input (state-ui state) text)))
                 (:keydown (:keysym keysym)
                  (when (state-ui state) (handle-sdl-key (state-ui state) keysym)))
                 (:mousewheel (:x dx :y dy)
                  (incf (state-wheel-x state) dx)
                  (incf (state-wheel-y state) dy))
                 ;; Button events go straight to the library, which queues
                 ;; them, so even a click shorter than a frame registers.
                 (:mousebuttondown (:button button :x x :y y)
                  (let ((b (sdl-button button)))
                    (when b (pointer-button-event ctx b t x y))))
                 (:mousebuttonup (:button button :x x :y y)
                  (let ((b (sdl-button button)))
                    (when b (pointer-button-event ctx b nil x y))))
                 (:windowevent (:event event)
                  ;; Pointer left the window: nothing is hovered.
                  (when (= event sdl2-ffi:+sdl-windowevent-leave+)
                    (setf (state-mouse-x state) -1 (state-mouse-y state) -1)))
                 (:idle ()
                  (feed-pointer ctx state)
                  ;; Lay out in points; the renderer draws at the display's
                  ;; pixel density (2x on Retina).  Mouse events are in points too.
                  (multiple-value-bind (w h) (update-scale r win)
                    (ui ctx w h state)
                    (sync-sdl-text-input (state-ui state))
                    (sdl2:set-render-draw-color renderer 236 238 244 255)
                    (sdl2:render-clear renderer)
                    (draw r)
                    (when (and screenshot max-frames (= (1+ frames) max-frames))
                      (multiple-value-bind (pw ph) (sdl2:get-renderer-output-size renderer)
                        (save-screenshot renderer pw ph screenshot)))
                    (sdl2:render-present renderer))
                  (when (and max-frames (>= (incf frames) max-frames))
                    (sdl2:push-quit-event)))
                 (:quit () t))
            (destroy-sdl-renderer r)))))
    (sdl2-ttf:quit)))
