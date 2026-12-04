# Tutorial: a task list window with SDL2

You'll write a small desktop window that shows a list of tasks. Clicking a task ticks it off, rows light up under the mouse, and a button clears the finished tasks. Along the way you'll see the whole clay-layout cycle: describe the interface each frame with `with-layout` and `with-element`, let the SDL renderer draw it, and feed mouse events back in so elements can ask whether they were hovered or clicked.

You need SBCL or another implementation that cl-sdl2 supports, the SDL2 and SDL2_ttf C libraries, and Quicklisp or ASDF. You should know how to load a system and evaluate definitions at the REPL. The finished program is about 100 lines.

## Setup

Install the SDL libraries (`brew install sdl2 sdl2_ttf` on macOS, `apt install libsdl2-2.0-0 libsdl2-ttf-2.0-0` on Debian or Ubuntu). Put the clay-layout directory where ASDF can find it, such as `~/common-lisp/` or Quicklisp's `local-projects/`, then load the SDL system. With Quicklisp, use `ql:quickload` so that cl-sdl2 and cl-sdl2-ttf are fetched:

```lisp
(ql:quickload "clay-layout/sdl2")
```

The layout engine lives in the package `clay-layout` and the renderer in `clay-sdl2`. Their exported names don't clash, so the tutorial package uses both:

```lisp
(defpackage :tasks
  (:use :cl :clay-layout :clay-sdl2))

(in-package :tasks)
```

## Open a window

The renderer draws text with TrueType fonts. A font in clay-layout is a name, `(font :ui)`, that you attach to a file with `register-font-file`. These variables choose the files: SF Pro, the system font, on macOS, and DejaVu Sans elsewhere. `#+darwin` and `#-darwin` are reader conditionals, so the Lisp reads only the line for the system it's running on. Point the variables at another regular and bold pair if you prefer.

```lisp
(defparameter *regular-file*
  #+darwin "/System/Library/Fonts/SFNS.ttf"
  #-darwin "/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf")
(defparameter *bold-file*
  #+darwin "/System/Library/Fonts/SFNS.ttf"
  #-darwin "/usr/share/fonts/truetype/dejavu/DejaVuSans-Bold.ttf")
```

clay-layout is immediate mode. Every frame you call one function that declares the whole interface from your data, and the library works out sizes and positions and produces a list of render commands. Start with a full-window panel holding a title:

```lisp
(defparameter *window*
  (make-layout :width (grow) :height (grow) :direction :top-to-bottom
               :padding-left 20.0 :padding-right 20.0
               :padding-top 20.0 :padding-bottom 20.0 :child-gap 12.0))

(defparameter *title*
  (make-text-config :font (font :ui :weight :bold) :font-size 22
                    :color (rgba 30 32 40)))

(defun ui (ctx width height)
  (with-layout (ctx width height)
    (with-element (:id :window :layout *window* :background (rgba 244 245 248))
      (text "Tasks" *title*))))
```

`(grow)` makes the panel fill its parent, here the window. Padding and gaps are single-floats: `20` instead of `20.0` signals a type error. Layouts and text configs are built once with `defparameter` and shared by every frame. Building them inside `ui` would work but allocates on each frame.

Each frame has three parts: lay out, clear, draw. `update-scale` tells the renderer the window's pixel density, which matters on Retina displays, and returns the window size in points, which is what you lay out in:

```lisp
(defun frame (ctx r window)
  (multiple-value-bind (width height) (update-scale r window)
    (ui ctx width height))
  (let ((renderer (sdl-renderer-renderer r)))
    (sdl2:set-render-draw-color renderer 255 255 255 255)
    (sdl2:render-clear renderer)
    (draw r)
    (sdl2:render-present renderer)))
```

macOS has SF Pro only as one variable font file containing every weight, and SDL2_ttf draws such a file at its regular weight, so on macOS both variables name the same file. When they do, `run` registers the bold font with `:bold t`, which has the renderer thicken the glyphs itself.

Synthetic bold is close to SF Pro's own bold but not the same. Apple offers SF Pro as a download from [developer.apple.com/fonts](https://developer.apple.com/fonts/): a disk image with an installer that puts separate font files for each weight in `/Library/Fonts`. Read its license before installing: it limits the font to registered Apple developers making mock-ups of interfaces for Apple's platforms. With SF Pro installed, point `*bold-file*` at its bold file, for example:

```
(defparameter *bold-file* "/Library/Fonts/SF-Pro-Text-Bold.otf")
```

Check the exact name in `/Library/Fonts`, or in Font Book with Show in Finder, since it depends on the version Apple ships. The two variables then name different files, so `run` registers the bold font without `:bold` and the renderer draws the real bold weight.

`run` sets up SDL, the fonts, a context and a renderer, then calls `frame` whenever the event queue is empty. The context is created once and lives as long as the window: it keeps the text measurement cache and what it remembers about elements between frames. It needs a measure function so that it can size text, and `measure-text` from the renderer is the one that matches what gets drawn.

```lisp
(defun run ()
  (sdl2:with-init (:video)
    (sdl2-ttf:init)
    (register-font-file (font :ui) *regular-file*)
    (register-font-file (font :ui :weight :bold) *bold-file*
                        :bold (equal *bold-file* *regular-file*))
    (sdl2:with-window (window :title "Tasks" :w 420 :h 360
                              :flags '(:shown :resizable :allow-highdpi))
      (sdl2:with-renderer (renderer window :flags '(:presentvsync))
        (let* ((ctx (make-context :measure-fn #'measure-text))
               (r (make-sdl-renderer renderer ctx)))
          (unwind-protect
               (sdl2:with-event-loop (:method :poll)
                 (:idle () (frame ctx r window))
                 (:quit () t))
            (destroy-sdl-renderer r)))))
    (sdl2-ttf:quit)))
```

```
TASKS> (run)
```

A window opens with the title in the top-left corner. `run` returns when you close it.

![The window with its title](tutorial-1.png)

On macOS, SDL has to run on the process's main thread. If the window doesn't appear, or the REPL reports a thread error, start it with `(sdl2:make-this-thread-main #'run)` from a terminal SBCL, or use your editor's option for running on the main thread.

Because `run` calls `ui` and `frame` by name, the following steps only redefine those. Close the window, evaluate the new definitions, and call `(run)` again.

## Lay out the list

The tasks are plain Lisp data:

```lisp
(defstruct task title done)

(defun sample-tasks ()
  (list (make-task :title "Buy coffee beans")
        (make-task :title "Reply to Sam about Friday" :done t)
        (make-task :title "Renew passport")
        (make-task :title "Fix the bike light")))

(defparameter *tasks* (sample-tasks))
```

Each row is a horizontal element holding a checkbox and the title. The checkbox is an 18-point square with a border, filled when the task is done. A finished task's title is drawn in grey:

```lisp
(defparameter *row*
  (make-layout :width (grow) :child-gap 10.0 :align-y :center
               :padding-left 10.0 :padding-right 10.0
               :padding-top 8.0 :padding-bottom 8.0))

(defparameter *checkbox* (make-layout :width (fixed 18) :height (fixed 18)))
(defparameter *checkbox-border*
  (make-border :color (rgba 120 125 140) :left 2 :right 2 :top 2 :bottom 2))

(defparameter *label*
  (make-text-config :font (font :ui) :font-size 16 :color (rgba 30 32 40)))
(defparameter *done-label*
  (make-text-config :font (font :ui) :font-size 16 :color (rgba 150 154 165)))
(defparameter *footer*
  (make-text-config :font (font :ui) :font-size 13 :color (rgba 110 114 125)))

(defun task-row (task)
  (with-element (:layout *row* :background (rgba 255 255 255)
                 :corner-radius (corner-radius 6))
    (with-element (:layout *checkbox* :border *checkbox-border*
                   :corner-radius (corner-radius 4)
                   :background (if (task-done task) (rgba 80 110 200) (rgba 255 255 255))))
    (text (task-title task) (if (task-done task) *done-label* *label*))))

(defun ui (ctx width height)
  (with-layout (ctx width height)
    (with-element (:id :window :layout *window* :background (rgba 244 245 248))
      (text "Tasks" *title*)
      (dolist (task *tasks*)
        (task-row task))
      (text (format nil "~d of ~d done" (count-if #'task-done *tasks*) (length *tasks*))
            *footer*))))
```

`task-row` is an ordinary function. `with-element` attaches the elements it declares to whichever element is open when it runs, so you can split an interface into functions and loops the same way you would any other code.

The rows have no `:width` of their own beyond `(grow)`, so each one stretches across the panel. The panel's direction is `:top-to-bottom`, so its children stack downwards with 12 points between them.

```
TASKS> (run)
```

![The task list](tutorial-2.png)

## Respond to the mouse

clay-layout doesn't read input itself. Each frame, before laying out, you tell the context where the pointer is with `set-pointer-state`. Button presses go to `pointer-button-event` as they arrive. The library queues them, so a click shorter than one frame still counts. Then any element can call `hovered` and `clicked` from its options or body.

`run` now tracks the mouse position and passes button events on:

```lisp
(defun run ()
  (sdl2:with-init (:video)
    (sdl2-ttf:init)
    (register-font-file (font :ui) *regular-file*)
    (register-font-file (font :ui :weight :bold) *bold-file*
                        :bold (equal *bold-file* *regular-file*))
    (sdl2:with-window (window :title "Tasks" :w 420 :h 360
                              :flags '(:shown :resizable :allow-highdpi))
      (sdl2:with-renderer (renderer window :flags '(:presentvsync))
        (let* ((ctx (make-context :measure-fn #'measure-text))
               (r (make-sdl-renderer renderer ctx))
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

The `nil` passed to `set-pointer-state` is the polled state of the left button. Once a button has had an event, the context uses the events instead, so the argument is ignored.

Mouse state is remembered by element id between frames, so a row that reacts to the mouse needs an id. A first attempt gives every row the same id:

```lisp
(defun task-row (task)
  (with-element (:id :task :layout *row* :corner-radius (corner-radius 6)
                 :background (if (hovered) (rgba 228 233 246) (rgba 255 255 255)))
    (when (clicked)
      (setf (task-done task) (not (task-done task))))
    (with-element (:layout *checkbox* :border *checkbox-border*
                   :corner-radius (corner-radius 4)
                   :background (if (task-done task) (rgba 80 110 200) (rgba 255 255 255))))
    (text (task-title task) (if (task-done task) *done-label* *label*))))
```

```
TASKS> (run)
WARNING:
   clay-layout :DUPLICATE-ID: An element with id :TASK was already declared during this layout.
WARNING:
   clay-layout :DUPLICATE-ID: An element with id 2594215842 was already declared during this layout.
WARNING:
   clay-layout :DUPLICATE-ID: An element with id 2758257456 was already declared during this layout.
WARNING:
   clay-layout :DUPLICATE-ID: An element with id :TASK was already declared during this layout.
...
```

The warnings repeat, nine on every frame (the numbers may differ for you): one for each of the three extra rows and one for each row's checkbox and label, whose automatic ids are derived from their parent's id. An id names one element, so only the first row is laid out under `:task`. Each row asks whether `:task` is hovered or clicked, and they all get the first row's answer. Move the mouse over the first row and every row lights up. Click it and every task toggles:

![Every row responds to the first one](tutorial-dup.png)

Close the window and put the tasks back:

```lisp
(setf *tasks* (sample-tasks))
```

For elements made in a loop, `idi` builds an id from a symbol and an index. `(idi 'task 2)` returns the same object every time it's called with those arguments, so calling it every frame doesn't allocate:

```lisp
(defun task-row (task index)
  (with-element (:id (idi 'task index) :layout *row* :corner-radius (corner-radius 6)
                 :background (if (hovered) (rgba 228 233 246) (rgba 255 255 255)))
    (when (clicked)
      (setf (task-done task) (not (task-done task))))
    (with-element (:layout *checkbox* :border *checkbox-border*
                   :corner-radius (corner-radius 4)
                   :background (if (task-done task) (rgba 80 110 200) (rgba 255 255 255))))
    (text (task-title task) (if (task-done task) *done-label* *label*))))

(defun ui (ctx width height)
  (with-layout (ctx width height)
    (with-element (:id :window :layout *window* :background (rgba 244 245 248))
      (text "Tasks" *title*)
      (loop for task in *tasks*
            for i from 0
            do (task-row task i))
      (text (format nil "~d of ~d done" (count-if #'task-done *tasks*) (length *tasks*))
            *footer*))))
```

`hovered` answers from the previous frame's layout, so a row knows whether it is under the pointer before it has been laid out again. `clicked` is true on the frame the button comes up over the row it went down on. Changing the task inside the row's body is safe: the checkbox and label declared after it already see the new value.

```
TASKS> (run)
```

Move the mouse over "Renew passport" and click it:

![The third task, hovered and ticked off](tutorial-3.png)

## Add a button

The last piece is a button that removes the finished tasks. Its label is centered with `:align-x` and `:align-y`, and a `(grow)` spacer above it pushes it and the footer to the bottom of the window:

```lisp
(defparameter *spacer* (make-layout :height (grow)))

(defparameter *button*
  (make-layout :padding-left 14.0 :padding-right 14.0
               :padding-top 8.0 :padding-bottom 8.0 :align-x :center :align-y :center))

(defparameter *button-label*
  (make-text-config :font (font :ui :weight :bold) :font-size 14 :color (rgba 255 255 255)))

(defun ui (ctx width height)
  (with-layout (ctx width height)
    (with-element (:id :window :layout *window* :background (rgba 244 245 248))
      (text "Tasks" *title*)
      (loop for task in *tasks*
            for i from 0
            do (task-row task i))
      (with-element (:layout *spacer*))
      (with-element (:id :clear :layout *button* :corner-radius (corner-radius 6)
                     :background (if (hovered) (rgba 60 88 175) (rgba 80 110 200)))
        (text "Clear finished" *button-label*))
      (text (format nil "~d of ~d done" (count-if #'task-done *tasks*) (length *tasks*))
            *footer*)))
  (when (clicked-p ctx :clear)
    (setf *tasks* (remove-if #'task-done *tasks*))))
```

This time the click is handled after `with-layout`, with `clicked-p` and the element's id. `clicked` is a shorthand for `clicked-p` on the element being declared, so it only works inside `with-element`. `clicked-p` works anywhere after `set-pointer-state`. Handling it outside the layout keeps the list from changing while it is being declared, and the next frame shows the shorter list.

```
TASKS> (run)
```

Click "Clear finished":

![The list after clearing the finished tasks](tutorial-4.png)

## Where to go next

The [API reference](../docs/reference.md) documents everything used here and the rest of the library:

- Scrolling: give a layout `:clip-y t :scroll t` and call `update-scroll-containers` each frame to get a list that scrolls with the wheel and by dragging, with momentum. The [table tutorial](tutorial-table.md) does this.
- Floating elements: `:floating` with `make-floating` places menus, tooltips and dialogs above the rest of the interface, attached to an element or to the window.
- Transitions: `:transition` with `make-transition` animates an element's position, size and colors when they change, and its appearance and disappearance. The [accordion tutorial](tutorial-transitions.md) walks through them.
- Drawing only when something changes: the loop here redraws continuously. The [on-demand tutorial](tutorial-on-demand.md) makes it sleep while the window is idle.
- Text input: the `clay-layout/widgets` and `clay-layout/widgets-sdl2` systems provide a text field with selection, clipboard and IME support.
- Drawing your own content: an element with `:custom` produces a `:custom` render command, which the renderer passes to the `:custom-fn` you give `make-sdl-renderer`, along with the element's box. The [dropdown tutorial](tutorial-dropdown.md) builds a reusable widget this way, with a floating option list, and the [line graph tutorial](tutorial-graph.md) draws a whole chart with SDL calls.

The demo system, `clay-layout/demo`, shows all of these in one window: `(ql:quickload "clay-layout/demo")` and `(clay-sdl2-demo:run)`.
