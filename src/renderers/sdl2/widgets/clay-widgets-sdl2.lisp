;;;; clay-widgets-sdl2.lisp — SDL2 input for clay-widgets
;;;;
;;;;   (make-sdl-widgets ctx)                     ; widgets wired to SDL's clipboard
;;;;   ;; event loop:
;;;;   (:textinput (:text text) (widget-text-input ui text))
;;;;   (:keydown (:keysym keysym) (handle-sdl-key ui keysym))
;;;;   ;; once per frame, after laying out:
;;;;   (sync-sdl-text-input ui)                   ; IME on/off + candidate window
;;;;
;;;; Key bindings follow the platform: Ctrl+C/X/V/A and Ctrl+arrows (words) on
;;;; Linux and Windows; Cmd+C/X/V/A, Option+arrows (words) and Cmd+arrows
;;;; (start/end) on macOS.

(defpackage :clay-widgets-sdl2
  (:use :cl :clay-widgets)
  (:documentation "Connects clay-widgets to SDL2: keyboard keys, text input and the
system clipboard.  Start with MAKE-SDL-WIDGETS.")
  (:export #:make-sdl-widgets #:handle-sdl-key #:sync-sdl-text-input
           #:sdl-clipboard-get #:sdl-clipboard-set))

(in-package :clay-widgets-sdl2)

(defun sdl-clipboard-get ()
  "Return the system clipboard's text, or NIL."
  (when (= 1 (sdl2-ffi.functions:sdl-has-clipboard-text))
    (multiple-value-bind (string pointer) (sdl2-ffi.functions:sdl-get-clipboard-text)
      (sdl2-ffi.functions:sdl-free pointer)        ; SDL allocated the copy
      string)))

(defun sdl-clipboard-set (string)
  "Put STRING on the system clipboard."
  (sdl2-ffi.functions:sdl-set-clipboard-text string))

(defun make-sdl-widgets (context)
  "Return widget state for CONTEXT whose copy and paste use the system
clipboard."
  (make-widgets context :clipboard-get #'sdl-clipboard-get :clipboard-set #'sdl-clipboard-set))

(defparameter *mac* (and (member :darwin *features*) t))

(defun key-for (scancode mods)
  "The clay-widgets key (and :SHIFT / :WORD flags) for an SDL scancode
keyword and modifier mask, or NIL.  Split out from HANDLE-SDL-KEY so the
bindings can be tested without SDL events."
  (let* ((shift (sdl2:mod-value-p mods :lshift :rshift))
         (ctrl (sdl2:mod-value-p mods :lctrl :rctrl))
         (alt (sdl2:mod-value-p mods :lalt :ralt))
         (gui (sdl2:mod-value-p mods :lgui :rgui))
         (command (if *mac* gui ctrl))              ; shortcuts
         (word (if *mac* alt ctrl))                 ; word-wise movement and deletion
         (line (and *mac* gui)))                    ; Cmd+arrow: start / end
    (let ((key
            (case scancode
          (:scancode-left (if line :home :left))
          (:scancode-right (if line :end :right))
          (:scancode-home :home)
          (:scancode-end :end)
          (:scancode-backspace :backspace)
          (:scancode-delete :delete)
          ((:scancode-return :scancode-kp-enter) :enter)
          (:scancode-escape :escape)
          (:scancode-a (and command :select-all))
          (:scancode-c (and command :copy))
          (:scancode-x (and command :cut))
          (:scancode-v (and command :paste)))))
      (when key (values key shift (and word (not line)))))))

(defun handle-sdl-key (ui keysym)
  "Apply the SDL key event KEYSYM to the focused text field.  Return true
if the field used it, so the application can ignore it."
  (multiple-value-bind (key shift word) (key-for (sdl2:scancode keysym) (sdl2:mod-value keysym))
    (and key (widget-key ui key :shift shift :word word))))

(defvar *ime-rect* (list nil nil nil nil)
  "The rectangle last given to SDL_SetTextInputRect.")

(defun sync-sdl-text-input (ui)
  "Turn SDL text input, and with it IME composition, on while a text field
has focus and off otherwise, and put the IME candidate window at the caret.
Call once per frame after laying out.  SDL2 starts with text input on, so
the first call turns it off until a field is focused."
  (let ((want (wants-text-input-p ui))
        (on (= 1 (sdl2-ffi.functions:sdl-is-text-input-active))))
    (cond ((and want (not on)) (sdl2:start-text-input))
          ((and (not want) on) (sdl2:stop-text-input) (setf (first *ime-rect*) nil)))
    (when want
      (multiple-value-bind (x y w h) (caret-rect ui)
        (when x
          (let ((x (round x)) (y (round y)) (w (max 1 (round w))) (h (max 1 (round h))))
            ;; Only when it moves: building the SDL_Rect allocates.
            (unless (and (eql x (first *ime-rect*)) (eql y (second *ime-rect*))
                         (eql w (third *ime-rect*)) (eql h (fourth *ime-rect*)))
              (setf (first *ime-rect*) x (second *ime-rect*) y
                    (third *ime-rect*) w (fourth *ime-rect*) h)
              (sdl2:with-rects ((r x y w h))
                (sdl2-ffi.functions:sdl-set-text-input-rect r)))))))))
