# clay-layout API reference

This reference covers the exported symbols of four systems:

| System | Package | What it is |
|---|---|---|
| `clay-layout` | `clay-layout` | the layout engine, a port of [Clay](https://github.com/nicbarker/clay) |
| `clay-layout/sdl2` | `clay-sdl2` | a renderer for SDL2 |
| `clay-layout/widgets` | `clay-widgets` | widgets: a single-line text field |
| `clay-layout/widgets-sdl2` | `clay-widgets-sdl2` | SDL2 keyboard, text input and clipboard for the widgets |

Every entry is taken from the symbol's docstring. Sizes and positions are in layout units, which the SDL renderer treats as points.

## A frame, start to finish

A context needs a measure function, normally the renderer's `measure-text`. This one pretends every character is half the font size wide:

```lisp
(defun measure (string start end tc)
  (declare (ignore string))
  (values (* (- end start) (text-config-font-size tc) 0.5)
          (text-config-font-size tc)))

(defparameter *ctx* (make-context :measure-fn #'measure))
(defparameter *row* (make-layout :width (grow) :padding-left 8.0 :padding-top 8.0
                                 :child-gap 8.0 :align-y :center))
(defparameter *box* (make-layout :width (fixed 40) :height (fixed 40)))
(defparameter *label* (make-text-config :font-size 10))

(with-layout (*ctx* 300 100)
  (with-element (:id :row :layout *row* :background (rgba 230 230 240))
    (with-element (:id :icon :layout *box* :background (rgba 200 60 60)))
    (text "Hello" *label*)))

(do-render-commands (c *ctx*) (print c))
;; #<RENDER-COMMAND :RECTANGLE :ROW 0.0 0.0 300.0 48.0>
;; #<RENDER-COMMAND :RECTANGLE :ICON 8.0 8.0 40.0 40.0>
;; #<RENDER-COMMAND :TEXT 664086574 56.0 23.0 25.0 10.0 "Hello">

(get-element-data *ctx* :icon)   ; => 8.0, 8.0, 40.0, 40.0, T
```

The text element has no id of its own, so it got an automatic key (the large integer). Layouts and text configs are built once with `defparameter` and shared by every frame.

