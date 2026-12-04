# Tutorial: a dropdown widget

You'll build a dropdown that looks and behaves like an HTML `<select>`: a white box showing the current choice with an arrow on the right. Clicking it opens a list of options over the rest of the window. The option under the mouse is highlighted, clicking one chooses it, and clicking anywhere else closes the list. The widget is an ordinary Lisp function plus a struct for its state, so a form can use as many as it likes. This one is a shipping form with two.

The widget uses three parts of clay-layout beyond plain boxes and text:

- custom drawing, for the arrow
- floating elements, for a list that covers the content below instead of pushing it down
- element ids that are unique within one widget, so that two dropdowns don't clash

It assumes you can open a window with the SDL renderer and handle a click. The [task list tutorial](tutorial.md) covers both. You need the same setup: SDL2, SDL2_ttf and clay-layout where ASDF or Quicklisp can find it.

## Setup

```lisp
(ql:quickload "clay-layout/sdl2")

(defpackage :select-tutorial
  (:use :cl :clay-layout :clay-sdl2))

(in-package :select-tutorial)
```

The fonts are SF Pro on macOS and DejaVu Sans elsewhere; the [task list tutorial](tutorial.md) explains the choice, and how to use SF Pro's real bold if you install it from Apple.

```lisp
(defparameter *regular-file*
  #+darwin "/System/Library/Fonts/SFNS.ttf"
  #-darwin "/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf")
(defparameter *bold-file*
  #+darwin "/System/Library/Fonts/SFNS.ttf"
  #-darwin "/usr/share/fonts/truetype/dejavu/DejaVuSans-Bold.ttf")
```

The window code is the one from the task list tutorial with one addition: `make-sdl-renderer` gets a `:custom-fn`. The renderer draws boxes, borders and text itself. For any element declared with `:custom`, it calls this function instead, with the element's box. Passing the symbol `'draw-custom` rather than `#'draw-custom` means the renderer calls whatever definition `draw-custom` has at the time, so you can redefine it while the window is open.

```lisp
(defun frame (ctx r window)
  (multiple-value-bind (width height) (update-scale r window)
    (ui ctx width height))
  (let ((renderer (sdl-renderer-renderer r)))
    (sdl2:set-render-draw-color renderer 255 255 255 255)
    (sdl2:render-clear renderer)
    (draw r)
    (sdl2:render-present renderer)))

(defun run ()
  (sdl2:with-init (:video)
    (sdl2-ttf:init)
    (register-font-file (font :ui) *regular-file*)
    (register-font-file (font :ui :weight :bold) *bold-file*
                        :bold (equal *bold-file* *regular-file*))
    (sdl2:with-window (window :title "Shipping" :w 460 :h 340
                              :flags '(:shown :resizable :allow-highdpi))
      (sdl2:with-renderer (renderer window :flags '(:presentvsync))
        (let* ((ctx (make-context :measure-fn #'measure-text))
               (r (make-sdl-renderer renderer ctx :custom-fn 'draw-custom))
               (mouse-x -1)
               (mouse-y -1))
          (unwind-protect
               (sdl2:with-event-loop (:method :poll)
                 (:mousemotion (:x x :y y)
                  (setf mouse-x x mouse-y y))
                 (:mousebuttondown (:button button :x x :y y)
                  (when (= button 1) (pointer-button-event ctx :left t x y)))
                 (:mousebuttonup (:button button :x x :y y)
                  (when (= button 1) (pointer-button-event ctx :left nil x y)))
                 (:idle ()
                  (set-pointer-state ctx mouse-x mouse-y nil)
                  (frame ctx r window))
                 (:quit () t))
            (destroy-sdl-renderer r)))))
    (sdl2-ttf:quit)))
```

On macOS, start it with `(sdl2:make-this-thread-main #'run)` if the window doesn't appear.

## Draw the arrow

A custom function receives the SDL renderer and a render command. The command's `render-command-data` is whatever you passed as `:custom`, here the keyword `:arrow`. `render-command-x`, `-y`, `-w` and `-h` give the box in layout units, and `render-command-color` is the element's `:background`, which a custom element doesn't draw itself.

The arrow is a triangle pointing down, filled one row at a time with `fill-box`. Each row is one device pixel tall: `sdl-renderer-scale` is the number of device pixels per layout unit, 1 on most displays and 2 on a Retina one, so the edges stay smooth at either density.

```lisp
(defun draw-arrow (r cmd)
  (let* ((x (render-command-x cmd))
         (y (render-command-y cmd))
         (w (render-command-w cmd))
         (h (render-command-h cmd))
         (row-height (/ 1.0 (sdl-renderer-scale r))))
    (loop for top from 0.0 below h by row-height
          for inset = (* (/ top h) (/ w 2))
          do (fill-box r (+ x inset) (+ y top) (- w inset inset) row-height
                       (render-command-color cmd)))))

(defun draw-custom (r cmd)
  (case (render-command-data cmd)
    (:arrow (draw-arrow r cmd))))
```

`fill-box` also applies any `:overlay` color of an enclosing element, so custom drawing tints along with everything else.

## Show the closed box

A dropdown's state is its options, which one is chosen and whether the list is open. Each dropdown also has an id, which names its box and is the base for the ids of its parts:

```lisp
(defstruct select
  id
  options
  (selected 0)
  (open nil))

(defun select-value (s)
  (nth (select-selected s) (select-options s)))
```

The styles follow the default look of a `<select>` in a browser: a white box with a thin grey border and slightly rounded corners, turning blue under the mouse or while open. The text config uses `:wrap :none` so the label keeps its full width instead of wrapping:

```lisp
(defparameter *box-layout*
  (make-layout :width (fixed 220) :child-gap 8.0 :align-y :center
               :padding-left 8.0 :padding-right 8.0 :padding-top 5.0 :padding-bottom 5.0))
(defparameter *box-border*
  (make-border :color (rgba 118 118 118) :left 1 :right 1 :top 1 :bottom 1))
(defparameter *box-border-active*
  (make-border :color (rgba 16 98 210) :left 2 :right 2 :top 2 :bottom 2))
(defparameter *spacer* (make-layout :width (grow)))
(defparameter *arrow-layout* (make-layout :width (fixed 10) :height (fixed 5)))

(defparameter *option-text*
  (make-text-config :font (font :ui) :font-size 14 :wrap :none :color (rgba 20 20 20)))
```

The box holds the chosen option, a spacer that takes the remaining width, and the arrow. The arrow element has a fixed size, a `:custom` value and a `:background`, which becomes the color `draw-arrow` fills with:

```lisp
(defun select-box (s)
  (with-element (:id (select-id s) :layout *box-layout* :background (rgba 255 255 255)
                 :corner-radius (corner-radius 4)
                 :border (if (or (select-open s) (hovered)) *box-border-active* *box-border*))
    (text (select-value s) *option-text*)
    (with-element (:layout *spacer*))
    (with-element (:layout *arrow-layout* :custom :arrow :background (rgba 60 60 60)))))
```

The form puts a label above each dropdown and a line at the bottom that reports the choices:

```lisp
(defparameter *page*
  (make-layout :width (grow) :height (grow) :direction :top-to-bottom :child-gap 14.0
               :padding-left 24.0 :padding-right 24.0 :padding-top 24.0 :padding-bottom 24.0))
(defparameter *field* (make-layout :direction :top-to-bottom :child-gap 4.0))
(defparameter *heading*
  (make-text-config :font (font :ui :weight :bold) :font-size 20 :color (rgba 30 32 40)))
(defparameter *label*
  (make-text-config :font (font :ui) :font-size 13 :color (rgba 80 84 95)))

(defparameter *country*
  (make-select :id :country
               :options '("United States" "Canada" "Mexico" "United Kingdom" "Germany" "Japan")))
(defparameter *speed*
  (make-select :id :speed
               :options '("Standard (5-7 days)" "Express (2 days)" "Overnight")))

(defun field (label s)
  (with-element (:layout *field*)
    (text label *label*)
    (select-box s)))

(defun ui (ctx width height)
  (with-layout (ctx width height)
    (with-element (:id :page :layout *page* :background (rgba 244 245 248))
      (text "Shipping" *heading*)
      (field "Country" *country*)
      (field "Delivery" *speed*)
      (text (format nil "Ship to ~a, ~a." (select-value *country*) (select-value *speed*))
            *label*))))
```

```
SELECT-TUTORIAL> (run)
```

![Two closed dropdowns](tutorial-dropdown-1.png)

The mouse is over the Country box, so it has the blue border.

## Open the list

Clicking the box toggles `select-open`. While it is open, the widget declares one element per option. The option under the mouse is blue with white text, and the chosen one is light grey, as in a browser. Each option's id is `(idi (select-id s) i)`, so the options of the Country dropdown are `(:country 0)` to `(:country 5)` and can't clash with the Delivery dropdown's.

```lisp
(defparameter *list-layout* (make-layout :width (fixed 220) :direction :top-to-bottom
                                         :padding-top 2.0 :padding-bottom 2.0))
(defparameter *list-border*
  (make-border :color (rgba 118 118 118) :left 1 :right 1 :top 1 :bottom 1))
(defparameter *option-layout*
  (make-layout :width (grow) :padding-left 8.0 :padding-right 8.0
               :padding-top 4.0 :padding-bottom 4.0))
(defparameter *option-text-active*
  (make-text-config :font (font :ui) :font-size 14 :wrap :none :color (rgba 255 255 255)))

(defun option-list (s)
  (with-element (:id (local-id 'options) :layout *list-layout*
                 :background (rgba 255 255 255) :border *list-border*)
    (loop for option in (select-options s)
          for i from 0
          do (with-element (:id (idi (select-id s) i) :layout *option-layout*
                            :background (cond ((hovered) (rgba 16 98 210))
                                              ((= i (select-selected s)) (rgba 225 228 235))))
               (text option (if (hovered) *option-text-active* *option-text*))))))

(defun select-box (s)
  (with-element (:id (select-id s) :layout *box-layout* :background (rgba 255 255 255)
                 :corner-radius (corner-radius 4)
                 :border (if (or (select-open s) (hovered)) *box-border-active* *box-border*))
    (when (clicked)
      (setf (select-open s) (not (select-open s))))
    (text (select-value s) *option-text*)
    (with-element (:layout *spacer*))
    (with-element (:layout *arrow-layout* :custom :arrow :background (rgba 60 60 60))))
  (when (select-open s)
    (option-list s)))
```

The list's own id is `(local-id 'options)`. A local id is unique only within its parent, so every dropdown can call its list `options`; the next section uses it to ask whether the mouse is over the list. A `:background` of `nil` draws nothing, which is what the options that are neither hovered nor chosen get.

```
SELECT-TUTORIAL> (run)
```

Click the Country box:

![The list pushes the form down](tutorial-dropdown-2.png)

The list is declared after the box, inside the field, so the layout makes room for it and everything below moves down. Click the box again to close the list, and close the window.

A menu should cover the content instead. That is what a floating element does: `:floating` takes the element out of its parent's layout and places it relative to another element, drawn above the rest. This config puts the list's top-left corner at the bottom-left corner of its parent, 2 points lower. The `:z-index` above 0 puts it in front of the main tree:

```lisp
(defparameter *below*
  (make-floating :attach-to :parent :element-point :left-top :parent-point :left-bottom
                 :offset-y 2 :z-index 10))
```

The list now goes inside the box, so that the box is its parent, and gets `:floating *below*`:

```lisp
(defun option-list (s)
  (with-element (:id (local-id 'options) :layout *list-layout* :floating *below*
                 :background (rgba 255 255 255) :border *list-border*)
    (loop for option in (select-options s)
          for i from 0
          do (with-element (:id (idi (select-id s) i) :layout *option-layout*
                            :background (cond ((hovered) (rgba 16 98 210))
                                              ((= i (select-selected s)) (rgba 225 228 235))))
               (text option (if (hovered) *option-text-active* *option-text*))))))

(defun select-box (s)
  (with-element (:id (select-id s) :layout *box-layout* :background (rgba 255 255 255)
                 :corner-radius (corner-radius 4)
                 :border (if (or (select-open s) (hovered)) *box-border-active* *box-border*))
    (when (clicked)
      (setf (select-open s) (not (select-open s))))
    (text (select-value s) *option-text*)
    (with-element (:layout *spacer*))
    (with-element (:layout *arrow-layout* :custom :arrow :background (rgba 60 60 60)))
    (when (select-open s)
      (option-list s))))
```

```
SELECT-TUTORIAL> (run)
```

Click the Country box and move the mouse over "Canada":

![The list floating over the form](tutorial-dropdown-3.png)

The form stays where it was, and the list covers the Delivery field. Clicking an option doesn't do anything yet. Click the box to close the list and close the window.

## Choose an option

Two things are missing: clicking an option should choose it and close the list, and a press anywhere outside the dropdown should close the list without choosing anything.

Choosing is a `clicked` test in each option's body. Closing from outside needs the context, so `select-box` now takes it as an argument. A press is outside when the left button went down this frame (`pointer-pressed-p`) and the pointer is over neither the box nor the list. The list is a separate tree from the box, so the pointer being over the list doesn't count as being over the box, and both have to be checked. `local-key` turns the list's local id back into a key that `pointer-over` accepts:

```lisp
(defun option-list (s)
  (with-element (:id (local-id 'options) :layout *list-layout* :floating *below*
                 :background (rgba 255 255 255) :border *list-border*)
    (loop for option in (select-options s)
          for i from 0
          do (with-element (:id (idi (select-id s) i) :layout *option-layout*
                            :background (cond ((hovered) (rgba 16 98 210))
                                              ((= i (select-selected s)) (rgba 225 228 235))))
               (when (clicked)
                 (setf (select-selected s) i
                       (select-open s) nil))
               (text option (if (hovered) *option-text-active* *option-text*))))))

(defun select-box (ctx s)
  (when (and (select-open s)
             (pointer-pressed-p ctx)
             (not (pointer-over ctx (select-id s)))
             (not (pointer-over ctx (local-key ctx (select-id s) 'options))))
    (setf (select-open s) nil))
  (with-element (:id (select-id s) :layout *box-layout* :background (rgba 255 255 255)
                 :corner-radius (corner-radius 4)
                 :border (if (or (select-open s) (hovered)) *box-border-active* *box-border*))
    (when (clicked)
      (setf (select-open s) (not (select-open s))))
    (text (select-value s) *option-text*)
    (with-element (:layout *spacer*))
    (with-element (:layout *arrow-layout* :custom :arrow :background (rgba 60 60 60)))
    (when (select-open s)
      (option-list s))))

(defun field (ctx label s)
  (with-element (:layout *field*)
    (text label *label*)
    (select-box ctx s)))

(defun ui (ctx width height)
  (with-layout (ctx width height)
    (with-element (:id :page :layout *page* :background (rgba 244 245 248))
      (text "Shipping" *heading*)
      (field ctx "Country" *country*)
      (field ctx "Delivery" *speed*)
      (text (format nil "Ship to ~a, ~a." (select-value *country*) (select-value *speed*))
            *label*))))
```

Closing on the press rather than the release matches browsers: the list is gone as soon as the button goes down elsewhere.

```
SELECT-TUTORIAL> (run)
```

Choose "Canada" from the Country list, then open the Delivery list and point at "Express (2 days)":

![Canada chosen, the Delivery list open](tutorial-dropdown-4.png)

Two behaviors come from the library rather than from the widget's code:

- With the Country list open over the Delivery box, clicking "Canada" doesn't also open the Delivery dropdown. A floating element captures the pointer by default (`:pointer-capture :capture`): where its tree is hit, elements underneath get no hover or click.
- Opening one dropdown closes the other. With the Delivery list open, a press on the Country box is outside the Delivery dropdown, so the Delivery list's outside test closes it on the same frame as the Country box's click opens its own list.

## Where to go next

The [API reference](../docs/reference.md) covers what this tutorial left out:

- Keyboard control: track a highlighted index in the struct and change it from SDL `:keydown` events in `run` (arrow keys, Return, Escape), as a browser does once a `<select>` has focus. The `clay-layout/widgets` system shows the focus handling for its text field.
- Long lists: give `*list-layout*` a maximum height with `(fit :max 200)`, add `:clip-y t :scroll t`, and call `update-scroll-containers` each frame so the list scrolls with the wheel.
- Opening upwards near the bottom of the window: compare the box's position from `get-element-data` with the window height, and pick a config that attaches the list's `:left-bottom` to the box's `:left-top`.
- An opening animation: `:transition` with `make-transition` and an `:enter` function can fade or slide the list in.
- Other custom drawing: `draw-custom` can dispatch on any object, such as a struct holding a graph's data. The demo's Widgets page draws a bar chart this way.
