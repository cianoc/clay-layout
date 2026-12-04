;;;; clay-sdl2.lisp — an SDL2 renderer for clay-layout, using cl-sdl2 and cl-sdl2-ttf
;;;;
;;;; Modelled on Clay's renderers/SDL2/clay_renderer_SDL2.c, with these changes:
;;;;  * one TTF_Font per (face, size) instead of TTF_SetFontSize before every
;;;;    call, which resets SDL_ttf's glyph cache;
;;;;  * text textures are cached (and memoised per render-command slot) instead
;;;;    of being rebuilt every frame;
;;;;  * scissor commands nest (a clip stack, intersected);
;;;;  * rounded rectangles and borders support per-corner radii and unequal
;;;;    border widths, each drawn with one SDL_RenderGeometry call, with
;;;;    anti-aliased (feathered) edges;
;;;;  * overlays are supported, with Clay's semantics: while one is open, every
;;;;    color drawn becomes mix(color, overlay.rgb, overlay.a);
;;;;  * :custom commands go to a function you supply.
;;;; Drawing allocates nothing in steady state: geometry and rectangles go
;;;; through preallocated foreign buffers, and colors are packed fixnums.
;;;;
;;;; Usage:
;;;;   (sdl2-ttf:init)
;;;;   (register-font-file (font :dejavu) "/path/DejaVuSans.ttf")
;;;;   (register-font-file (font :dejavu :weight :bold) "/path/DejaVuSans-Bold.ttf")
;;;;   (let* ((ctx (make-context :measure-fn #'measure-text))
;;;;          (r (make-sdl-renderer sdl-renderer ctx)))
;;;;     ;; each frame (UPDATE-SCALE handles Retina/high-DPI displays; create
;;;;     ;; the window with the :ALLOW-HIGHDPI flag):
;;;;     (multiple-value-bind (w h) (update-scale r window)
;;;;       (with-layout (ctx w h) ...))
;;;;     (sdl2:render-clear sdl-renderer)
;;;;     (draw r)
;;;;     (sdl2:render-present sdl-renderer))
;;;;
;;;; Images: :IMAGE must be an SDL texture (a cl-sdl2 texture or a raw
;;;; pointer); the element's :BACKGROUND, if any, tints it.
;;;; Not supported by SDL_ttf 2 (ignored): letter spacing, OpenType features,
;;;; variable-font weights.

(defpackage :clay-sdl2
  (:use :cl :clay-layout)
  (:documentation "Draws clay-layout render commands with SDL2, through cl-sdl2 and
cl-sdl2-ttf.  Start with MAKE-SDL-RENDERER, REGISTER-FONT-FILE and DRAW.")
  (:export #:register-font-file #:measure-text
           #:make-sdl-renderer #:sdl-renderer #:sdl-renderer-renderer #:sdl-renderer-custom-fn
           #:draw #:destroy-sdl-renderer
           #:draw-color #:fill-box
           #:update-scale #:set-scale #:sdl-renderer-scale))

(in-package :clay-sdl2)

(declaim (optimize (speed 2) (safety 1)))

;;; ------------------------------------------------------------------
;;; Raw SDL calls.  cl-sdl2 has no wrapper for SDL_RenderGeometry, and its
;;; rect wrappers allocate per call, so these go through CFFI directly.
;;; ------------------------------------------------------------------

(cffi:defcfun ("SDL_RenderGeometry" %render-geometry) :int
  (renderer :pointer) (texture :pointer) (vertices :pointer) (num-vertices :int)
  (indices :pointer) (num-indices :int))
(cffi:defcfun ("SDL_RenderFillRectF" %fill-rect-f) :int (renderer :pointer) (rect :pointer))
(cffi:defcfun ("SDL_RenderSetClipRect" %set-clip-rect) :int (renderer :pointer) (rect :pointer))
(cffi:defcfun ("SDL_SetRenderDrawColor" %set-draw-color) :int
  (renderer :pointer) (r :uint8) (g :uint8) (b :uint8) (a :uint8))
(cffi:defcfun ("SDL_SetRenderDrawBlendMode" %set-draw-blend-mode) :int (renderer :pointer) (mode :int))
(cffi:defcfun ("SDL_RenderCopyF" %render-copy-f) :int
  (renderer :pointer) (texture :pointer) (src :pointer) (dst :pointer))
(cffi:defcfun ("SDL_SetTextureColorMod" %set-texture-color-mod) :int
  (texture :pointer) (r :uint8) (g :uint8) (b :uint8))
(cffi:defcfun ("SDL_SetTextureAlphaMod" %set-texture-alpha-mod) :int (texture :pointer) (a :uint8))

(defconstant +blendmode-blend+ 1)
(defconstant +vertex-size+ 20)       ; SDL_Vertex: float x,y; uint8 r,g,b,a; float u,v
(defconstant +max-corner-segments+ 32)
(defconstant +max-outline-points+ (* 4 (1+ +max-corner-segments+)))

(defvar *null* (cffi:null-pointer)
  "One shared null pointer: CFFI:NULL-POINTER boxes a new one per call.")

(declaim (inline raw-pointer))
(defun raw-pointer (x)
  "A CFFI pointer from a cl-sdl2 wrapper object or a raw pointer."
  (if (cffi:pointerp x) x (autowrap:ptr x)))

;;; ------------------------------------------------------------------
;;; Colors, packed as #xRRGGBBAA fixnums
;;; ------------------------------------------------------------------

(deftype rgba ()
  "A color packed into one integer as #xRRGGBBAA, as DRAW-COLOR returns it."
  '(unsigned-byte 32))

(declaim (inline channel pack red green blue alpha))
(defun channel (v) (min 255 (max 0 (round v))))
(defun pack (color)
  (logior (ash (channel (color-r color)) 24) (ash (channel (color-g color)) 16)
          (ash (channel (color-b color)) 8) (channel (color-a color))))
(defun red (p) (ldb (byte 8 24) p))
(defun green (p) (ldb (byte 8 16) p))
(defun blue (p) (ldb (byte 8 8) p))
(defun alpha (p) (ldb (byte 8 0) p))

(defun mix (p o)
  "Clay's overlay: mix(color, overlay.rgb, overlay.a), keeping P's alpha."
  (declare (type rgba p o))
  (let ((a (alpha o)))
    (declare (type (integer 0 255) a))
    (flet ((m (c oc)                    ; (c*(255-a) + oc*a) / 255, rounded, in fixnums
             (declare (type (integer 0 255) c oc))
             (values (floor (+ (* c (- 255 a)) (* oc a) 127) 255))))
      (logior (ash (m (red p) (red o)) 24) (ash (m (green p) (green o)) 16)
              (ash (m (blue p) (blue o)) 8) (alpha p)))))

;;; ------------------------------------------------------------------
;;; Fonts and text measurement
;;; ------------------------------------------------------------------
;;; A clay-layout FONT is a canonical designator; its HANDLE slot holds a FACE:
;;; the font file plus one opened TTF_Font per point size.

(defstruct face
  (path "" :type string)
  (bold nil :type boolean)                      ; draw with SDL_ttf's synthetic bold
  (sizes (make-hash-table) :type hash-table))   ; point size -> sdl2-ttf font

(defun register-font-file (font path &key bold)
  "Use the TrueType or OpenType file at PATH for FONT, e.g.
(font :dejavu :weight :bold), and return FONT.  Signal an error if PATH
doesn't exist.

If BOLD is true, draw and measure the font with SDL_ttf's synthetic bold
style, which thickens every glyph.  Use it when there is no bold file, such
as for macOS's SF Pro, which ships only as a variable font that SDL2_ttf
draws at its regular weight:
  (register-font-file (font :ui :weight :bold) \"/System/Library/Fonts/SFNS.ttf\" :bold t)"
  (let ((file (probe-file path)))
    (unless file
      (error "Font file not found: ~a" (namestring path)))
    (setf (font-handle font) (make-face :path (namestring file) :bold (and bold t))))
  font)

(defun ttf-font (font size)
  "The opened TTF_Font for FONT at SIZE points, opened on first use."
  (let ((face (font-handle font)))
    (unless (face-p face)
      (error "No font file registered for ~a; call REGISTER-FONT-FILE first." font))
    (or (gethash size (face-sizes face))
        (let ((ttf (sdl2-ttf:open-font (face-path face) size)))
          (when (face-bold face)
            ;; TTF_STYLE_BOLD is 1.
            (cffi:foreign-funcall "TTF_SetFontStyle" :pointer (autowrap:ptr ttf) :int 1 :void))
          (setf (gethash size (face-sizes face)) ttf)))))

(defun measure-text (string start end text-config)
  "Return the width and height of STRING from START to END in
TEXT-CONFIG's font and size.  A measure function for MAKE-CONTEXT; the font
must have been given a file with REGISTER-FONT-FILE."
  (let ((ttf (ttf-font (text-config-font text-config) (text-config-font-size text-config)))
        (s (if (and (zerop start) (= end (length string))) string (subseq string start end))))
    (sdl2-ttf:size-utf8 ttf s)))

;;; ------------------------------------------------------------------
;;; The renderer
;;; ------------------------------------------------------------------

(defstruct tex
  (texture nil)                                   ; cl-sdl2 texture
  (ptr nil)                                       ; its raw pointer, unwrapped once
  (w 0.0 :type single-float)
  (h 0.0 :type single-float)
  (generation 0 :type fixnum))

(defstruct (sdl-renderer (:constructor %make-sdl-renderer))
  "Draws a clay-layout context's render commands with an SDL renderer.
SDL-RENDERER-RENDERER is the cl-sdl2 renderer, SDL-RENDERER-SCALE the
device pixels per layout unit, and SDL-RENDERER-CUSTOM-FN the function
called for :CUSTOM commands.  Make one with MAKE-SDL-RENDERER."
  (renderer nil)                     ; the cl-sdl2 renderer
  (ptr nil)                          ; its raw pointer
  (context nil)                      ; the clay-layout context whose commands we draw
  (custom-fn nil)                    ; (lambda (sdl-renderer command)) for :custom
  (generation 0 :type fixnum)
  ;; Text textures: (text start length ttf-font rgba) -> TEX, looked up with a
  ;; reused probe key; plus a memo per render-command slot (see TEXT-TEXTURE).
  (textures (make-hash-table :test 'equal) :type hash-table)
  (probe (list nil 0 0 nil 0) :type cons)
  (memo-key (make-array 256 :initial-element nil) :type simple-vector)
  (memo-tex (make-array 256 :initial-element nil) :type simple-vector)
  ;; Image memo per command slot: last :IMAGE object and its unwrapped pointer.
  (memo-image (make-array 256 :initial-element nil) :type simple-vector)
  (memo-image-ptr (make-array 256 :initial-element nil) :type simple-vector)
  ;; Clip stack: 4 fixnums (x y w h) per level.
  (clips (make-array 64 :element-type 'fixnum) :type (simple-array fixnum (*)))
  (clip-depth 0 :type fixnum)
  ;; Overlay stack: packed colors of the open overlays, outermost first.
  (overlays (make-array 16 :element-type 'fixnum) :type (simple-array fixnum (*)))
  (overlay-depth 0 :type fixnum)
  ;; Preallocated foreign buffers.
  (frect nil)                        ; SDL_FRect: 4 floats
  (rect nil)                         ; SDL_Rect: 4 ints
  (vertices nil)                     ; SDL_Vertex[4 * +max-outline-points+ + 1]
  (indices nil)                      ; int[18 * +max-outline-points+]
  (antialias t :type boolean)        ; feather the edges of rounded shapes
  ;; Device pixels per layout unit (2.0 on a Retina display).  Layout and
  ;; render commands stay in points; SDL_RenderSetScale maps them to pixels,
  ;; and text is rasterised at SIZE * SCALE pixels.  See UPDATE-SCALE.
  (scale 1.0 :type single-float)
  ;; Outline scratch: x,y pairs for the outer and inner outlines, and their
  ;; outward normals (scaled so that offsetting by them moves each edge 1px).
  (outer (make-array (* 2 +max-outline-points+) :element-type 'single-float)
   :type (simple-array single-float (*)))
  (inner (make-array (* 2 +max-outline-points+) :element-type 'single-float)
   :type (simple-array single-float (*)))
  (outer-n (make-array (* 2 +max-outline-points+) :element-type 'single-float)
   :type (simple-array single-float (*)))
  (inner-n (make-array (* 2 +max-outline-points+) :element-type 'single-float)
   :type (simple-array single-float (*))))

(defun make-sdl-renderer (renderer context &key custom-fn (antialias :auto))
  "Return an SDL-RENDERER that draws CONTEXT's render commands with the
cl-sdl2 RENDERER.  CUSTOM-FN, if
given, is called as (CUSTOM-FN sdl-renderer command) for :custom commands;
DRAW-COLOR and FILL-BOX help it apply overlays.  ANTIALIAS feathers the
edges of rounded rectangles and borders: T or NIL, or :AUTO (the default),
which is on except with SDL's software renderer.  Free it with
DESTROY-SDL-RENDERER."
  (let ((r (%make-sdl-renderer
            :renderer renderer :ptr (raw-pointer renderer) :context context :custom-fn custom-fn
            :antialias (and antialias t)
            :frect (cffi:foreign-alloc :float :count 4)
            :rect (cffi:foreign-alloc :int :count 4)
            :vertices (cffi:foreign-alloc :uint8 :count (* +vertex-size+ (1+ (* 4 +max-outline-points+))))
            :indices (cffi:foreign-alloc :int :count (* 18 +max-outline-points+)))))
    (%set-draw-blend-mode (sdl-renderer-ptr r) +blendmode-blend+)
    ;; SDL's software renderer snaps mesh vertices to whole pixels, so a
    ;; sub-pixel feather becomes a visible half-toned line along straight
    ;; edges.  GPU renderers (metal, opengl, direct3d...) interpolate properly.
    (when (and (eq antialias :auto) (string= (renderer-driver-name (sdl-renderer-ptr r)) "software"))
      (setf (sdl-renderer-antialias r) nil))
    r))

(defun renderer-driver-name (ptr)
  "The SDL render driver in use, e.g. \"metal\", \"opengl\" or \"software\"."
  (cffi:with-foreign-object (info :uint8 128)        ; SDL_RendererInfo; NAME is its first field
    (cffi:foreign-funcall "SDL_GetRendererInfo" :pointer ptr :pointer info :int)
    (cffi:foreign-string-to-lisp (cffi:mem-ref info :pointer))))

(defun destroy-sdl-renderer (r)
  "Free R's cached textures and foreign buffers.  The SDL renderer itself
is not destroyed."
  (maphash (lambda (k tex) (declare (ignore k)) (sdl2:destroy-texture (tex-texture tex)))
           (sdl-renderer-textures r))
  (clrhash (sdl-renderer-textures r))
  (fill (sdl-renderer-memo-key r) nil)
  (fill (sdl-renderer-memo-tex r) nil)
  (fill (sdl-renderer-memo-image r) nil)
  (fill (sdl-renderer-memo-image-ptr r) nil)
  (dolist (slot (list (sdl-renderer-frect r) (sdl-renderer-rect r)
                      (sdl-renderer-vertices r) (sdl-renderer-indices r)))
    (when slot (cffi:foreign-free slot)))
  (setf (sdl-renderer-frect r) nil (sdl-renderer-rect r) nil
        (sdl-renderer-vertices r) nil (sdl-renderer-indices r) nil))

(defun draw-color (r color)
  "Return COLOR as a packed #xRRGGBBAA fixnum with any open overlays mixed
in.  For custom drawing functions."
  (let ((p (pack color)))
    (dotimes (i (sdl-renderer-overlay-depth r) p)
      (setf p (mix p (aref (sdl-renderer-overlays r) i))))))

(defun set-draw-color (r p)
  (declare (type rgba p))
  (%set-draw-color (sdl-renderer-ptr r) (red p) (green p) (blue p) (alpha p)))

(defun fill-rect (r x y w h)
  (let ((f (sdl-renderer-frect r)))
    (setf (cffi:mem-aref f :float 0) (float x 1.0) (cffi:mem-aref f :float 1) (float y 1.0)
          (cffi:mem-aref f :float 2) (float w 1.0) (cffi:mem-aref f :float 3) (float h 1.0))
    (%fill-rect-f (sdl-renderer-ptr r) f)))

;;; ------------------------------------------------------------------
;;; High-DPI
;;; ------------------------------------------------------------------

(cffi:defcfun ("SDL_RenderSetScale" %render-set-scale) :int (renderer :pointer) (sx :float) (sy :float))

(defun set-scale (r scale)
  "Draw with SCALE device pixels per layout unit, and return SCALE.
Usually called through UPDATE-SCALE."
  (let ((scale (float scale 1.0)))
    (unless (= scale (sdl-renderer-scale r))
      (setf (sdl-renderer-scale r) scale)
      ;; Text textures are rasterised for one scale; let the memo re-find them.
      (fill (sdl-renderer-memo-key r) nil)
      (fill (sdl-renderer-memo-tex r) nil))
    (%render-set-scale (sdl-renderer-ptr r) scale scale)
    scale))

(defun update-scale (r window)
  "Match the renderer to WINDOW's pixel density and return the window's size
in points, (values width height), which is what to lay out in.  Call once per
frame before WITH-LAYOUT: the density changes when the window moves to
another display.  Create the window with the :ALLOW-HIGHDPI flag."
  (multiple-value-bind (ww wh) (sdl2:get-window-size window)
    (multiple-value-bind (pw ph) (sdl2:get-renderer-output-size (sdl-renderer-renderer r))
      (declare (ignore ph))
      (set-scale r (if (plusp ww) (/ pw ww) 1.0))
      (values ww wh))))

(defun fringe (r)
  "Half the anti-aliasing rim, in layout units: half a device pixel."
  (/ 0.5 (sdl-renderer-scale r)))

(defun fill-box (r x y w h color)
  "Fill the rectangle X, Y, W, H (layout units) with COLOR, mixing in any
open overlays.  For custom drawing functions."
  (set-draw-color r (draw-color r color))
  (fill-rect r x y w h))

;;; ------------------------------------------------------------------
;;; Rounded shapes: outlines and meshes for SDL_RenderGeometry
;;; ------------------------------------------------------------------
;;; An outline is the boundary of a rounded rectangle, clockwise from the
;;; top-left corner's left end: four arcs, each SEGMENTS+1 points.  Both
;;; outlines of a border use the same SEGMENTS per corner, so their points
;;; pair up and the ring between them is a strip of quads.

(defun corner-segments (radius)
  "Segments for a quarter circle of RADIUS: one per ~2px of arc length."
  (if (<= radius 0.0) 0 (min +max-corner-segments+ (max 3 (ceiling (* radius 0.8))))))

(defun write-arc (buf i cx cy rx ry start segments)
  "Write SEGMENTS+1 points of a quarter arc into BUF from point I; returns the
next point index.  Angles are in screen space (y down)."
  (declare (type (simple-array single-float (*)) buf) (fixnum i segments)
           (single-float cx cy rx ry start))
  (if (zerop segments)
      (progn (setf (aref buf (* 2 i)) cx (aref buf (1+ (* 2 i))) cy) (1+ i))
      (let ((step (/ (float pi 1.0) 2 segments)))
        (loop for k from 0 to segments
              for a of-type single-float = (+ start (* k step))
              do (setf (aref buf (* 2 i)) (+ cx (* rx (cos a)))
                       (aref buf (1+ (* 2 i))) (+ cy (* ry (sin a))))
                 (incf i))
        i)))

(defun write-outlines (r x y w h radius border)
  "Fill the OUTER outline of box (X Y W H) with corner radii RADIUS, and, if
BORDER is given, the INNER outline inset by its widths.  Returns the number of
points per outline."
  (declare (single-float x y w h))
  (let* ((max-r (/ (min w h) 2))
         (tl (min (corner-radius-top-left radius) max-r))
         (tr (min (corner-radius-top-right radius) max-r))
         (br (min (corner-radius-bottom-right radius) max-r))
         (bl (min (corner-radius-bottom-left radius) max-r))
         (sc (sdl-renderer-scale r))         ; segments by radius in device pixels
         (s-tl (corner-segments (* tl sc))) (s-tr (corner-segments (* tr sc)))
         (s-br (corner-segments (* br sc))) (s-bl (corner-segments (* bl sc)))
         (o (sdl-renderer-outer r))
         (pi1 (float pi 1.0))
         (n 0))
    (declare (single-float max-r tl tr br bl pi1) (fixnum n))
    (setf n (write-arc o 0 (+ x tl) (+ y tl) tl tl pi1 s-tl))
    (setf n (write-arc o n (- (+ x w) tr) (+ y tr) tr tr (* 1.5 pi1) s-tr))
    (setf n (write-arc o n (- (+ x w) br) (- (+ y h) br) br br 0.0 s-br))
    (setf n (write-arc o n (+ x bl) (- (+ y h) bl) bl bl (* 0.5 pi1) s-bl))
    (when border
      ;; Inner corner: the arc's centre moves in to wherever the border's inner
      ;; edges meet, and its radii shrink by the adjacent widths (to 0, a sharp
      ;; corner, when the border is wider than the radius).
      (let ((wl (border-left border)) (wr (border-right border))
            (wt (border-top border)) (wb (border-bottom border))
            (in (sdl-renderer-inner r))
            (m 0))
        (declare (single-float wl wr wt wb) (fixnum m))
        (flet ((inner-arc (i r0 wx wy start segs right bottom)
                 ;; EX/EY: distance from the box edge to the inner arc's centre.
                 (let* ((ex (max r0 wx)) (ey (max r0 wy))
                        (cx (if right (- (+ x w) ex) (+ x ex)))
                        (cy (if bottom (- (+ y h) ey) (+ y ey))))
                   (write-arc in i cx cy (- ex wx) (- ey wy) start segs))))
          (setf m (inner-arc 0 tl wl wt pi1 s-tl nil nil))
          (setf m (inner-arc m tr wr wt (* 1.5 pi1) s-tr t nil))
          (setf m (inner-arc m br wr wb 0.0 s-br t t))
          (setf m (inner-arc m bl wl wb (* 0.5 pi1) s-bl nil t)))))
    n))

(defun put-vertex (r i x y p)
  (declare (type rgba p))
  (let ((v (sdl-renderer-vertices r)) (off (* i +vertex-size+)))
    (setf (cffi:mem-ref v :float off) x
          (cffi:mem-ref v :float (+ off 4)) y
          (cffi:mem-ref v :uint8 (+ off 8)) (red p)
          (cffi:mem-ref v :uint8 (+ off 9)) (green p)
          (cffi:mem-ref v :uint8 (+ off 10)) (blue p)
          (cffi:mem-ref v :uint8 (+ off 11)) (alpha p)
          (cffi:mem-ref v :float (+ off 12)) 0.0
          (cffi:mem-ref v :float (+ off 16)) 0.0)))

(declaim (inline with-alpha))
(defun with-alpha (p a)
  "P with its alpha replaced by A (0-255)."
  (logior (logand p #xFFFFFF00) a))

(defun radius-p (radius)
  (and radius (or (plusp (corner-radius-top-left radius)) (plusp (corner-radius-top-right radius))
                  (plusp (corner-radius-bottom-left radius)) (plusp (corner-radius-bottom-right radius)))))

;;; Anti-aliasing by feathering (as Dear ImGui and NanoVG do): the solid shape
;;; is pulled in half a device pixel along each point's outward normal, and a
;;; ring of transparent vertices is placed half a device pixel out.  SDL interpolates vertex
;;; colors, so alpha falls from full to zero across one pixel at every edge.
;;; Edges on pixel boundaries stay crisp: the fade lands exactly between pixel
;;; centres.

(defun compute-normals (pts normals n)
  "Outward unit normals for the clockwise outline PTS (N points), averaged at
each point and mitred so that offsetting along them moves each edge by the
same distance.  Coincident points (sharp corners) use their distinct
neighbours."
  (declare (type (simple-array single-float (*)) pts normals) (fixnum n))
  (flet ((px (i) (aref pts (* 2 i))) (py (i) (aref pts (1+ (* 2 i)))))
    (dotimes (i n)
      (let ((prev i) (next i))
        (declare (fixnum prev next))
        ;; nearest distinct neighbours on each side
        (loop for k from 1 below n
              for j = (mod (- i k) n)
              when (> (+ (expt (- (px i) (px j)) 2) (expt (- (py i) (py j)) 2)) 1e-6)
                do (setf prev j) (return))
        (loop for k from 1 below n
              for j = (mod (+ i k) n)
              when (> (+ (expt (- (px i) (px j)) 2) (expt (- (py i) (py j)) 2)) 1e-6)
                do (setf next j) (return))
        (if (or (= prev i) (= next i))
            (setf (aref normals (* 2 i)) 0.0 (aref normals (1+ (* 2 i))) 0.0)
            ;; Clockwise in screen space (y down): edge direction (dx,dy) has
            ;; outward normal (dy,-dx).
            (let* ((ax (- (px i) (px prev))) (ay (- (py i) (py prev)))
                   (bx (- (px next) (px i))) (by (- (py next) (py i)))
                   (la (sqrt (+ (* ax ax) (* ay ay)))) (lb (sqrt (+ (* bx bx) (* by by))))
                   (n1x (/ ay la)) (n1y (/ (- ax) la))
                   (n2x (/ by lb)) (n2y (/ (- bx) lb))
                   (mx (+ n1x n2x)) (my (+ n1y n2y))
                   (lm (sqrt (+ (* mx mx) (* my my)))))
              (declare (single-float ax ay bx by la lb n1x n1y n2x n2y mx my lm))
              (if (< lm 1e-4)
                  (setf mx n1x my n1y)
                  (let ((miter (/ 1.0 (max 0.3 (/ (+ (* mx n1x) (* my n1y)) lm)))))
                    (setf mx (* (/ mx lm) miter) my (* (/ my lm) miter))))
              (setf (aref normals (* 2 i)) mx (aref normals (1+ (* 2 i))) my)))))))

(defun put-indices-strip (idx k a b n)
  "Quads between rings starting at vertex A and vertex B (N points each),
written as triangles from index slot K; returns the next slot."
  (declare (fixnum k a b n))
  (dotimes (i n k)
    (let ((j (mod (1+ i) n)))
      (setf (cffi:mem-aref idx :int k) (+ a i)
            (cffi:mem-aref idx :int (+ k 1)) (+ a j)
            (cffi:mem-aref idx :int (+ k 2)) (+ b j)
            (cffi:mem-aref idx :int (+ k 3)) (+ a i)
            (cffi:mem-aref idx :int (+ k 4)) (+ b j)
            (cffi:mem-aref idx :int (+ k 5)) (+ b i))
      (incf k 6))))

(defun fill-rounded-rect (r x y w h radius p)
  "A triangle fan from the centre (plus, when anti-aliasing, a feathered ring
around it): one geometry call."
  (let* ((n (write-outlines r x y w h radius nil))
         (o (sdl-renderer-outer r))
         (nm (sdl-renderer-outer-n r))
         (aa (sdl-renderer-antialias r))
         (idx (sdl-renderer-indices r))
         (k 0))
    (declare (fixnum n k))
    (when aa (compute-normals o nm n))
    ;; vertex 0: centre; 1..n: solid outline; n+1..2n: transparent fringe
    (put-vertex r 0 (+ x (/ w 2)) (+ y (/ h 2)) p)
    (dotimes (i n)
      (let ((ox (aref o (* 2 i))) (oy (aref o (1+ (* 2 i)))))
        (if aa
            (let ((nx (* (fringe r) (aref nm (* 2 i)))) (ny (* (fringe r) (aref nm (1+ (* 2 i))))))
              (put-vertex r (+ 1 i) (- ox nx) (- oy ny) p)
              (put-vertex r (+ 1 n i) (+ ox nx) (+ oy ny) (with-alpha p 0)))
            (put-vertex r (+ 1 i) ox oy p))))
    (dotimes (i n)
      (setf (cffi:mem-aref idx :int k) 0
            (cffi:mem-aref idx :int (+ k 1)) (+ 1 i)
            (cffi:mem-aref idx :int (+ k 2)) (+ 1 (mod (1+ i) n)))
      (incf k 3))
    (when aa (setf k (put-indices-strip idx k 1 (+ 1 n) n)))
    (%render-geometry (sdl-renderer-ptr r) *null* (sdl-renderer-vertices r)
                      (if aa (+ 1 (* 2 n)) (+ 1 n)) idx k)))

(defun draw-rounded-border (r x y w h radius border p)
  "The ring between the outer and inner outlines (plus, when anti-aliasing,
a feathered fringe on each side): one geometry call."
  (let* ((n (write-outlines r x y w h radius border))
         (o (sdl-renderer-outer r)) (in (sdl-renderer-inner r))
         (idx (sdl-renderer-indices r))
         (aa (sdl-renderer-antialias r)))
    (declare (fixnum n))
    (if (not aa)
        (progn
          (dotimes (i n)
            (put-vertex r i (aref o (* 2 i)) (aref o (1+ (* 2 i))) p)
            (put-vertex r (+ n i) (aref in (* 2 i)) (aref in (1+ (* 2 i))) p))
          (%render-geometry (sdl-renderer-ptr r) *null* (sdl-renderer-vertices r) (* 2 n)
                            idx (put-indices-strip idx 0 0 n n)))
        ;; Rings: [0,n) outer fringe (clear), [n,2n) outer solid,
        ;;        [2n,3n) inner solid, [3n,4n) inner fringe (clear).
        (let ((on (sdl-renderer-outer-n r)) (inn (sdl-renderer-inner-n r)))
          (compute-normals o on n)
          (compute-normals in inn n)
          (dotimes (i n)
            (let* ((ox (aref o (* 2 i))) (oy (aref o (1+ (* 2 i))))
                   (ix (aref in (* 2 i))) (iy (aref in (1+ (* 2 i))))
                   (width (sqrt (+ (expt (- ox ix) 2) (expt (- oy iy) 2)))))
              (declare (single-float ox oy ix iy width))
              (if (< width 0.01)
                  ;; No border on this side: collapse everything, invisibly.
                  (dotimes (ring 4) (put-vertex r (+ (* ring n) i) ox oy (with-alpha p 0)))
                  ;; Pull each solid edge in by up to half a pixel (less for
                  ;; hairlines), and fade hairlines in proportion to width.
                  (let* ((f (fringe r))
                         (half (min f (/ width 2)))
                         (device-width (* width (sdl-renderer-scale r)))
                         (solid (if (>= device-width 1.0) p
                                    (with-alpha p (round (* (alpha p) device-width)))))
                         (onx (aref on (* 2 i))) (ony (aref on (1+ (* 2 i))))
                         (inx (aref inn (* 2 i))) (iny (aref inn (1+ (* 2 i)))))
                    (put-vertex r i (+ ox (* f onx)) (+ oy (* f ony)) (with-alpha p 0))
                    (put-vertex r (+ n i) (- ox (* half onx)) (- oy (* half ony)) solid)
                    (put-vertex r (+ (* 2 n) i) (+ ix (* half inx)) (+ iy (* half iny)) solid)
                    (put-vertex r (+ (* 3 n) i) (- ix (* f inx)) (- iy (* f iny)) (with-alpha p 0))))))
          (let ((k (put-indices-strip idx 0 0 n n)))
            (setf k (put-indices-strip idx k n (* 2 n) n))
            (setf k (put-indices-strip idx k (* 2 n) (* 3 n) n))
            (%render-geometry (sdl-renderer-ptr r) *null* (sdl-renderer-vertices r) (* 4 n) idx k))))))

(defun draw-rectangle (r cmd)
  (let ((p (draw-color r (render-command-color cmd)))
        (radius (render-command-corner-radius cmd)))
    (if (radius-p radius)
        (fill-rounded-rect r (render-command-x cmd) (render-command-y cmd)
                           (render-command-w cmd) (render-command-h cmd) radius p)
        (progn (set-draw-color r p)
               (fill-rect r (render-command-x cmd) (render-command-y cmd)
                          (render-command-w cmd) (render-command-h cmd))))))

(defun draw-border (r cmd)
  (let* ((x (render-command-x cmd)) (y (render-command-y cmd))
         (w (render-command-w cmd)) (h (render-command-h cmd))
         (border (render-command-border cmd))
         (radius (render-command-corner-radius cmd))
         (p (draw-color r (border-color border))))
    (when (and (plusp w) (plusp h))
      (if (not (radius-p radius))
          ;; Square corners: four rectangles inside the box.
          (let ((wl (border-left border)) (wr (border-right border))
                (wt (border-top border)) (wb (border-bottom border)))
            (set-draw-color r p)
            (when (plusp wt) (fill-rect r x y w wt))
            (when (plusp wb) (fill-rect r x (- (+ y h) wb) w wb))
            (when (plusp wl) (fill-rect r x (+ y wt) wl (- h wt wb)))
            (when (plusp wr) (fill-rect r (- (+ x w) wr) (+ y wt) wr (- h wt wb))))
          (draw-rounded-border r x y w h radius border p)))))

;;; ------------------------------------------------------------------
;;; Text
;;; ------------------------------------------------------------------

(defun make-text-texture (r text start length ttf p)
  (let* ((s (subseq text start (+ start length)))
         (surface (sdl2-ttf:render-utf8-blended ttf s (red p) (green p) (blue p) (alpha p)))
         (w (sdl2:surface-width surface))
         (h (sdl2:surface-height surface))
         (texture (sdl2:create-texture-from-surface (sdl-renderer-renderer r) surface)))
    ;; cl-sdl2-ttf attaches a GC finalizer that frees this surface, and
    ;; SDL2:FREE-SURFACE does not cancel it (autowrap:invalidate only marks the
    ;; wrapper invalid), so freeing it ourselves without this would free it a
    ;; second time at the next GC and corrupt the C heap.
    (tg:cancel-finalization surface)
    (sdl2:free-surface surface)
    (make-tex :texture texture :ptr (raw-pointer texture) :w (float w 1.0) :h (float h 1.0))))

(defun grow-memo (r index)
  (let ((n (* 2 (max (1+ index) (length (sdl-renderer-memo-key r))))))
    (setf (sdl-renderer-memo-key r) (replace (make-array n :initial-element nil) (sdl-renderer-memo-key r))
          (sdl-renderer-memo-tex r) (replace (make-array n :initial-element nil) (sdl-renderer-memo-tex r))
          (sdl-renderer-memo-image r) (replace (make-array n :initial-element nil) (sdl-renderer-memo-image r))
          (sdl-renderer-memo-image-ptr r)
          (replace (make-array n :initial-element nil) (sdl-renderer-memo-image-ptr r)))))

(defun text-texture (r cmd index p)
  "The texture for text command CMD (the INDEXth command) in packed color P.
First the memo for this command slot: in a stable UI the same slot draws the
same text every frame, so if text, slice, config and color match, no hashing
is needed.  Then the texture cache, then SDL_ttf."
  (let ((text (render-command-text cmd))
        (start (render-command-text-start cmd))
        (len (render-command-text-length cmd))
        (tc (render-command-text-config cmd)))
    (when (>= index (length (sdl-renderer-memo-key r))) (grow-memo r index))
    (let ((m (svref (sdl-renderer-memo-key r) index))   ; #(text start len config rgba)
          (memo-tex (sdl-renderer-memo-tex r)))
      (if (and m (eq (svref m 0) text) (eql (svref m 1) start) (eql (svref m 2) len)
               (eq (svref m 3) tc) (eql (svref m 4) p)
               (tex-texture (svref memo-tex index)))      ; not destroyed by eviction
          (let ((tex (svref memo-tex index)))
            (setf (tex-generation tex) (sdl-renderer-generation r))
            tex)
          (let* ((ttf (ttf-font (text-config-font tc)      ; rasterise at device resolution
                                (max 1 (round (* (text-config-font-size tc) (sdl-renderer-scale r))))))
                 (probe (sdl-renderer-probe r))
                 (tex (progn (setf (first probe) text (second probe) start (third probe) len
                                   (fourth probe) ttf (fifth probe) p)
                             (gethash probe (sdl-renderer-textures r)))))
            (unless tex
              (setf tex (make-text-texture r text start len ttf p)
                    (gethash (copy-list probe) (sdl-renderer-textures r)) tex))
            (setf (tex-generation tex) (sdl-renderer-generation r))
            (unless m (setf m (setf (svref (sdl-renderer-memo-key r) index) (make-array 5))))
            (setf (svref m 0) text (svref m 1) start (svref m 2) len (svref m 3) tc (svref m 4) p
                  (svref memo-tex index) tex)
            tex)))))

(declaim (inline snap))
(defun snap (r v)
  "V (layout units) rounded to the nearest whole device pixel."
  (let ((scale (sdl-renderer-scale r)))
    (declare (single-float scale))
    (/ (fround (* (the single-float v) scale)) scale)))

(defun draw-text (r cmd index)
  (let* ((tex (text-texture r cmd index (draw-color r (render-command-color cmd))))
         (f (sdl-renderer-frect r)))
    ;; Natural texture size at the command's position (Clay's C renderer
    ;; stretches to the box, which distorts when measurement and rendering
    ;; differ by a pixel).
    ;; Snapped to whole device pixels, so the texture's pixels land 1:1 on the
    ;; screen's.  At a fractional position (e.g. a centred dialog at y = 267.5,
    ;; or anything mid-transition) each screen pixel samples exactly between
    ;; two texels, and backends that round that tie inconsistently (seen
    ;; with Metal) drop or double pixel rows and columns inside glyphs.
    (setf (cffi:mem-aref f :float 0) (snap r (render-command-x cmd))
          (cffi:mem-aref f :float 1) (snap r (render-command-y cmd))
          ;; The texture is in device pixels; the renderer's scale maps layout
          ;; units to pixels, so this draws it 1:1.
          (cffi:mem-aref f :float 2) (/ (tex-w tex) (sdl-renderer-scale r))
          (cffi:mem-aref f :float 3) (/ (tex-h tex) (sdl-renderer-scale r)))
    (%render-copy-f (sdl-renderer-ptr r) (tex-ptr tex) *null* f)))

(defun evict-textures (r)
  "Destroy text textures not drawn for more than two frames."
  (let ((gen (sdl-renderer-generation r))
        (table (sdl-renderer-textures r)))
    (maphash (lambda (k tex)
               (when (> (- gen (tex-generation tex)) 2)
                 (sdl2:destroy-texture (tex-texture tex))
                 (setf (tex-texture tex) nil)        ; the memo checks this
                 (remhash k table)))
             table)))

;;; ------------------------------------------------------------------
;;; Images
;;; ------------------------------------------------------------------

(defun image-pointer (r cmd index)
  "The raw pointer of CMD's image, unwrapped once per command slot (unwrapping
a cl-sdl2 object boxes a new pointer each time)."
  (when (>= index (length (sdl-renderer-memo-image r))) (grow-memo r index))
  (let ((data (render-command-data cmd)))
    (if (eq data (svref (sdl-renderer-memo-image r) index))
        (svref (sdl-renderer-memo-image-ptr r) index)
        (setf (svref (sdl-renderer-memo-image r) index) data
              (svref (sdl-renderer-memo-image-ptr r) index) (raw-pointer data)))))

(defun draw-image (r cmd index)
  (let ((texture (image-pointer r cmd index))
        (tint (render-command-color cmd))
        (f (sdl-renderer-frect r)))
    (setf (cffi:mem-aref f :float 0) (render-command-x cmd) (cffi:mem-aref f :float 1) (render-command-y cmd)
          (cffi:mem-aref f :float 2) (render-command-w cmd) (cffi:mem-aref f :float 3) (render-command-h cmd))
    (when tint
      (let ((p (pack tint)))
        (%set-texture-color-mod texture (red p) (green p) (blue p))
        (%set-texture-alpha-mod texture (alpha p))))
    (%render-copy-f (sdl-renderer-ptr r) texture *null* f)
    (when tint
      (%set-texture-color-mod texture 255 255 255)
      (%set-texture-alpha-mod texture 255))
    ;; Overlays on an image: blend each overlay color over it, which equals
    ;; mix(pixel, overlay.rgb, overlay.a) for opaque pixels.
    (dotimes (i (sdl-renderer-overlay-depth r))
      (set-draw-color r (aref (sdl-renderer-overlays r) i))
      (%fill-rect-f (sdl-renderer-ptr r) f))))

;;; ------------------------------------------------------------------
;;; Clipping and overlays
;;; ------------------------------------------------------------------

(defun apply-clip (r)
  (let ((d (sdl-renderer-clip-depth r)))
    (if (zerop d)
        (%set-clip-rect (sdl-renderer-ptr r) *null*)
        (let ((c (sdl-renderer-clips r)) (rect (sdl-renderer-rect r)) (base (* 4 (1- d))))
          (dotimes (i 4) (setf (cffi:mem-aref rect :int i) (aref c (+ base i))))
          (%set-clip-rect (sdl-renderer-ptr r) rect)))))

(defun push-clip (r cmd)
  "Clip to CMD's box, intersected with the enclosing clip, so clips nest."
  (let* ((d (sdl-renderer-clip-depth r))
         (x0 (floor (render-command-x cmd))) (y0 (floor (render-command-y cmd)))
         (x1 (ceiling (+ (render-command-x cmd) (render-command-w cmd))))
         (y1 (ceiling (+ (render-command-y cmd) (render-command-h cmd)))))
    (when (plusp d)
      (let* ((c (sdl-renderer-clips r)) (b (* 4 (1- d))))
        (setf x0 (max x0 (aref c b)) y0 (max y0 (aref c (+ b 1)))
              x1 (min x1 (+ (aref c b) (aref c (+ b 2))))
              y1 (min y1 (+ (aref c (+ b 1)) (aref c (+ b 3)))))))
    (when (>= (* 4 (1+ d)) (length (sdl-renderer-clips r)))
      (setf (sdl-renderer-clips r)
            (replace (make-array (* 2 (length (sdl-renderer-clips r))) :element-type 'fixnum)
                     (sdl-renderer-clips r))))
    (let ((c (sdl-renderer-clips r)) (b (* 4 d)))
      (setf (aref c b) x0 (aref c (+ b 1)) y0
            (aref c (+ b 2)) (max 0 (- x1 x0)) (aref c (+ b 3)) (max 0 (- y1 y0))))
    (setf (sdl-renderer-clip-depth r) (1+ d))
    (apply-clip r)))

(defun pop-clip (r)
  (when (plusp (sdl-renderer-clip-depth r))
    (decf (sdl-renderer-clip-depth r)))
  (apply-clip r))

(defun push-overlay (r cmd)
  (let ((d (sdl-renderer-overlay-depth r)))
    (when (>= d (length (sdl-renderer-overlays r)))
      (setf (sdl-renderer-overlays r)
            (replace (make-array (* 2 d) :element-type 'fixnum) (sdl-renderer-overlays r))))
    (setf (aref (sdl-renderer-overlays r) d) (pack (render-command-color cmd))
          (sdl-renderer-overlay-depth r) (1+ d))))

(defun pop-overlay (r)
  (when (plusp (sdl-renderer-overlay-depth r))
    (decf (sdl-renderer-overlay-depth r))))

;;; ------------------------------------------------------------------
;;; Drawing a frame
;;; ------------------------------------------------------------------

(defun draw (r)
  "Draw the render commands of R's context's most recent layout.  Call
between SDL_RenderClear and SDL_RenderPresent."
  (incf (sdl-renderer-generation r))
  (setf (sdl-renderer-clip-depth r) 0 (sdl-renderer-overlay-depth r) 0)
  (let ((index 0))
    (declare (fixnum index))
    (do-render-commands (cmd (sdl-renderer-context r))
      (ecase (render-command-type cmd)
        (:rectangle (draw-rectangle r cmd))
        (:border (draw-border r cmd))
        (:text (draw-text r cmd index))
        (:image (draw-image r cmd index))
        (:custom (let ((fn (sdl-renderer-custom-fn r))) (when fn (funcall fn r cmd))))
        (:scissor-start (push-clip r cmd))
        (:scissor-end (pop-clip r))
        (:overlay-start (push-overlay r cmd))
        (:overlay-end (pop-overlay r)))
      (incf index)))
  (when (plusp (sdl-renderer-clip-depth r))
    (setf (sdl-renderer-clip-depth r) 0)
    (apply-clip r))
  (evict-textures r))
