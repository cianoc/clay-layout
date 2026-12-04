# Tutorial: an animated accordion

You'll build an FAQ accordion: a list of questions where clicking one opens its answer below it. You start with a version that opens instantly, then animate it step by step:

- the answer's height grows and shrinks, and the questions below slide along with it
- the question rows fade between colors when hovered or opened
- the answer text fades in as the section opens and out as it closes

All three use transitions. An element declared with `:transition` doesn't jump to a new position, size or color: the library notices the change and animates from the old value to the new one over a duration you choose. You don't write any animation code for the common cases. You change what the layout says and the transition does the rest.

The tutorial assumes you can open a window with the SDL renderer and handle clicks; the [task list tutorial](tutorial.md) covers both.

## Setup

```lisp
(ql:quickload "clay-layout/sdl2")

(defpackage :accordion
  (:use :cl :clay-layout :clay-sdl2))

(in-package :accordion)

(defparameter *regular-file*
  #+darwin "/System/Library/Fonts/SFNS.ttf"
  #-darwin "/usr/share/fonts/truetype/dejavu/DejaVuSans.ttf")
(defparameter *bold-file*
  #+darwin "/System/Library/Fonts/SFNS.ttf"
  #-darwin "/usr/share/fonts/truetype/dejavu/DejaVuSans-Bold.ttf")
```

On macOS this uses SF Pro, the system font. macOS has it only as one variable font file containing every weight, and SDL2_ttf draws such a file at its regular weight, so both variables name the same file. When they do, `run` registers the bold font with `:bold t`, which has the renderer thicken the glyphs itself; the [task list tutorial](tutorial.md) explains how to use SF Pro's real bold instead, if you install it from Apple. Elsewhere it uses DejaVu Sans; point the variables at another regular and bold pair if you don't have it.

The window code is the same as in the task list tutorial. `with-layout`, called in `ui`, measures the time since the previous frame and uses it to advance animations, so the loop needs nothing extra.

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
    (sdl2:with-window (window :title "FAQ" :w 480 :h 440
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

On macOS, start it with `(sdl2:make-this-thread-main #'run)` if the window doesn't appear.

## Build the accordion without animation

Each section has a question, an answer and whether it is open:

```lisp
(defstruct section question answer open)

(defparameter *sections*
  (list (make-section :question "How long does delivery take?"
                      :answer "Standard delivery takes five to seven working days. Express orders placed before 2 pm arrive in two days.")
        (make-section :question "Can I change my order?"
                      :answer "You can change or cancel an order until it ships. Open the order from your account page and choose Edit.")
        (make-section :question "Do you ship abroad?"
                      :answer "We ship to most countries in Europe and North America. Duties and taxes are shown at checkout.")
        (make-section :question "How do returns work?"
                      :answer "Return any unused item within 30 days for a full refund. The return label is free.")))
```

The accordion is a white panel with a thin border and a divider between sections, drawn by the border's `:between-children` width. Each section is a column holding a header row (the question and a `+` or `−`) and, when open, the answer. The answer's text config keeps the default `:wrap :words`, so it wraps to the panel's width.

```lisp
(defparameter *page*
  (make-layout :width (grow) :height (grow) :direction :top-to-bottom :child-gap 14.0
               :padding-left 24.0 :padding-right 24.0 :padding-top 24.0 :padding-bottom 24.0))
(defparameter *panel* (make-layout :width (grow) :direction :top-to-bottom))
(defparameter *panel-border*
  (make-border :color (rgba 215 218 226) :left 1 :right 1 :top 1 :bottom 1 :between-children 1))
(defparameter *section* (make-layout :width (grow) :direction :top-to-bottom))
(defparameter *header*
  (make-layout :width (grow) :child-gap 10.0 :align-y :center
               :padding-left 14.0 :padding-right 14.0 :padding-top 12.0 :padding-bottom 12.0))
(defparameter *spacer* (make-layout :width (grow)))
(defparameter *body-open*
  (make-layout :width (grow) :padding-left 14.0 :padding-right 14.0
               :padding-top 2.0 :padding-bottom 14.0))

(defparameter *heading*
  (make-text-config :font (font :ui :weight :bold) :font-size 20 :color (rgba 30 32 40)))
(defparameter *question*
  (make-text-config :font (font :ui :weight :bold) :font-size 15 :color (rgba 30 32 40)))
(defparameter *answer*
  (make-text-config :font (font :ui) :font-size 14 :line-height 20 :color (rgba 70 74 85)))

(defun section-view (section index)
  (with-element (:layout *section*)
    (with-element (:id (idi 'header index) :layout *header*
                   :background (if (hovered) (rgba 246 247 250) (rgba 255 255 255)))
      (when (clicked)
        (setf (section-open section) (not (section-open section))))
      (text (section-question section) *question*)
      (with-element (:layout *spacer*))
      (text (if (section-open section) "−" "+") *question*))
    (when (section-open section)
      (with-element (:layout *body-open*)
        (text (section-answer section) *answer*)))))

(defun ui (ctx width height)
  (with-layout (ctx width height)
    (with-element (:id :page :layout *page* :background (rgba 244 245 248))
      (text "Frequently asked questions" *heading*)
      (with-element (:id :panel :layout *panel* :background (rgba 255 255 255)
                     :border *panel-border* :corner-radius (corner-radius 8))
        (loop for section in *sections*
              for i from 0
              do (section-view section i))))))
```

```
ACCORDION> (run)
```

Click "Can I change my order?":

![The second section open](tutorial-transitions-1.png)

The answer appears at once and the sections below jump down to make room. Click the question again to close it, and close the window.

## Animate the height

The answer can't animate while it only exists when open: on the frame it appears there is no earlier size to animate from. So the body is now always declared, and what changes is its layout. A closed body has a height of `(fixed 0)`. An open one fits its text. `:clip-y t` keeps the text inside the body while it is shorter than the text, so it doesn't spill over the next question.

```lisp
(defparameter *body-open*
  (make-layout :width (grow) :clip-y t :padding-left 14.0 :padding-right 14.0
               :padding-top 2.0 :padding-bottom 14.0))
(defparameter *body-closed*
  (make-layout :width (grow) :height (fixed 0) :clip-y t
               :padding-left 14.0 :padding-right 14.0))
```

The closed layout has the same left and right padding as the open one, so the text wraps at the same width in both and only the height changes.

A transition config says which properties animate and for how long:

```lisp
(defparameter *open-close* (make-transition :properties :height :duration 0.25))
```

The body gets an id and the transition:

```lisp
(defun section-view (section index)
  (with-element (:layout *section*)
    (with-element (:id (idi 'header index) :layout *header*
                   :background (if (hovered) (rgba 246 247 250) (rgba 255 255 255)))
      (when (clicked)
        (setf (section-open section) (not (section-open section))))
      (text (section-question section) *question*)
      (with-element (:layout *spacer*))
      (text (if (section-open section) "−" "+") *question*))
    (with-element (:id (idi 'body index) :transition *open-close*
                   :layout (if (section-open section) *body-open* *body-closed*))
      (text (section-answer section) *answer*))))
```

Every element with a transition needs an explicit id. The animation's state is kept by id from one frame to the next, the same way the pointer state is.

```
ACCORDION> (run)
```

Click "Can I change my order?" again. This time the answer slides open over a quarter of a second. A frame from the middle of the animation:

![The second section halfway open](tutorial-transitions-2.png)

Only the body has a transition, yet the section, the panel and the questions below all move with it. On a frame where something is animating, the library lays out the interface twice. The first pass finds where every element should end up. Then each transition sets its element's current size on the way there, and a second pass lays everything out around those current sizes. The panel fits its children, so it follows the body's height, and the sections below are placed after it. Elements that aren't animating are still laid out normally, so they follow the ones that are.

Close the window.

## Animate colors

The header's background changes when the mouse enters or leaves it. A `:background` transition animates that change too. The open section's header now gets a light blue background, so the open question stands out:

```lisp
(defparameter *header-fade* (make-transition :properties :background :duration 0.15))

(defun header-color (section)
  (cond ((section-open section) (rgba 232 239 252))
        ((hovered) (rgba 246 247 250))
        (t (rgba 255 255 255))))
```

`hovered` refers to the element being declared, so `header-color` has to be called from within the header's options, where it is.

The default animation curve is `ease-out`: fast at the start, slowing toward the end. The `:handler` keyword replaces it. A handler is called every frame with an `animation` and must set the animation's current state, then return true once it is finished. `interpolate-animation` does the work: given a number from 0 to 1, it sets every animating property that far from where it started to where it is going. This handler starts slowly, speeds up and slows down again, which suits a panel opening:

```lisp
(defun ease-in-out (a)
  (let ((r (min 1.0 (/ (animation-elapsed a) (animation-duration a)))))
    (interpolate-animation a (if (< r 0.5)
                                 (* 4 r r r)
                                 (- 1 (/ (expt (- 2 (* 2 r)) 3) 2))))
    (>= r 1.0)))

(defparameter *open-close*
  (make-transition :properties :height :duration 0.3 :handler 'ease-in-out))

(defun section-view (section index)
  (with-element (:layout *section*)
    (with-element (:id (idi 'header index) :layout *header* :transition *header-fade*
                   :background (header-color section))
      (when (clicked)
        (setf (section-open section) (not (section-open section))))
      (text (section-question section) *question*)
      (with-element (:layout *spacer*))
      (text (if (section-open section) "−" "+") *question*))
    (with-element (:id (idi 'body index) :transition *open-close*
                   :layout (if (section-open section) *body-open* *body-closed*))
      (text (section-answer section) *answer*))))
```

```
ACCORDION> (run)
```

Open "Do you ship abroad?". Its header fades to blue while its answer opens, more slowly at the start and end than before. The previously open section stays open:

![Two sections open, with blue headers](tutorial-transitions-3.png)

Close the window.

## Fade the answer in and out

The last transition is for an element that appears and disappears. The answer text now goes inside an element that is declared only while the section is open. Its transition has an `:enter` function, which gives the state to animate from when the element first appears, and an `:exit` function, which gives the state to animate to after it stops being declared. During the exit the library keeps drawing the element until the animation finishes, even though your code no longer declares it.

Both functions receive a `transition-state`, a copy of the element's real state, and return it changed. Here both set the overlay color to the body's background at full opacity, so the text starts and ends hidden under a solid wash of the background color. The body gets that background color too, a light grey:

```lisp
(defun hidden (state properties)
  (declare (ignore properties))
  (setf (state-overlay-r state) 250.0
        (state-overlay-g state) 250.0
        (state-overlay-b state) 252.0
        (state-overlay-a state) 255.0)
  state)

(defparameter *fade*
  (make-transition :properties :overlay :duration 0.3 :enter 'hidden :exit 'hidden))

(defparameter *answer-box* (make-layout :width (grow)))

(defun section-view (section index)
  (with-element (:layout *section*)
    (with-element (:id (idi 'header index) :layout *header* :transition *header-fade*
                   :background (header-color section))
      (when (clicked)
        (setf (section-open section) (not (section-open section))))
      (text (section-question section) *question*)
      (with-element (:layout *spacer*))
      (text (if (section-open section) "−" "+") *question*))
    (with-element (:id (idi 'body index) :transition *open-close*
                   :background (rgba 250 250 252)
                   :layout (if (section-open section) *body-open* *body-closed*))
      (when (section-open section)
        (with-element (:id (idi 'answer index) :layout *answer-box* :transition *fade*)
          (text (section-answer section) *answer*))))))
```

The open body's height still comes from the text: when the answer element appears, the body's fitted height changes from 0 to the text's height, and the height transition animates that. When the section closes, the answer stops being declared and takes no more space, so the body's target is 0 again, while the exiting answer stays visible and fades out as the body shrinks.

```
ACCORDION> (run)
```

Close "Can I change my order?". The fade uses the default `ease-out` curve, which does most of its work early, so by the time the body is halfway closed the text has almost gone:

![The answer fading out while its section closes](tutorial-transitions-4.png)

## Where to go next

The [API reference](../docs/reference.md) lists everything `make-transition` accepts:

- Properties: `:position`, `:width`, `:height`, `:size`, `:bounds`, `:background`, `:overlay`, `:border-color`, `:border-width` and `:border`, or a list of them. Position animates when an element moves within its parent, such as a list being reordered.
- `:exit-order` decides whether an exiting element is drawn under, among or over its old siblings.
- `:interaction` decides whether an element can be hovered and clicked while it moves. By default it can't, so a sliding row doesn't flicker under the mouse.
- `:enter-trigger` and `:exit-trigger` decide what happens when the parent appears or disappears in the same frame: by default, a whole panel opening doesn't play every child's enter animation.
- The demo's pages use transitions for page switching, a carousel, a menu and a modal dialog.
