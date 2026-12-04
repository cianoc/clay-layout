# Tutorial: a table with wrapping text

You'll build a table of tasks for a small project, with a header row and one row per task. Long task names and notes wrap onto several lines, each row is as tall as its tallest cell, and the columns stay lined up from row to row however the text wraps. At the end, the table body scrolls under a header that stays put.

clay-layout has no table element. A table is rows of cells, and what makes the columns line up is giving the cells in each column the same width rule. Most of this tutorial is about choosing those rules so that text can wrap without pulling the columns out of line.

The tutorial assumes you can open a window with the SDL renderer; the [task list tutorial](tutorial.md) covers that.

## Setup

```lisp
(ql:quickload "clay-layout/sdl2")

(defpackage :table
  (:use :cl :clay-layout :clay-sdl2))

(in-package :table)

(defparameter *regular-file*
  #+darwin "/System/Library/Fonts/SFNS.ttf"
  #-darwin "/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf")
(defparameter *bold-file*
  #+darwin "/System/Library/Fonts/SFNS.ttf"
  #-darwin "/usr/share/fonts/truetype/dejavu/DejaVuSans-Bold.ttf")
```

On macOS this uses SF Pro, the system font. macOS has it only as one variable font file containing every weight, and SDL2_ttf draws such a file at its regular weight, so both variables name the same file. When they do, `run` registers the bold font with `:bold t`, which has the renderer thicken the glyphs itself; the [task list tutorial](tutorial.md) explains how to use SF Pro's real bold instead, if you install it from Apple. Elsewhere it uses DejaVu Sans; point the variables at another regular and bold pair if you don't have it.

The window code is the usual one. It also collects mouse wheel movement, which the last section uses for scrolling: SDL reports the wheel as events, and the layout wants the total for the frame.

```lisp
(defvar *wheel-y* 0)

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
    (sdl2:with-window (window :title "Tasks" :w 760 :h 640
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
                 (:mousewheel (:y y)
                  (incf *wheel-y* y))
                 (:idle ()
                  (set-pointer-state ctx mouse-x mouse-y nil)
                  (update-scroll-containers ctx 0 *wheel-y*)
                  (setf *wheel-y* 0)
                  (frame ctx r window))
                 (:quit () t))
            (destroy-sdl-renderer r)))))
    (sdl2-ttf:quit)))
```

On macOS, start it with `(sdl2:make-this-thread-main #'run)` if the window doesn't appear.

## The data

Each task has a number, a name, an owner, a status and notes. The names and notes vary from a couple of words to a couple of sentences:

```lisp
(defstruct task id name owner status notes)

(defparameter *tasks*
  (list
   (make-task :id 101 :name "Write the release notes" :owner "Ana" :status "Done"
              :notes "Published on the blog.")
   (make-task :id 102 :name "Fix the crash when the window is resized to zero height"
              :owner "Ben" :status "In review"
              :notes "Happens only on Windows. The fix clamps the height to one pixel before the layout runs.")
   (make-task :id 103 :name "Translate the settings page" :owner "Chen" :status "Open"
              :notes "Waiting for the final wording.")
   (make-task :id 104 :name "Profile startup" :owner "Ana" :status "Open"
              :notes "Font loading takes most of the time; try loading fonts on first use.")
   (make-task :id 105 :name "Support right-to-left text in labels and text fields"
              :owner "Dee" :status "Blocked"
              :notes "Needs a shaping library.")
   (make-task :id 106 :name "Add keyboard shortcuts to the menu" :owner "Ben" :status "Open"
              :notes "")
   (make-task :id 107 :name "Update the screenshots in the documentation" :owner "Chen"
              :status "Done" :notes "All five tutorials.")
   (make-task :id 108 :name "Review the accessibility checklist" :owner "Dee" :status "Open"
              :notes "Start with contrast and focus order, then screen reader labels.")))
```

## Columns that line up

A row is a horizontal element and each cell is an element inside it. The text config uses the default `:wrap :words`, so a cell's text wraps when the cell is narrower than the text.

The first attempt sizes the two long columns, task and notes, with `(grow)`, so they share whatever width is left after the short columns:

```lisp
(defparameter *page*
  (make-layout :width (grow) :height (grow) :direction :top-to-bottom :child-gap 12.0
               :padding-left 20.0 :padding-right 20.0 :padding-top 20.0 :padding-bottom 20.0))
(defparameter *table* (make-layout :width (grow) :direction :top-to-bottom))
(defparameter *table-border*
  (make-border :color (rgba 215 218 226) :left 1 :right 1 :top 1 :bottom 1 :between-children 1))
(defparameter *row* (make-layout :width (grow)))

(defun cell-layout (width)
  (make-layout :width width :padding-left 10.0 :padding-right 10.0
               :padding-top 8.0 :padding-bottom 8.0))

(defparameter *heading*
  (make-text-config :font (font :ui :weight :bold) :font-size 18 :color (rgba 30 32 40)))
(defparameter *header-text*
  (make-text-config :font (font :ui :weight :bold) :font-size 13 :color (rgba 70 74 85)))
(defparameter *cell-text*
  (make-text-config :font (font :ui) :font-size 13 :line-height 18 :color (rgba 30 32 40)))

(defparameter *columns*
  (list (list "#" (cell-layout (fixed 56)) #'task-id)
        (list "Task" (cell-layout (grow)) #'task-name)
        (list "Owner" (cell-layout (fixed 80)) #'task-owner)
        (list "Status" (cell-layout (fixed 96)) #'task-status)
        (list "Notes" (cell-layout (grow)) #'task-notes)))
```

Each column is its title, the layout for its cells and the function that gets the cell's value from a task. Building the layouts once, in `*columns*`, gives every cell in a column the same layout object.

The header and the data rows both go through `table-row`, which takes a function to produce the text for each column:

```lisp
(defun cell-string (value)
  (if (stringp value) value (princ-to-string value)))

(defun table-row (id background text-config cell-text)
  (with-element (:id id :layout *row* :background background)
    (loop for column in *columns*
          for i from 0
          do (with-element (:layout (second column))
               (text (funcall cell-text column) text-config)))))

(defun ui (ctx width height)
  (with-layout (ctx width height)
    (with-element (:id :page :layout *page* :background (rgba 244 245 248))
      (text "Project tasks" *heading*)
      (with-element (:id :table :layout *table* :border *table-border*
                     :background (rgba 255 255 255))
        (table-row :header (rgba 238 240 245) *header-text* #'first)
        (loop for task in *tasks*
              for i from 0
              do (table-row (idi 'row i) (rgba 255 255 255) *cell-text*
                            (lambda (column) (cell-string (funcall (third column) task)))))))))
```

```
TABLE> (run)
```

![The two grow columns don't line up](tutorial-table-1.png)

The text wraps and each row grows to fit its tallest cell, but the Task and Notes columns zigzag: the boundary between them is in a different place in every row. Close the window.

The cause is how `grow` works. Every row is laid out on its own. In each row, an element sized with `grow` starts at the width of its content and then shares the space that's left, or gives some back when there isn't enough. A row with a long task name and short notes ends up with a wide Task cell, and a row with the opposite ends up with a wide Notes cell. Nothing tells the rows that their cells belong to the same column.

For the columns to line up, each column's width must come out the same in every row, whatever is in its cells. `fixed` widths do: a fixed-width cell is that wide whatever its text, and text that doesn't fit wraps inside it. One `grow` column also does: when it's the only `grow` element in the row, it gets exactly the row's width minus the other columns, which is the same for every row. Two or more `grow` columns don't, because how they divide the space depends on their content.

So Notes becomes a fixed-width column, and Task, the column whose width matters most, is the one that grows:

```lisp
(defparameter *columns*
  (list (list "#" (cell-layout (fixed 56)) #'task-id)
        (list "Task" (cell-layout (grow)) #'task-name)
        (list "Owner" (cell-layout (fixed 80)) #'task-owner)
        (list "Status" (cell-layout (fixed 96)) #'task-status)
        (list "Notes" (cell-layout (fixed 220)) #'task-notes)))
```

`ui` reads `*columns*` every frame, so nothing else changes.

```
TABLE> (run)
```

![The columns line up, and long text wraps](tutorial-table-2.png)

Every column now has one width all the way down. Notes wraps inside its 220 points. Task wraps only when its share of the window is too narrow for the text: make the window narrower and the Task column narrows with it, its names wrap onto more lines, and the rows grow taller.

## Keep the task column readable

Make the window narrow enough and the Task column shrinks until it's as wide as its longest word, with one word on each line. A `grow` sizing takes a minimum, so the column stops shrinking at a width you choose:

```lisp
(defparameter *columns*
  (list (list "#" (cell-layout (fixed 56)) #'task-id)
        (list "Task" (cell-layout (grow :min 180)) #'task-name)
        (list "Owner" (cell-layout (fixed 80)) #'task-owner)
        (list "Status" (cell-layout (fixed 96)) #'task-status)
        (list "Notes" (cell-layout (fixed 220)) #'task-notes)))
```

The table's minimum width is now 56 + 180 + 80 + 96 + 220 = 632 points; its border is drawn inside its box and takes no space. Below that, the table is wider than the window and runs off its right edge instead of squeezing the Task column further.

```
TABLE> (run)
```

Make the window narrow. The Task column stops at 180 points and the Notes column is cut off at the window's edge:

![The table at its minimum width, wider than the window](tutorial-table-3.png)

Close the window.

## Scroll the rows under a fixed header

Eight tasks fit in the window, but a real list would be longer. Make it longer by adding copies of the tasks with new numbers:

```lisp
(setf *tasks*
      (append *tasks*
              (loop for task in *tasks*
                    collect (let ((copy (copy-task task)))
                              (setf (task-id copy) (+ (task-id task) 100))
                              copy))))
```

```
TABLE> (run)
```

![Sixteen rows squeezed into the window](tutorial-table-4.png)

The page is as tall as the window, and its contents are now taller than that. When children don't fit, the layout shrinks the ones that can shrink, here the rows, down to a minimum that doesn't account for wrapped lines. So the rows get shorter than their text, and the wrapped lines spill over the rows below them. Close the window.

The rows need a scroll container: an element whose layout clips its children and has `:scroll t`. The context then keeps a scroll position for it, and `update-scroll-containers`, which `run` already calls with the wheel movement, moves it. Inside a scroll container, children keep the size their content needs, and whatever doesn't fit is clipped.

The header stays outside the scroll container, so it doesn't scroll away. The table now holds two children, the header row and the body, and the body holds the data rows. The divider lines between rows come from the body's border now:

```lisp
(defparameter *body*
  (make-layout :width (grow) :height (grow) :direction :top-to-bottom
               :clip-y t :scroll t))
(defparameter *body-border* (make-border :color (rgba 215 218 226) :between-children 1))
(defparameter *table* (make-layout :width (grow) :height (grow) :direction :top-to-bottom))

(defun ui (ctx width height)
  (with-layout (ctx width height)
    (with-element (:id :page :layout *page* :background (rgba 244 245 248))
      (text "Project tasks" *heading*)
      (with-element (:id :table :layout *table* :border *table-border*
                     :background (rgba 255 255 255))
        (table-row :header (rgba 238 240 245) *header-text* #'first)
        (with-element (:id :body :layout *body* :border *body-border*)
          (loop for task in *tasks*
                for i from 0
                do (table-row (idi 'row i) (if (evenp i) (rgba 255 255 255) (rgba 249 250 252))
                              *cell-text*
                              (lambda (column) (cell-string (funcall (third column) task))))))))))
```

The table's height is now `(grow)`, so it fills the window below the title, and the body is `(grow)` within it, so it takes whatever the header leaves. Alternate rows get a slightly darker background, which helps the eye follow a row across.

```
TABLE> (run)
```

Scroll down with the mouse wheel. The rows move under the header:

![The table scrolled down, under its header](tutorial-table-5.png)

Each notch of the wheel scrolls 10 points, and the position stops at the top and bottom of the rows. Pressing and dragging in the body also scrolls it, with momentum, because `update-scroll-containers` turns that on by default; pass `:drag-scrolling nil` to turn it off.

## Where to go next

- Sorting: keep the sort column in a variable, make each header cell clickable with `clicked`, and sort `*tasks*` when one is clicked. The rows are declared from the list each frame, so they appear in the new order on the next frame.
- Selecting rows: compare `hovered` or `clicked` on each row's id, `(idi 'row i)`, as the [task list tutorial](tutorial.md) does.
- Columns the user can resize: store each column's width in a variable, build its layout with `fixed` from that width, and change the width while a handle between header cells is `held`. Since layouts are built once, rebuild a column's layout only when its width changes.
- Horizontal scrolling: give the body `:clip-x t` as well and pass the wheel's x movement to `update-scroll-containers`. A header that follows the body sideways needs `:offset-x`; the demo's Layout page has a table that does this.
- The [API reference](../docs/reference.md) covers sizing, scrolling and text wrapping in full.
