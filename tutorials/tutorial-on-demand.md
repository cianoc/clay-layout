# Tutorial: drawing only when something changes

The other tutorials redraw the window continuously, as fast as the display refreshes, whether or not anything has changed. That's the simplest way to run an immediate-mode interface, and it's what games do. A desktop tool spends most of its time waiting for the user, though, and redrawing an unchanged window sixty times a second keeps the processor busy for nothing.

This tutorial changes a small program so that it sleeps until something happens and draws only then. Sleeping is one call. The rest of the tutorial deals with what then stops working on its own:

- animations and scrolling momentum, which change the screen with no input
- changes made while handling a click, which show only on a later frame
- anything driven by the clock

The program is an inbox: a list of messages, where clicking one archives it, and a button that opens a panel of details with an animation. The window shows how many frames it has drawn, so you can see the effect of each change.

The tutorial assumes you can open a window with the SDL renderer and handle clicks; the [task list tutorial](tutorial.md) covers both. The [accordion tutorial](tutorial-transitions.md) explains the height transition used for the details panel.

## Setup

```lisp
(ql:quickload "clay-layout/sdl2")

(defpackage :on-demand
  (:use :cl :clay-layout :clay-sdl2))

(in-package :on-demand)

(defparameter *regular-file*
  #+darwin "/System/Library/Fonts/SFNS.ttf"
  #-darwin "/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf")
(defparameter *bold-file*
  #+darwin "/System/Library/Fonts/SFNS.ttf"
  #-darwin "/usr/share/fonts/truetype/dejavu/DejaVuSans-Bold.ttf")
```

The fonts are SF Pro on macOS and DejaVu Sans elsewhere; the [task list tutorial](tutorial.md) explains the choice.

## The program

The messages have ids that stay with them, so that a message's element keeps its id when the messages above it are archived:

```lisp
(defparameter *messages*
  (loop for i from 1 to 12
        collect (cons i (format nil "Message ~d: ~a" i
                                (nth (mod i 4) '("Lunch on Friday?" "Build failed on main"
                                                 "Your order has shipped" "Notes from the review"))))))

(defvar *details* nil "True while the details panel is open.")
(defvar *frames* 0 "Frames drawn since the program started.")
```

The interface is a header with the frame count, the button, the details panel and the list. The panel uses the accordion tutorial's pattern: its height is `(fixed 0)` when closed and fits its text when open, with a `:height` transition between the two. The list is a scroll container. A click on a message archives it once the layout is done, so the list doesn't change while it's being declared.

```lisp
(defparameter *page*
  (make-layout :width (grow) :height (grow) :direction :top-to-bottom :child-gap 12.0
               :padding-left 20.0 :padding-right 20.0 :padding-top 20.0 :padding-bottom 20.0))
(defparameter *header* (make-layout :width (grow) :align-y :center))
(defparameter *spacer* (make-layout :width (grow)))
(defparameter *button*
  (make-layout :padding-left 14.0 :padding-right 14.0 :padding-top 8.0 :padding-bottom 8.0))
(defparameter *details-open*
  (make-layout :width (grow) :clip-y t :padding-left 12.0 :padding-right 12.0
               :padding-top 10.0 :padding-bottom 10.0))
(defparameter *details-closed*
  (make-layout :width (grow) :height (fixed 0) :clip-y t :padding-left 12.0 :padding-right 12.0))
(defparameter *open-close* (make-transition :properties :height :duration 0.3))
(defparameter *list*
  (make-layout :width (grow) :height (grow) :direction :top-to-bottom :clip-y t :scroll t))
(defparameter *list-border* (make-border :color (rgba 215 218 226) :between-children 1))
(defparameter *row*
  (make-layout :width (grow) :padding-left 12.0 :padding-right 12.0
               :padding-top 10.0 :padding-bottom 10.0))

(defparameter *heading*
  (make-text-config :font (font :ui :weight :bold) :font-size 18 :color (rgba 30 32 40)))
(defparameter *status*
  (make-text-config :font (font :ui) :font-size 13 :color (rgba 90 94 105)))
(defparameter *body-text*
  (make-text-config :font (font :ui) :font-size 14 :line-height 20 :color (rgba 30 32 40)))
(defparameter *button-text*
  (make-text-config :font (font :ui :weight :bold) :font-size 13 :color (rgba 255 255 255)))

(defun status-line ()
  (format nil "Frames drawn: ~d" *frames*))

(defun ui (ctx width height)
  (let ((archive nil))
    (with-layout (ctx width height)
      (with-element (:id :page :layout *page* :background (rgba 244 245 248))
        (with-element (:layout *header*)
          (text "Inbox" *heading*)
          (with-element (:layout *spacer*))
          (text (status-line) *status*))
        (with-element (:id :toggle :layout *button* :corner-radius (corner-radius 6)
                       :background (if (hovered) (rgba 60 88 175) (rgba 80 110 200)))
          (when (clicked)
            (setf *details* (not *details*)))
          (text (if *details* "Hide details" "Show details") *button-text*))
        (with-element (:id :details :transition *open-close* :background (rgba 232 239 252)
                       :layout (if *details* *details-open* *details-closed*))
          (text "Click a message to archive it. Archived messages are kept for 30 days."
                *body-text*))
        (with-element (:id :list :layout *list* :background (rgba 255 255 255)
                       :border *list-border*)
          (dolist (message *messages*)
            (with-element (:id (idi 'message (car message)) :layout *row*
                           :background (if (hovered) (rgba 238 241 248) (rgba 255 255 255)))
              (when (clicked)
                (setf archive message))
              (text (cdr message) *body-text*))))))
    (when archive
      (setf *messages* (remove archive *messages*)))))
```

`frame` counts what it draws:

```lisp
(defun frame (ctx r window)
  (incf *frames*)
  (multiple-value-bind (width height) (update-scale r window)
    (ui ctx width height))
  (let ((renderer (sdl-renderer-renderer r)))
    (sdl2:set-render-draw-color renderer 255 255 255 255)
    (sdl2:render-clear renderer)
    (draw r)
    (sdl2:render-present renderer)))
```

`run` is the event loop from the other tutorials, with one change: what happens once the queue is empty is a separate function, `idle`. Each section redefines `idle`, and `run` stays as it is. The mouse position and wheel movement go into variables that `idle` reads:

```lisp
(defvar *mouse-x* -1)
(defvar *mouse-y* -1)
(defvar *wheel* 0)

(defun run ()
  (sdl2:with-init (:video)
    (sdl2-ttf:init)
    (register-font-file (font :ui) *regular-file*)
    (register-font-file (font :ui :weight :bold) *bold-file*
                        :bold (equal *bold-file* *regular-file*))
    (sdl2:with-window (window :title "Inbox" :w 520 :h 480
                              :flags '(:shown :resizable :allow-highdpi))
      (sdl2:with-renderer (renderer window :flags '(:presentvsync))
        (let* ((ctx (make-context :measure-fn #'measure-text))
               (r (make-sdl-renderer renderer ctx)))
          (unwind-protect
               (sdl2:with-event-loop (:method :poll)
                 (:mousemotion (:x x :y y)
                  (setf *mouse-x* x *mouse-y* y))
                 (:mousebuttondown (:button button :x x :y y)
                  (when (= button 1) (pointer-button-event ctx :left t x y)))
                 (:mousebuttonup (:button button :x x :y y)
                  (when (= button 1) (pointer-button-event ctx :left nil x y)))
                 (:mousewheel (:y y)
                  (incf *wheel* y))
                 (:idle () (idle ctx r window))
                 (:quit () t))
            (destroy-sdl-renderer r)))))
    (sdl2-ttf:quit)))
```

On macOS, start it with `(sdl2:make-this-thread-main #'run)` if the window doesn't appear.

The first `idle` does what the other tutorials do, a frame every time:

```lisp
(defun idle (ctx r window)
  (set-pointer-state ctx *mouse-x* *mouse-y* nil)
  (update-scroll-containers ctx 0 *wheel*)
  (setf *wheel* 0)
  (frame ctx r window))
```

```
ON-DEMAND> (run)
```

![The inbox, after a second of drawing continuously](tutorial-on-demand-1.png)

Leave the mouse alone and watch the frame count. It keeps climbing, by about as many frames a second as the display refreshes, though nothing on the screen changes. Close the window.

## Sleep until something happens

`with-event-loop` with `:method :poll` handles every event in the queue, then calls `idle`, then checks the queue again straight away. To sleep instead, `idle` can wait for the next event once it has drawn. SDL's `SDL_WaitEvent` blocks until an event arrives. Passed a null pointer instead of an event structure, it leaves the event in the queue for `with-event-loop` to handle, so the handlers above don't change:

```lisp
(defun wait-for-event ()
  (cffi:foreign-funcall "SDL_WaitEvent" :pointer (cffi:null-pointer) :int))

(defun idle (ctx r window)
  (set-pointer-state ctx *mouse-x* *mouse-y* nil)
  (update-scroll-containers ctx 0 *wheel*)
  (setf *wheel* 0)
  (frame ctx r window)
  (wait-for-event))
```

The program now draws one frame each time events arrive: when the mouse moves, a button is pressed or released, the wheel turns, or the window is resized, covered or uncovered.

```
ON-DEMAND> (run)
```

Leave the mouse alone and the count stays where it is: the program is asleep. Move the mouse over the window and the count goes up by one for each movement SDL reports.

Now click "Show details":

![The details panel stuck at its first frame](tutorial-on-demand-2.png)

The panel doesn't open. Its height transition started on the frame that handled the click, and the next frame would have moved it along, but with no further events there is no next frame. Move the mouse and the panel opens in jerks, one step per mouse event. Scrolling has the same problem: a fling with the mouse (press, drag and release in the list) coasts only while the mouse moves. Close the window.

## Keep drawing while something moves

Transitions and scroll momentum change the screen with no new input, so the program must keep drawing for as long as either is under way. `animating-p` reports exactly that: it is true when the last layout left a transition in progress, or a scroll container being dragged or coasting. While it's true, `idle` skips the wait, and `with-event-loop` calls it again at once:

```lisp
(defun idle (ctx r window)
  (set-pointer-state ctx *mouse-x* *mouse-y* nil)
  (update-scroll-containers ctx 0 *wheel*)
  (setf *wheel* 0)
  (frame ctx r window)
  (unless (animating-p ctx)
    (wait-for-event)))
```

The renderer was created with `:presentvsync`, so while the program keeps drawing, `sdl2:render-present` paces it to the display's refresh rate, the same as the continuous loop.

```
ON-DEMAND> (run)
```

The panel is open from the last run, so click "Hide details" and then "Show details". The panel closes and opens smoothly, and the frame count rises by about as many frames as each 0.3-second animation needs, then stops.

## Catch up after a change

One lag remains. Point at the first message and click it without moving the mouse:

![The archived message still showing](tutorial-on-demand-3.png)

Nothing seems to happen. `ui` archives the message after the layout, so the frame that handled the click still drew it, and then the program went to sleep. Move the mouse and the message disappears.

Two things lag here, one behind the other. A change made after the layout, like this one, first shows in the next frame's layout. And `hovered` answers from the previous layout, so the highlight catches up one frame after that: on the frame that first lays out the shorter list, the message that moved up under the pointer isn't highlighted yet. A program that draws continuously catches up a frame or two later without anyone noticing. This one goes to sleep straight away.

So after the frame that handles events, the program draws two more frames before sleeping. A counter, `*frames-owed*`, holds how many it still owes:

```lisp
(defvar *frames-owed* 2)

(defun idle (ctx r window)
  (set-pointer-state ctx *mouse-x* *mouse-y* nil)
  (update-scroll-containers ctx 0 *wheel*)
  (setf *wheel* 0)
  (frame ctx r window)
  (cond ((animating-p ctx)
         (setf *frames-owed* 2))
        ((plusp *frames-owed*)
         (decf *frames-owed*))
        (t
         (wait-for-event)
         (setf *frames-owed* 2))))
```

After waking, the program draws three frames, the one that handles the events and the two it owes, and then sleeps again. Nothing is drawn while the window is idle.

```
ON-DEMAND> (run)
```

Click the first message again without moving the mouse. It disappears, and the message that moves up under the pointer is highlighted:

![The next message under the pointer, highlighted](tutorial-on-demand-4.png)

Close the window.

## Wake up on a timer

Some things change with time alone: a clock, a countdown, a caret that blinks. For these, the program must wake up when the next change is due even if no event has arrived. `SDL_WaitEventTimeout` waits like `SDL_WaitEvent` but gives up after a number of milliseconds.

The status line gets the time since the window opened, in minutes and seconds. `run` doesn't record when it started, so the first frame does:

```lisp
(defvar *start* nil "When the window opened, in internal time units.")

(defun elapsed-ms ()
  (unless *start* (setf *start* (get-internal-real-time)))
  (floor (* 1000 (- (get-internal-real-time) *start*)) internal-time-units-per-second))

(defun status-line ()
  (let ((seconds (floor (elapsed-ms) 1000)))
    (format nil "Open ~d:~2,'0d · frames drawn: ~d" (floor seconds 60) (mod seconds 60) *frames*)))
```

The display changes when the elapsed time reaches the next whole second, so that's how long the program may sleep:

```lisp
(defun ms-until-next-second ()
  (- 1000 (mod (elapsed-ms) 1000)))

(defun wait-for-event-or-timeout (ms)
  (cffi:foreign-funcall "SDL_WaitEventTimeout" :pointer (cffi:null-pointer) :int ms :int))

(defun idle (ctx r window)
  (set-pointer-state ctx *mouse-x* *mouse-y* nil)
  (update-scroll-containers ctx 0 *wheel*)
  (setf *wheel* 0)
  (frame ctx r window)
  (cond ((animating-p ctx)
         (setf *frames-owed* 2))
        ((plusp *frames-owed*)
         (decf *frames-owed*))
        (t
         (wait-for-event-or-timeout (ms-until-next-second))
         (setf *frames-owed* 2))))
```

When the timeout expires, `SDL_WaitEventTimeout` returns with the queue still empty, `with-event-loop` calls `idle` again, and the frame shows the new second. Waking on a timeout also draws the two owed frames. That's harmless, and keeping one rule is simpler.

```
ON-DEMAND> (run)
```

![The status line showing how long the window has been open](tutorial-on-demand-5.png)

Leave the mouse alone. The time ticks over each second, and the frame count rises by three each time: the frame for the new second and the two owed ones.

## Where to go next

- Waking from another thread: any event ends the wait, so a background job, such as a download, can wake the program by pushing one. SDL's `SDL_PushEvent` may be called from any thread. cl-sdl2's `register-user-event-type` and `push-user-event` give you an event type of your own, handled by a `with-event-loop` clause with its name.
- Text fields: the caret of the text field in `clay-layout/widgets` blinks every 0.53 seconds while the field has focus. When `wants-text-input-p` is true, wake at least that often, as the timer section does for the clock.
- Several deadlines: compute each one's time left and pass the smallest to `SDL_WaitEventTimeout`.
- The [API reference](../docs/reference.md) describes `animating-p`, scrolling and transitions.
