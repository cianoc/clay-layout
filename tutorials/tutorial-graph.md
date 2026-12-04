# Tutorial: a line graph that draws itself

You'll build a line graph widget: a plot with an x and a y axis, grid lines, tick labels and a line through the data points. The plot is a custom element. clay-layout decides where it goes and how big it is, and your own function draws it with SDL calls. The widget also has a minimum size: the axes get the room their labels need, the plot never gets smaller than a size you choose, and the whole graph stops shrinking at the sum of the two.

The tutorial assumes you can open a window with the SDL renderer; the [task list tutorial](tutorial.md) covers that. The [dropdown tutorial](tutorial-dropdown.md) uses a small custom element for an arrow. This one goes further.

## Setup

```lisp
(ql:quickload "clay-layout/sdl2")

(defpackage :graph
  (:use :cl :clay-layout :clay-sdl2))

(in-package :graph)

(defparameter *regular-file*
  #+darwin "/System/Library/Fonts/SFNS.ttf"
  #-darwin "/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf")
(defparameter *bold-file*
  #+darwin "/System/Library/Fonts/SFNS.ttf"
  #-darwin "/usr/share/fonts/truetype/dejavu/DejaVuSans-Bold.ttf")
```

On macOS this uses SF Pro, the system font. macOS has it only as one variable font file containing every weight, and SDL2_ttf draws such a file at its regular weight, so both variables name the same file. When they do, `run` registers the bold font with `:bold t`, which has the renderer thicken the glyphs itself; the [task list tutorial](tutorial.md) explains how to use SF Pro's real bold instead, if you install it from Apple. Elsewhere it uses DejaVu Sans; point the variables at another regular and bold pair if you don't have it.

The window code is the usual one, with a `:custom-fn` for the renderer. It doesn't track the mouse, since the graph doesn't respond to it.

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
    (sdl2:with-window (window :title "Visitors" :w 560 :h 380
                              :flags '(:shown :resizable :allow-highdpi))
      (sdl2:with-renderer (renderer window :flags '(:presentvsync))
        (let* ((ctx (make-context :measure-fn #'measure-text))
               (r (make-sdl-renderer renderer ctx :custom-fn 'draw-custom)))
          (unwind-protect
               (sdl2:with-event-loop (:method :poll)
                 (:idle () (frame ctx r window))
                 (:quit () t))
            (destroy-sdl-renderer r)))))
    (sdl2-ttf:quit)))
```

On macOS, start it with `(sdl2:make-this-thread-main #'run)` if the window doesn't appear.

## Place a custom element

A graph is its data: one value per label on the x axis, and the top of the y axis with the step between its ticks.

```lisp
(defstruct graph
  values
  x-labels
  (y-max 400)
  (y-step 100)
  (color (rgba 40 110 220)))

(defparameter *visitors*
  (make-graph :values '(120 180 150 260 310 220 340)
              :x-labels '("Mon" "Tue" "Wed" "Thu" "Fri" "Sat" "Sun")))
```

An element declared with `:custom` gets a box like any other element, but the renderer doesn't draw it. Instead the render command for it, with the box and the `:custom` value, goes to the `:custom-fn`. Passing the graph struct itself as the `:custom` value means the drawing function receives the data along with the box.

The first version of the drawing function fills the box with the element's `:background`, which reaches a custom element's command as its color, and draws the two axes as 1-point-wide boxes along the left and bottom edges. `fill-box` takes layout units: the renderer has already set SDL's scale to the display's pixel density, so a box of 1 point is 2 pixels on a Retina screen.

```lisp
(defparameter *axis-color* (rgba 90 94 105))

(defun draw-graph (r cmd graph)
  (declare (ignore graph))
  (let ((x (render-command-x cmd))
        (y (render-command-y cmd))
        (w (render-command-w cmd))
        (h (render-command-h cmd)))
    (fill-box r x y w h (render-command-color cmd))
    (fill-box r x y 1 h *axis-color*)
    (fill-box r x (+ y h -1) w 1 *axis-color*)))

(defun draw-custom (r cmd)
  (let ((data (render-command-data cmd)))
    (typecase data
      (graph (draw-graph r cmd data)))))
```

`draw-custom` dispatches on the type of the `:custom` value, so one renderer can draw any number of kinds of custom element.

The page has a title and a white card, and the plot fills the card:

```lisp
(defparameter *page*
  (make-layout :width (grow) :height (grow) :direction :top-to-bottom :child-gap 12.0
               :padding-left 20.0 :padding-right 20.0 :padding-top 20.0 :padding-bottom 20.0))
(defparameter *card*
  (make-layout :width (grow) :height (grow)
               :padding-left 16.0 :padding-right 16.0 :padding-top 16.0 :padding-bottom 16.0))
(defparameter *plot* (make-layout :width (grow) :height (grow)))
(defparameter *heading*
  (make-text-config :font (font :ui :weight :bold) :font-size 18 :color (rgba 30 32 40)))

(defun graph-view (graph)
  (with-element (:layout *plot* :custom graph :background (rgba 255 255 255))))

(defun ui (ctx width height)
  (with-layout (ctx width height)
    (with-element (:id :page :layout *page* :background (rgba 244 245 248))
      (text "Visitors this week" *heading*)
      (with-element (:id :card :layout *card* :background (rgba 255 255 255)
                     :corner-radius (corner-radius 8))
        (graph-view *visitors*)))))
```

```
GRAPH> (run)
```

![The empty plot with its two axes](tutorial-graph-1.png)

Resize the window and the axes follow the card. Close the window.

## Draw the data

Each value becomes a point. The points are spread evenly across the plot, but not right up to its edges: the first and last points sit half an x-axis label slot in from the left and right, and the top and bottom of the y range sit half a y-axis label slot in from the top and bottom. The next section puts the labels in slots of exactly these sizes, so each label lines up with its point or grid line.

```lisp
(defparameter *x-slot* 40.0)
(defparameter *y-slot* 16.0)

(defun point-x (graph i x w)
  (+ x (/ *x-slot* 2)
     (* i (/ (- w *x-slot*) (1- (length (graph-values graph)))))))

(defun value-y (graph value y h)
  (+ y (/ *y-slot* 2)
     (* (- 1 (/ value (graph-y-max graph))) (- h *y-slot*))))
```

The renderer has no function for lines, so the graph calls SDL directly. cl-sdl2's `render-draw-line` takes whole numbers, which would round every point to a whole layout unit. `SDL_RenderDrawLineF` takes floats, and CFFI can call it:

```lisp
(cffi:defcfun ("SDL_RenderDrawLineF" render-draw-line-f) :int
  (renderer :pointer) (x1 :float) (y1 :float) (x2 :float) (y2 :float))

(defun draw-line (r x1 y1 x2 y2 color)
  (let ((p (draw-color r color))
        (renderer (sdl-renderer-renderer r)))
    (sdl2:set-render-draw-color renderer (ldb (byte 8 24) p) (ldb (byte 8 16) p)
                                (ldb (byte 8 8) p) (ldb (byte 8 0) p))
    (render-draw-line-f (autowrap:ptr renderer)
                        (float x1 1.0) (float y1 1.0) (float x2 1.0) (float y2 1.0))))
```

`draw-color` returns the color packed into one integer, `#xRRGGBBAA`, with any `:overlay` of an enclosing element already mixed in, so the line dims along with everything else when, say, a dialog's backdrop covers it. `autowrap:ptr` gets the raw `SDL_Renderer` pointer out of cl-sdl2's wrapper.

`draw-graph` now draws a light grid line at each y tick, the axes over it, the line through the points, and a small square on each point. SDL draws lines one pixel wide, which is faint on a chart, so each segment is drawn twice, the second time one device pixel lower:

```lisp
(defparameter *grid-color* (rgba 230 232 238))

(defun draw-graph (r cmd graph)
  (let* ((x (render-command-x cmd))
         (y (render-command-y cmd))
         (w (render-command-w cmd))
         (h (render-command-h cmd))
         (pixel (/ 1.0 (sdl-renderer-scale r)))
         (color (graph-color graph)))
    (fill-box r x y w h (render-command-color cmd))
    (loop for v from 0 to (graph-y-max graph) by (graph-y-step graph)
          do (fill-box r x (value-y graph v y h) w 1 *grid-color*))
    (fill-box r x y 1 h *axis-color*)
    (fill-box r x (+ y h -1) w 1 *axis-color*)
    (loop for (a b) on (graph-values graph)
          for i from 0
          while b
          do (dotimes (k 2)
               (draw-line r (point-x graph i x w) (+ (value-y graph a y h) (* k pixel))
                          (point-x graph (1+ i) x w) (+ (value-y graph b y h) (* k pixel))
                          color)))
    (loop for v in (graph-values graph)
          for i from 0
          do (fill-box r (- (point-x graph i x w) 2.5) (- (value-y graph v y h) 2.5) 5 5 color))))
```

All of this runs inside `draw`, after the layout. The box in the render command is the one the layout computed for this frame, so the graph redraws to fit whenever the window changes size, without any code for resizing.

```
GRAPH> (run)
```

![Grid lines and the data line](tutorial-graph-2.png)

Close the window.

## Label the axes

The tick labels are text, and text is better left to the layout. It measures text with the same font the renderer draws with, and the renderer caches each label's texture. So the labels are ordinary text elements placed around the plot, and the graph widget becomes a small layout of its own:

```
+---------+---------------------+
| y-axis  |                     |
| labels  |        plot         |
|         |                     |
+---------+---------------------+
| corner  |   x-axis labels     |
+---------+---------------------+
```

The left column holds the y-axis labels above an empty corner, and the right column holds the plot above the x-axis labels. Both columns grow to the same height, and the corner is exactly as tall as the x-axis row, so the y labels span exactly the plot's height.

Each label sits in a slot: `*y-slot*` points tall on the y axis, `*x-slot*` points wide on the x axis, with the text centered in it. Between the slots go spacers that share out the remaining room equally. The first slot touches one end and the last touches the other, so the slot centers fall at half a slot from each end and evenly in between. Those are the positions `point-x` and `value-y` compute.

```lisp
(defparameter *x-axis-height* 22.0)

(defparameter *graph-layout* (make-layout :width (grow) :height (grow) :child-gap 6.0))
(defparameter *y-column* (make-layout :height (grow) :direction :top-to-bottom))
(defparameter *y-labels* (make-layout :height (grow) :direction :top-to-bottom))
(defparameter *y-label-slot*
  (make-layout :width (grow) :height (fixed *y-slot*) :align-x :right :align-y :center))
(defparameter *corner* (make-layout :height (fixed *x-axis-height*)))
(defparameter *plot-column*
  (make-layout :width (grow) :height (grow) :direction :top-to-bottom))
(defparameter *x-labels*
  (make-layout :width (grow) :height (fixed *x-axis-height*) :align-y :bottom))
(defparameter *x-label-slot* (make-layout :width (fixed *x-slot*) :align-x :center))
(defparameter *spacer* (make-layout :width (grow) :height (grow)))

(defparameter *tick-text*
  (make-text-config :font (font :ui) :font-size 12 :wrap :none :color (rgba 90 94 105)))

(defun graph-view (graph)
  (with-element (:id :graph :layout *graph-layout*)
    (with-element (:layout *y-column*)
      (with-element (:layout *y-labels*)
        (loop for v from (graph-y-max graph) downto 0 by (graph-y-step graph)
              for first = t then nil
              do (unless first (with-element (:layout *spacer*)))
                 (with-element (:layout *y-label-slot*)
                   (text (format nil "~d" v) *tick-text*))))
      (with-element (:layout *corner*)))
    (with-element (:layout *plot-column*)
      (with-element (:layout *plot* :custom graph :background (rgba 255 255 255)))
      (with-element (:layout *x-labels*)
        (loop for label in (graph-x-labels graph)
              for first = t then nil
              do (unless first (with-element (:layout *spacer*)))
                 (with-element (:layout *x-label-slot*)
                   (text label *tick-text*)))))))
```

The y-label slots have a width of `(grow)` inside a column that fits its content, so the column is as wide as the widest label and every label is right-aligned against the plot. `:wrap :none` keeps a label from being squeezed onto two lines.

```
GRAPH> (run)
```

![The graph with labeled axes](tutorial-graph-3.png)

## Give the graph a minimum size

The graph already has a minimum size, set by its axes. The slots have fixed sizes, so the x-axis row can't be narrower than seven slots, 7 × 40 = 280 points, and the y-axis labels can't be shorter than five slots, 5 × 16 = 80 points. When the window gets too small, the layout shrinks each `grow` element only down to the minimum of its contents and lets the graph overflow its card. So the graph can't become narrower than the y-axis column, the gap and the x-axis row, or shorter than the y-axis labels and the x-axis row.

That floor is what the labels need, not what the plot needs. Make the window short and the plot is squeezed to 80 points, a strip too flat to read:

![The plot squeezed to the height of the y-axis labels](tutorial-graph-4.png)

Close the window. The plot needs a minimum of its own. `grow` takes `:min` and `:max`:

```lisp
(defparameter *plot* (make-layout :width (grow :min 160) :height (grow :min 140)))
```

`graph-view` reads `*plot*` each time it runs, so nothing else changes.

The graph's minimum size is now the space for the axes plus the plot's minimum:

- width: the y-axis column (as wide as its widest label, "400", which is 24 points in DejaVu Sans at 12 points), the 6-point gap, and the wider of the x-axis row's 280 points and the plot's 160
- height: the taller of the y-axis labels' 80 points and the plot's 140, plus the 22-point x-axis row

That comes to 310 by 162 points. With seven days the x axis needs more width than the plot's minimum, so the x axis sets the minimum width, while the plot sets the minimum height. A graph with three days would have a minimum width of 24 + 6 + 160 = 190 points, set by the plot.

```
GRAPH> (run)
```

Make the window short again. The graph stops at 162 points tall and runs off the bottom of the window instead of being squashed:

![The graph at its minimum height](tutorial-graph-5.png)

To keep the graph inside its card, give the card or the window a minimum size too, or clip the card with `:clip-x t` and `:clip-y t` so the overflow is hidden instead of drawn over the card's padding.

## Where to go next

- Hover readouts: give the plot an id and, each frame, compare the pointer position from `pointer-state` with the point positions to find the nearest one. Store its index in the struct for `draw-graph` to highlight, and show the value in a floating label. The demo's Widgets page does this for a bar chart.
- Thicker or smoother lines: `SDL_RenderGeometry` draws triangles, so each segment can be a quad of any width. The SDL renderer in this library draws its rounded corners that way.
- Animated data: change the values a little each frame and the graph redraws, since it reads them every time `draw` runs.
- The [API reference](../docs/reference.md) lists the custom drawing helpers, `fill-box` and `draw-color`, under the `clay-sdl2` package.
