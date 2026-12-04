;;;; Generate docs/reference.md, the API reference grouped by topic, from the
;;;; docstrings of the exported symbols.
;;;;
;;;;   sbcl --non-interactive --load docs/generate-reference.lisp
;;;;
;;;; Needs Quicklisp, which fetches trivial-arguments, and the SDL2 and SDL2_ttf
;;;; C libraries, since the SDL systems are documented too.  The text before
;;;; the first package comes from docs/reference-intro.md; edit it there.
;;;;
;;;; The grouping into topics is written out below, so a newly exported symbol
;;;; has to be added to a section by hand.  The script reports any external
;;;; symbol the reference doesn't mention.

(unless (find-package :ql)
  (let ((setup (merge-pathnames "quicklisp/setup.lisp" (user-homedir-pathname))))
    (if (probe-file setup)
        (load setup)
        (error "Quicklisp isn't installed (no ~a). See https://www.quicklisp.org/" setup))))

(defpackage :clay-layout-reference
  (:use :cl))
(in-package :clay-layout-reference)

(defparameter *docs*
  (make-pathname :name nil :type nil :defaults (or *load-truename* *compile-file-truename*)))
(defparameter *intro* (merge-pathnames "reference-intro.md" *docs*))
(defparameter *output* (merge-pathnames "reference.md" *docs*))

;; The project root is the parent of this file's directory.
(push (merge-pathnames "../" *docs*) asdf:*central-registry*)
(funcall (intern "QUICKLOAD" :ql)
         '(:trivial-arguments :clay-layout :clay-layout/sdl2 :clay-layout/widgets :clay-layout/widgets-sdl2))

(defun kind (s)
  (cond ((macro-function s) "macro")
        ((and (fboundp s) (typep (fdefinition s) 'generic-function)) "generic function")
        ((fboundp s) "function")))

;; DEFSTRUCT constructors report every slot (internal ones too) in a form
;; nobody types; give them the lambda lists users call them with.
(defparameter *public-lambda-lists*
  '((clay-layout:make-context . "(make-context &key measure-fn error-fn (culling t))")
    (clay-layout:make-layout . "(make-layout &key width height padding-left padding-right padding-top padding-bottom child-gap direction align-x align-y clip-x clip-y child-offset-x child-offset-y scroll)")
    (clay-layout:make-text-config . "(make-text-config &key font font-size letter-spacing line-height wrap align color)")
    (clay-layout:make-border . "(make-border &key color left right top bottom between-children)")
    (clay-layout:make-corner-radius . "(make-corner-radius &key top-left top-right bottom-left bottom-right)")
    (clay-layout:make-floating . "(make-floating &key attach-to parent-id element-point parent-point offset-x offset-y expand-w expand-h z-index pointer-capture clip-to)")
    (clay-layout:make-transition-state . "(make-transition-state &key x y width height bg-r bg-g bg-b bg-a overlay-r overlay-g overlay-b overlay-a border-r border-g border-b border-a border-left border-right border-top border-bottom border-between)")
    (clay-layout:rgba . "(rgba red green blue &optional (alpha 255))")))

(defun lambda-list-string (s)
  (or (cdr (assoc s *public-lambda-lists*))
      (let ((*print-case* :downcase) (*print-pretty* t) (*print-right-margin* 100000) (*package* (symbol-package s)))
        (format nil "~s" (cons s (trivial-arguments:arglist s))))))

(defun write-doc (out doc)
  "Docstring as Markdown: indented lines become a preformatted block."
  (let ((lines (uiop:split-string doc :separator '(#\Newline))) (in-block nil) (para '()))
    (flet ((flush () (when para (format out "~{~a~^ ~}~%~%" (reverse para)) (setf para '()))))
      (dolist (l lines)
        (let ((indented (and (> (length l) 1) (char= (char l 0) #\Space))))
          (cond ((and indented (not in-block)) (flush) (format out "```text~%~a~%" l) (setf in-block t))
                (indented (format out "~a~%" l))
                (in-block (format out "```~%~%") (setf in-block nil) (if (string= l "") nil (push l para)))
                ((string= l "") (flush))
                (t (push l para)))))
      (when in-block (format out "```~%~%"))
      (flush))))

(defun entry (out s)
  (let ((*package* (symbol-package s)))
    (format out "### `~(~a~)` *~a*~%~%`~a`~%~%" s (kind s) (lambda-list-string s))
    (let ((doc (documentation s 'function)))
      (if doc (write-doc out doc) (format out "*No docstring.*~%~%")))))

(defun struct-entry (out s accessors &optional constructor)
  (format out "### `~(~a~)` *structure*~%~%" s)
  (let ((doc (documentation s 'structure)))
    (when doc (write-doc out doc)))
  (when accessors
    (format out "Accessors: ~{`~(~a~)`~^, ~}.~%~%" accessors))
  (when constructor (entry out constructor)))

(defmacro section (out title intro &body body)
  `(progn (format ,out "## ~a~%~%" ,title) (when ,intro (format ,out "~a~%~%" ,intro)) ,@body))

(defun ext (pkg name) (multiple-value-bind (s st) (find-symbol (string-upcase name) pkg)
                        (assert (eq st :external) () "~a not external in ~a" name pkg) s))
(defmacro e (out pkg &rest names) `(dolist (n ',names) (entry ,out (ext ,pkg n))))
(defun acc (pkg &rest names) (mapcar (lambda (n) (ext pkg n)) names))

;; Every external symbol must appear somewhere: collect what we emit.
(defvar *covered* (make-hash-table))
(defun cover (&rest syms) (dolist (s syms) (setf (gethash s *covered*) t)))

(with-open-file (out *output* :direction :output :if-exists :supersede)
  (format out "~a" (uiop:read-file-string *intro*))
  ;;; ------------------------------------------------------------ clay-layout
  (format out "# Package `clay-layout`~%~%System `clay-layout`. The layout engine: no drawing, no windowing.~%~%")
  (section out "Contexts and frames"
           "A context persists across frames. Each frame, declare the UI inside `with-layout`, then read the render commands it returns."
    (e out :clay-layout "make-context")
    (format out "The accessors `context-measure-fn` and `context-culling` read and set those two options.~%~%")
    (e out :clay-layout "with-layout" "do-render-commands")
    (cover (ext :clay-layout "context-measure-fn") (ext :clay-layout "context-culling")))
  (section out "Declaring elements"
           "Element ids are symbols, `idi` keys or `local-id` markers. An element declared without an id gets an automatic fixnum key."
    (e out :clay-layout "with-element" "text" "idi" "local-id" "local-key"))
  (section out "Layouts and sizing"
           "Sizings describe one axis of an element. Configuration objects (layouts, sizings, colors, borders, corner radii, text configs, floating and transition configs) are meant to be built once and reused every frame. The library never modifies one it was given. Colors and borders have SETF-able slots; setting one changes every element that uses it."
    (e out :clay-layout "make-layout" "fit" "grow" "fixed" "percent"))
  (section out "Colors, borders and corner radii" nil
    (struct-entry out (ext :clay-layout "color") (acc :clay-layout "color-r" "color-g" "color-b" "color-a")
                  (ext :clay-layout "rgba"))
    (struct-entry out (ext :clay-layout "border")
                  (acc :clay-layout "border-color" "border-left" "border-right" "border-top" "border-bottom"
                       "border-between-children")
                  (ext :clay-layout "make-border"))
    (format out "### `corner-radius` *structure*~%~%Accessors: ~{`~(~a~)`~^, ~}.~%~%"
            (acc :clay-layout "corner-radius-top-left" "corner-radius-top-right" "corner-radius-bottom-left"
                 "corner-radius-bottom-right"))
    (e out :clay-layout "make-corner-radius" "corner-radius"))
  (section out "Text and fonts"
           "A font is an identity, not a loaded file: the renderer associates files with fonts (see `register-font-file`) and may keep its own data in `font-handle`."
    (e out :clay-layout "font")
    (format out "Accessors of a font: ~{`~(~a~)`~^, ~}; predicate `font-p`.~%~%"
            (acc :clay-layout "font-family" "font-weight" "font-style" "font-features" "font-handle"))
    (e out :clay-layout "make-text-config")
    (format out "Accessors of a text config: ~{`~(~a~)`~^, ~}.~%~%"
            (acc :clay-layout "text-config-font" "text-config-font-size" "text-config-letter-spacing"
                 "text-config-line-height" "text-config-color"))
    (cover (ext :clay-layout "font-p")))
  (section out "Render commands" nil
    (struct-entry out (ext :clay-layout "render-command")
                  (acc :clay-layout "render-command-type" "render-command-id" "render-command-part"
                       "render-command-x" "render-command-y" "render-command-w" "render-command-h"
                       "render-command-color" "render-command-corner-radius" "render-command-border"
                       "render-command-clip-x" "render-command-clip-y" "render-command-text"
                       "render-command-text-start" "render-command-text-length" "render-command-text-config"
                       "render-command-data" "render-command-user-data" "render-command-z-index")))
  (section out "Element records"
           "Boxes and other facts from the most recent layout, looked up by id. Records of ids not declared in a frame are dropped at the end of it."
    (e out :clay-layout "get-element-data" "find-record")
    (struct-entry out (ext :clay-layout "element-record")
                  (acc :clay-layout "element-record-key" "element-record-x" "element-record-y" "element-record-w"
                       "element-record-h" "element-record-generation" "element-record-appeared-this-frame-p"
                       "element-record-collision-p")))
  (section out "Pointer input"
           "Call `set-pointer-state` once per frame before `with-layout`; feed button events with `pointer-button-event` as they arrive. Queries answer from the previous layout. The `-p` functions take an id; `hovered`, `pressed`, `clicked` and `held` work on the element being declared."
    (e out :clay-layout "set-pointer-state" "pointer-button-event" "pointer-state" "pointer-down-p"
       "pointer-pressed-p" "pointer-released-p" "pointer-over" "pointer-over-ids" "pressed-p" "clicked-p" "held-p"
       "hovered" "pressed" "clicked" "held"))
  (section out "Scrolling"
           "An element whose layout clips and has `:scroll t` is a managed scroll container: the context keeps its position and offsets its children."
    (e out :clay-layout "update-scroll-containers" "get-scroll-container-data" "set-scroll-position"
       "scroll-settled-p"))
  (section out "Floating elements" nil
    (struct-entry out (ext :clay-layout "floating") nil (ext :clay-layout "make-floating")))
  (section out "Transitions"
           "An element declared with `:transition` animates changes to its box, colors and border, and optionally its appearance and disappearance. Give it an explicit id. Handlers are called with an `animation`."
    (e out :clay-layout "make-transition")
    (struct-entry out (ext :clay-layout "transition") nil)
    (struct-entry out (ext :clay-layout "transition-state")
                  (acc :clay-layout "state-x" "state-y" "state-width" "state-height"
                       "state-bg-r" "state-bg-g" "state-bg-b" "state-bg-a"
                       "state-overlay-r" "state-overlay-g" "state-overlay-b" "state-overlay-a"
                       "state-border-r" "state-border-g" "state-border-b" "state-border-a"
                       "state-border-left" "state-border-right" "state-border-top" "state-border-bottom"
                       "state-border-between")
                  (ext :clay-layout "make-transition-state"))
    (struct-entry out (ext :clay-layout "animation")
                  (acc :clay-layout "animation-phase" "animation-initial" "animation-current" "animation-target"
                       "animation-elapsed"))
    (e out :clay-layout "animation-duration" "animates-p" "ease-out" "interpolate-animation"))
  (section out "Drawing on demand"
           "For programs that lay out and draw only when something happens, rather than every frame."
    (e out :clay-layout "animating-p"))
  ;;; ------------------------------------------------------------ clay-sdl2
  (format out "# Package `clay-sdl2`~%~%System `clay-layout/sdl2`. Draws render commands with SDL2 (cl-sdl2, cl-sdl2-ttf).~%~%")
  (section out "The renderer" nil
    (e out :clay-sdl2 "make-sdl-renderer")
    (struct-entry out (ext :clay-sdl2 "sdl-renderer")
                  (acc :clay-sdl2 "sdl-renderer-renderer" "sdl-renderer-scale" "sdl-renderer-custom-fn"))
    (e out :clay-sdl2 "draw" "destroy-sdl-renderer"))
  (section out "Fonts and measurement" nil (e out :clay-sdl2 "register-font-file" "measure-text"))
  (section out "High-DPI displays" nil (e out :clay-sdl2 "update-scale" "set-scale"))
  (section out "Custom drawing" "For the function given as `:custom-fn`." (e out :clay-sdl2 "draw-color" "fill-box"))
  ;;; ------------------------------------------------------------ clay-widgets
  (format out "# Package `clay-widgets`~%~%System `clay-layout/widgets`. Widgets built on clay-layout, independent of the platform.~%~%")
  (section out "Widget state and focus" nil
    (e out :clay-widgets "make-widgets")
    (struct-entry out (ext :clay-widgets "widgets") (acc :clay-widgets "widgets-context" "widgets-focus"))
    (e out :clay-widgets "focus" "blur" "wants-text-input-p" "caret-rect"))
  (section out "Text fields" nil
    (e out :clay-widgets "make-text-field-style")
    (struct-entry out (ext :clay-widgets "text-field-style") nil)
    (e out :clay-widgets "text-field" "text-field-value" "set-text-field-value"))
  (section out "Keyboard input" "Call these from the event loop, between frames." (e out :clay-widgets "widget-text-input" "widget-key"))
  ;;; ------------------------------------------------------------ clay-widgets-sdl2
  (format out "# Package `clay-widgets-sdl2`~%~%System `clay-layout/widgets-sdl2`. Connects clay-widgets to SDL2 keyboard events, text input and the clipboard.~%~%")
  (section out "SDL2 input" nil
    (e out :clay-widgets-sdl2 "make-sdl-widgets" "handle-sdl-key" "sync-sdl-text-input" "sdl-clipboard-get"
       "sdl-clipboard-set")))

;; Coverage check: is every external symbol mentioned in the file?
(let ((text (uiop:read-file-string *output*)) (missing '()))
  (dolist (p '(:clay-layout :clay-sdl2 :clay-widgets :clay-widgets-sdl2))
    (do-external-symbols (s p)
      (unless (search (format nil "`~(~a~)`" s) text)
        (push (format nil "~(~a:~a~)" p s) missing))))
  (format t "~&Wrote ~a~%" *output*)
  (format t "~&Symbols not mentioned: ~:[none~;~:*~{~a~^, ~}~]~%" missing))
