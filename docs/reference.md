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

# Package `clay-layout`

System `clay-layout`. The layout engine: no drawing, no windowing.

## Contexts and frames

A context persists across frames. Each frame, declare the UI inside `with-layout`, then read the render commands it returns.

### `make-context` *function*

`(make-context &key measure-fn error-fn (culling t))`

Return a layout context, which keeps the text cache, element records and pools across frames.  :MEASURE-FN is required: a function of (STRING START END TEXT-CONFIG) returning the width and height of that part of STRING.  :ERROR-FN, a function of (TYPE MESSAGE), receives problems such as :DUPLICATE-ID; by default it signals a warning.  It can only be given here: there is no exported accessor to read or change it later.  :CULLING (true by default) omits render commands for elements outside the window.

The accessors `context-measure-fn` and `context-culling` read and set those two options.

### `with-layout` *macro*

`(with-layout (ctx width height &key dt)
  &body
  body)`

Lay out the elements BODY declares inside a WIDTH by HEIGHT window and return the render commands as two values, a vector and a count: draw (SVREF COMMANDS 0) .. (SVREF COMMANDS (1- COUNT)) in order, or use DO-RENDER-COMMANDS.  CTX persists across frames (it owns the text cache, element records and pools).  Fit sizing runs as elements close; the rest runs when BODY finishes.  DT is the time since the last frame in seconds, which drives transitions; if omitted it is measured.

### `do-render-commands` *macro*

`(do-render-commands (var ctx)
  &body
  body)`

Run BODY for each render command of CTX's most recent layout, in drawing order.

## Declaring elements

Element ids are symbols, `idi` keys or `local-id` markers. An element declared without an id gets an automatic fixnum key.

### `with-element` *macro*

`(with-element (&key id layout background corner-radius border overlay image custom user-data aspect-ratio offset-x offset-y on-hover hover-data floating float-x float-y z-index transition)
  &body
  body)`

Declare an element: open it, evaluate the options and BODY (which declares its children), then close it (CLAY()).  Return the element's key.  The element is open while these options are evaluated, so they may use HOVERED, PRESSED, CLICKED and HELD:

```text
  (with-element (:id :ok :background (if (hovered) *light* *dark*)) ...)
  ID          a symbol ('sidebar or :sidebar), (IDI 'row i), (LOCAL-ID 'label),
              or NIL for an automatic id
  LAYOUT      a LAYOUT (defaults to a shared default)
  BACKGROUND  a COLOR: emits a :rectangle command
  ASPECT-RATIO  width / height (e.g. 16/9): the element keeps this shape.
              Size one axis (FIXED, GROW, PERCENT) and the other follows.
  OFFSET-X, OFFSET-Y  numbers: shift the children of a clipping element by
              this much this frame, on top of the layout's CHILD-OFFSET and
              any managed scroll position (Clay's clip.childOffset, but
              without building a new LAYOUT each frame).  For a header that
              follows another container's scroll, parallax, eased scrolling,
              overscroll.  Ignored when the layout doesn't clip, as in Clay.
  FLOATING    a FLOATING config (MAKE-FLOATING): take this element out of the
              layout and place it relative to its parent, another element or
              the window, drawn in z order (tooltips, menus, dialogs).
  FLOAT-X, FLOAT-Y  numbers added to the floating offset this frame (e.g.
              a tooltip at the mouse, a dragged window), and Z-INDEX, a
              fixnum replacing the config's (e.g. raise a clicked window),
              without making a new FLOATING config each frame.
  TRANSITION  a TRANSITION config (MAKE-TRANSITION): animate changes to this
              element's position, size, colors and border, and optionally
              its appearance and disappearance.  Give the element an explicit
              id: the animation is kept by id across frames.
  ON-HOVER    a function (or symbol) called as (fn ctx key hover-data) by
              SET-POINTER-STATE whenever the pointer is over this element
              (Clay_OnHover).  HOVER-DATA is passed through, so a shared,
              non-closure function needs no per-frame allocation.
  CORNER-RADIUS, BORDER, OVERLAY (a COLOR), IMAGE and CUSTOM (anything
  non-NIL, passed through to the renderer), USER-DATA (copied to every
  command this element emits).
```

### `text` *function*

`(text string text-config &key user-data)`

Declare a text element under the open element and return its automatic key (CLAY_TEXT).  STRING is not copied: render commands point into it, so don't modify it until they have been drawn.

### `idi` *function*

`(idi symbol index)`

Return the canonical key (SYMBOL INDEX), for one id per item of a loop (CLAY_IDI).  The same arguments return the same object, so only the first call allocates.

### `local-id` *function*

`(local-id symbol)`

Return a marker for an id that is unique only within its parent (CLAY_ID_LOCAL).  The element's key becomes (parent-key SYMBOL), which LOCAL-KEY looks up.  Only the first call allocates.

### `local-key` *function*

`(local-key ctx parent-id label)`

Return the key of the element declared with (LOCAL-ID LABEL) under PARENT-ID, for FIND-RECORD and GET-ELEMENT-DATA, or NIL if there is none.

## Layouts and sizing

Sizings describe one axis of an element. Configuration objects (layouts, sizings, colors, borders, corner radii, text configs, floating and transition configs) are meant to be built once and reused every frame. The library never modifies one it was given. Colors and borders have SETF-able slots; setting one changes every element that uses it.

### `make-layout` *function*

`(make-layout &key width height padding-left padding-right padding-top padding-bottom child-gap direction align-x align-y clip-x clip-y child-offset-x child-offset-y scroll)`

Return a layout.  Keyword arguments, with their defaults:

```text
  :WIDTH, :HEIGHT        a sizing from FIT, GROW, FIXED or PERCENT; (FIT)
  :PADDING-LEFT, :PADDING-RIGHT, :PADDING-TOP, :PADDING-BOTTOM   0.0
  :CHILD-GAP             space between children; 0.0
  :DIRECTION             :LEFT-TO-RIGHT or :TOP-TO-BOTTOM
  :ALIGN-X               :LEFT, :CENTER or :RIGHT
  :ALIGN-Y               :TOP, :CENTER or :BOTTOM
  :CLIP-X, :CLIP-Y       clip the children to the element on that axis; NIL
  :CHILD-OFFSET-X, :CHILD-OFFSET-Y   shift the children of a clipping
                         element; 0.0
  :SCROLL                keep a scroll position for a clipping element and
                         shift its children by it (see
                         UPDATE-SCROLL-CONTAINERS); NIL
```

Padding, gaps and offsets must be single-floats.

### `fit` *function*

`(fit &key (min 0.0) (max +max-float+))`

Return a sizing that fits the element's content, clamped to MIN and MAX. With no arguments, return a shared instance.

### `grow` *function*

`(grow &key (min 0.0) (max +max-float+))`

Return a sizing that fits the content, then takes a share of the parent's spare space, clamped to MIN and MAX.  With no arguments, return a shared instance.

### `fixed` *function*

`(fixed px)`

Return a sizing of exactly PX layout units.

### `percent` *function*

`(percent p)`

Return a sizing of P (0 to 1) times the parent's size along that axis, less the parent's padding and child gaps.

## Colors, borders and corner radii

### `color` *structure*

A color with channels R, G, B and A, each 0 to 255.  The renderer decides how to interpret them.  The slots can be set with SETF; the library never does so to a color it was given, and setting one changes every element that uses it.

Accessors: `color-r`, `color-g`, `color-b`, `color-a`.

### `rgba` *function*

`(rgba red green blue &optional (alpha 255))`

Return a color with channels RED, GREEN, BLUE and ALPHA, each 0 to 255. ALPHA defaults to 255.

### `border` *structure*

Border widths and a color.  Borders are drawn inside the element's box. BETWEEN-CHILDREN draws dividers between children, along the layout direction. The slots can be set with SETF; the library never does so to a border it was given, and setting one changes every element that uses it.

Accessors: `border-color`, `border-left`, `border-right`, `border-top`, `border-bottom`, `border-between-children`.

### `make-border` *function*

`(make-border &key color left right top bottom between-children)`

Return a border.  :COLOR (black by default) and the widths :LEFT, :RIGHT, :TOP, :BOTTOM and :BETWEEN-CHILDREN (each 0 by default).

### `corner-radius` *structure*

Accessors: `corner-radius-top-left`, `corner-radius-top-right`, `corner-radius-bottom-left`, `corner-radius-bottom-right`.

### `make-corner-radius` *function*

`(make-corner-radius &key top-left top-right bottom-left bottom-right)`

Return a corner radius.  :TOP-LEFT, :TOP-RIGHT, :BOTTOM-LEFT and :BOTTOM-RIGHT are radii in layout units, each 0 by default.

### `corner-radius` *function*

`(corner-radius r)`

Return a corner radius of R on all four corners.

## Text and fonts

A font is an identity, not a loaded file: the renderer associates files with fonts (see `register-font-file`) and may keep its own data in `font-handle`.

### `font` *function*

`(font family &key (weight :regular) (style :normal) features)`

Return the canonical font for FAMILY, WEIGHT, STYLE and FEATURES, creating it on first use.  The same arguments always return the same object, so it can be called anywhere, including every frame.

Accessors of a font: `font-family`, `font-weight`, `font-style`, `font-features`, `font-handle`; predicate `font-p`.

### `make-text-config` *function*

`(make-text-config &key font font-size letter-spacing line-height wrap align color)`

Return a text config.  Keyword arguments, with their defaults:

```text
  :FONT            a FONT; (FONT :DEFAULT)
  :FONT-SIZE       a fixnum; 16
  :LETTER-SPACING  extra space between characters, a fixnum; 0
  :LINE-HEIGHT     a fixnum, or 0 for the font's own; 0
  :WRAP            :WORDS: the element can be narrowed below its text's
                   width, and then wraps at spaces; :NEWLINES or :NONE:
                   the element keeps its text's full width.  Text breaks
                   at newline characters in every mode, so :NEWLINES and
                   :NONE behave identically (as in Clay); :WORDS
  :ALIGN           :LEFT, :CENTER or :RIGHT within the element; :LEFT
  :COLOR           a COLOR; opaque black
```

Accessors of a text config: `text-config-font`, `text-config-font-size`, `text-config-letter-spacing`, `text-config-line-height`, `text-config-color`.

## Render commands

### `render-command` *structure*

One drawing instruction from the last layout.  The context reuses these structs every frame, so read them before the next WITH-LAYOUT.  Fields:

```text
  TYPE         :RECTANGLE, :BORDER, :TEXT, :IMAGE, :CUSTOM, :SCISSOR-START,
               :SCISSOR-END, :OVERLAY-START or :OVERLAY-END
  ID           the element's key; PART numbers its text lines and dividers
  X Y W H      the box, in layout units
  COLOR        fill, text, tint or overlay color, or NIL
  CORNER-RADIUS, BORDER   for :RECTANGLE, :BORDER and :IMAGE
  CLIP-X CLIP-Y           the clipped axes of a :SCISSOR-START
  TEXT TEXT-START TEXT-LENGTH TEXT-CONFIG   one line of a :TEXT
  DATA         WITH-ELEMENT's :IMAGE or :CUSTOM object
  USER-DATA    WITH-ELEMENT's or TEXT's :USER-DATA
  Z-INDEX      the z-index of the tree the element belongs to
```

Accessors: `render-command-type`, `render-command-id`, `render-command-part`, `render-command-x`, `render-command-y`, `render-command-w`, `render-command-h`, `render-command-color`, `render-command-corner-radius`, `render-command-border`, `render-command-clip-x`, `render-command-clip-y`, `render-command-text`, `render-command-text-start`, `render-command-text-length`, `render-command-text-config`, `render-command-data`, `render-command-user-data`, `render-command-z-index`.

## Element records

Boxes and other facts from the most recent layout, looked up by id. Records of ids not declared in a frame are dropped at the end of it.

### `get-element-data` *function*

`(get-element-data ctx id)`

Return element ID's box from the most recent layout as five values: X, Y, W, H and whether ID was found (Clay_GetElementData).

### `find-record` *function*

`(find-record ctx id)`

Return the ELEMENT-RECORD for ID, or NIL.  ID is a symbol, an IDI key, a key from LOCAL-KEY, or a key returned by WITH-ELEMENT or TEXT.

### `element-record` *structure*

What the context remembers about an element id between frames: its box from the most recent layout (X Y W H), the GENERATION it was last declared in, whether it APPEARED-THIS-FRAME-P, and whether its id was declared twice (COLLISION-P).  See FIND-RECORD and GET-ELEMENT-DATA.

Accessors: `element-record-key`, `element-record-x`, `element-record-y`, `element-record-w`, `element-record-h`, `element-record-generation`, `element-record-appeared-this-frame-p`, `element-record-collision-p`.

## Pointer input

Call `set-pointer-state` once per frame before `with-layout`; feed button events with `pointer-button-event` as they arrive. Queries answer from the previous layout. The `-p` functions take an id; `hovered`, `pressed`, `clicked` and `held` work on the element being declared.

### `set-pointer-state` *function*

`(set-pointer-state ctx x y down-p &key right-down-p middle-down-p)`

Report the pointer at X, Y (layout coordinates) and whether each button is down: the left if DOWN-P, the right and middle if RIGHT-DOWN-P and MIDDLE-DOWN-P (Clay_SetPointerState).  Call once per frame, before WITH-LAYOUT. Finds the elements under the pointer in the last layout, advances each button through :released -> :pressed-this-frame -> :pressed -> :released-this-frame -> :released, then calls the :ON-HOVER functions of the elements under the pointer, outermost first.  (Clay calls them before advancing the button, so they see the previous state; here a hover function can test CLICKED-P for this frame.) A button can be polled through these arguments, as in Clay, or fed by POINTER-BUTTON-EVENT, after which its argument here is ignored (pass NIL). Events are better when the platform delivers them: a press and release that both happen between two polls are invisible to polling.

### `pointer-button-event` *function*

`(pointer-button-event ctx button down-p &optional x y)`

Report that BUTTON (:LEFT, :RIGHT or :MIDDLE) went down (DOWN-P true) or up, at (X, Y) if given, else where the last SET-POINTER-STATE put the pointer (pass the event's position when you have it).  Call from your event loop as events arrive, between frames.  Once a button has had an event, SET-POINTER-STATE takes its state from these events instead of its argument, and no press is lost: changes are queued and reported one per frame, so a click that starts and ends between two frames is seen as :PRESSED-THIS-FRAME, then :RELEASED-THIS-FRAME on the next frame (a click registers one frame late; CLICKED-P works).  Each press is hit-tested at its own position against the layout on screen, so CLICKED-P and HELD-P use what was under the pointer when the button went down.  A repeated event (down while already down) is ignored.

### `pointer-state` *function*

`(pointer-state ctx &optional (button :left))`

Return the pointer's position and BUTTON's state as three values: X, Y and one of :PRESSED-THIS-FRAME, :PRESSED, :RELEASED-THIS-FRAME or :RELEASED (Clay_GetPointerState).

### `pointer-down-p` *function*

`(pointer-down-p ctx &optional (button :left))`

Return true if BUTTON is down (pressed this frame or earlier).

### `pointer-pressed-p` *function*

`(pointer-pressed-p ctx &optional (button :left))`

Return true if BUTTON went down this frame.

### `pointer-released-p` *function*

`(pointer-released-p ctx &optional (button :left))`

Return true if BUTTON came up this frame.

### `pointer-over` *function*

`(pointer-over ctx id)`

Return true if element ID is under the pointer as of the last SET-POINTER-STATE (Clay_PointerOver).  Clipped-away parts don't count.

### `pointer-over-ids` *function*

`(pointer-over-ids ctx)`

Return the keys of the elements under the pointer as two values: a vector KEYS and a COUNT (Clay_GetPointerOverIds).  The first COUNT entries are the elements under the pointer: tree by tree from the bottom z up, each tree outermost first, so the last is the topmost, innermost element.  (Clay lists the top tree first.)  Valid until the next SET-POINTER-STATE.

### `pressed-p` *function*

`(pressed-p ctx id &optional (button :left))`

Return true if BUTTON went down this frame with the pointer over ID.

### `clicked-p` *function*

`(clicked-p ctx id &optional (button :left))`

Return true if BUTTON came up this frame over element ID after going down over ID.  A press that starts on one element and is released on another clicks neither; dragging off an element and back still clicks it.

### `held-p` *function*

`(held-p ctx id &optional (button :left))`

Return true if BUTTON is down after going down over element ID, wherever the pointer is now.  For a pressed look, or for dragging a slider thumb or a splitter.

### `hovered` *function*

`(hovered)`

Return true if the element being declared is under the pointer.  Use inside WITH-ELEMENT's options or body; answers from the last layout, like POINTER-OVER (Clay_Hovered).

### `pressed` *function*

`(pressed &optional (button :left))`

Return true if BUTTON went down over the element being declared this frame.  PRESSED-P for use inside WITH-ELEMENT's options or body.

### `clicked` *function*

`(clicked &optional (button :left))`

Return true if the element being declared was clicked with BUTTON. CLICKED-P for use inside WITH-ELEMENT's options or body.

### `held` *function*

`(held &optional (button :left))`

Return true if BUTTON is held after a press on the element being declared.  HELD-P for use inside WITH-ELEMENT's options or body.

## Scrolling

An element whose layout clips and has `:scroll t` is a managed scroll container: the context keeps its position and offsets its children.

### `update-scroll-containers` *function*

`(update-scroll-containers ctx delta-x delta-y &key (dt (/ 1.0 60)) (drag-scrolling t))`

Move the managed scroll containers by this frame's wheel and drag input (Clay_UpdateScrollContainers).  Call once per frame after SET-POINTER-STATE and before WITH-LAYOUT.

```text
  DELTA-X, DELTA-Y  this frame's wheel movement (each unit scrolls 10 points,
                    as in Clay; positive Y moves the content down, like SDL's
                    wheel and Clay)
  DT                seconds since the last frame (drag momentum timing)
  DRAG-SCROLLING    if true, pressing and dragging scrolls (touch style), with
                    momentum after release
```

Each axis of the wheel and drag goes to the innermost scroll container under the pointer that can scroll on that axis (its content overflows it there). Momentum decays by 5% per call, so it is frame-rate dependent, as in Clay.

### `get-scroll-container-data` *function*

`(get-scroll-container-data ctx id)`

Return ten values describing scroll container ID: SCROLL-X SCROLL-Y WIDTH HEIGHT CONTENT-WIDTH CONTENT-HEIGHT FOUND-P DRAGGING-P MOMENTUM-X MOMENTUM-Y (Clay_GetScrollContainerData).  The scroll position is <= 0 on each axis.  Sizes are from the last layout; position and motion are as of the last UPDATE-SCROLL-CONTAINERS.  DRAGGING-P is true while a press-and-drag is scrolling it; MOMENTUM-X/Y are the fling speed, in points per update.

### `set-scroll-position` *function*

`(set-scroll-position ctx id x y)`

Scroll container ID to (X, Y) (each <= 0; e.g. y = -(content-height - height) for the bottom), clamped to its last-known content size, stopping any momentum.  Takes effect at the next layout.  Returns T if ID is a scroll container.  (Clay hands out a pointer to its scroll position instead.)

### `scroll-settled-p` *function*

`(scroll-settled-p ctx id)`

Return true if scroll container ID is neither being dragged nor coasting: the moment to snap it, e.g. to a page, with SET-SCROLL-POSITION. Return NIL if ID isn't a scroll container.

## Floating elements

### `floating` *structure*

Where a floating element is placed and how it is drawn and hit-tested. Read-only and shared; see MAKE-FLOATING.

### `make-floating` *function*

`(make-floating &key attach-to parent-id element-point parent-point offset-x offset-y expand-w expand-h z-index pointer-capture clip-to)`

Return a floating config for WITH-ELEMENT's :FLOATING.  An element with one is taken out of its parent's layout and placed relative to a target. Keyword arguments, with their defaults:

```text
  :ATTACH-TO        :PARENT, :ROOT (the window) or :ELEMENT (the element
                    whose id is :PARENT-ID); :PARENT
  :ELEMENT-POINT, :PARENT-POINT   which point of the element goes on which
                    point of the target: :LEFT-TOP, :CENTER-CENTER,
                    :RIGHT-BOTTOM and the other six; :LEFT-TOP
  :OFFSET-X, :OFFSET-Y   added to that position; 0
  :EXPAND-W, :EXPAND-H   grow the element's box on each side without moving
                    its children; 0
  :Z-INDEX          drawing order among trees (the main tree is 0); 0
  :POINTER-CAPTURE  :CAPTURE (elements underneath get no pointer events
                    where this tree is hit) or :PASSTHROUGH; :CAPTURE
  :CLIP-TO          :NONE or :ATTACHED-PARENT (clipped like the target's
                    contents); :NONE
```

## Transitions

An element declared with `:transition` animates changes to its box, colors and border, and optionally its appearance and disappearance. Give it an explicit id. Handlers are called with an `animation`.

### `make-transition` *function*

`(make-transition &key (handler 'ease-out) (duration 0.25) (properties :position) (interaction :disable-while-moving) enter (enter-trigger :skip-on-first-parent-frame) exit (exit-trigger :skip-when-parent-exits) (exit-order :underneath))`

Return a transition config for WITH-ELEMENT's :TRANSITION.  Like the other configs it is read-only and shared.

```text
  PROPERTIES     what animates: :X :Y :POSITION :WIDTH :HEIGHT :SIZE :BOUNDS
                 :BACKGROUND :OVERLAY :BORDER-COLOR :BORDER-WIDTH :BORDER, or a
                 list of them.  Position animates when the element moves
                 within its parent (not when the parent moves, nor when the
                 window is resized); size when its size changes; colors and
                 border widths when the configured values change.
  DURATION       seconds, as passed to the handler.
  HANDLER        (fn animation) -> true when finished: sets the animation's
                 CURRENT state from its INITIAL and TARGET, ELAPSED and
                 DURATION.  EASE-OUT by default; see INTERPOLATE-ANIMATION.
  ENTER          (fn state properties) -> state: the state to animate FROM
                 when the element first appears (modify STATE, a copy of the
                 target, and return it).  NIL: appear without animating.
  ENTER-TRIGGER  :SKIP-ON-FIRST-PARENT-FRAME (no enter animation if the
                 parent appeared in the same frame, e.g. the whole panel
                 opened) or :TRIGGER-ON-FIRST-PARENT-FRAME.
  EXIT           (fn state properties) -> state: the state to animate TO after
                 the element stops being declared; it stays on screen
                 (without taking space or getting pointer events) until the
                 handler finishes.  NIL: disappear at once.
  EXIT-TRIGGER   :SKIP-WHEN-PARENT-EXITS or :TRIGGER-WHEN-PARENT-EXITS.
  EXIT-ORDER     where the exiting element is drawn among its old siblings:
                 :UNDERNEATH, :NATURAL (its old place) or :ABOVE.
  INTERACTION    :DISABLE-WHILE-MOVING (no pointer events while entering,
                 exiting or changing position) or :ALLOW (only while exiting).
```

### `transition` *structure*

How an element animates its changes, appearance and disappearance. Read-only and shared; see MAKE-TRANSITION.

### `transition-state` *structure*

The values a transition animates, as single-floats: the box (STATE-X, STATE-Y, STATE-WIDTH, STATE-HEIGHT), the background, overlay and border colors (STATE-BG-R .. STATE-BG-A, STATE-OVERLAY-R .. -A, STATE-BORDER-R .. -A, each 0 to 255) and the border widths (STATE-BORDER-LEFT, -RIGHT, -TOP, -BOTTOM, -BETWEEN).  Enter and exit functions receive one and return it.

Accessors: `state-x`, `state-y`, `state-width`, `state-height`, `state-bg-r`, `state-bg-g`, `state-bg-b`, `state-bg-a`, `state-overlay-r`, `state-overlay-g`, `state-overlay-b`, `state-overlay-a`, `state-border-r`, `state-border-g`, `state-border-b`, `state-border-a`, `state-border-left`, `state-border-right`, `state-border-top`, `state-border-bottom`, `state-border-between`.

### `make-transition-state` *function*

`(make-transition-state &key x y width height bg-r bg-g bg-b bg-a overlay-r overlay-g overlay-b overlay-a border-r border-g border-b border-a border-left border-right border-top border-bottom border-between)`

Return a transition state with every value 0.0 (or as given by the keyword argument named after the slot).

### `animation` *structure*

The running state of one element's transition, passed to its handler. ANIMATION-PHASE is :IDLE, :ENTERING, :TRANSITIONING or :EXITING.  The handler sets ANIMATION-CURRENT from ANIMATION-INITIAL and ANIMATION-TARGET (each a TRANSITION-STATE), ANIMATION-ELAPSED and ANIMATION-DURATION, for the properties ANIMATES-P reports.

Accessors: `animation-phase`, `animation-initial`, `animation-current`, `animation-target`, `animation-elapsed`.

### `animation-duration` *function*

`(animation-duration a)`

Return the duration in seconds of A's transition.

### `animates-p` *function*

`(animates-p a property)`

Return true if PROPERTY of A is animating now.  PROPERTY is one of :X :Y :WIDTH :HEIGHT :BACKGROUND :OVERLAY :BORDER-COLOR :BORDER-WIDTH, or a group such as :POSITION.  For handlers.

### `ease-out` *function*

`(ease-out a)`

Move A's current state along a cubic ease-out curve over the transition's duration, and return true when it is finished.  The default handler (Clay_EaseOut).

### `interpolate-animation` *function*

`(interpolate-animation a amount)`

Set A's CURRENT state AMOUNT of the way (0 to 1) from INITIAL to TARGET, for the properties animating now.  The building block for handlers:

```text
  (lambda (a) (let ((r (min 1.0 (/ (animation-elapsed a) (animation-duration a)))))
                (interpolate-animation a (my-curve r))
                (>= r 1.0)))
```

## Drawing on demand

For programs that lay out and draw only when something happens, rather than every frame.

### `animating-p` *function*

`(animating-p ctx)`

Return true if the last layout left something in motion that needs more frames without any new input: a transition in progress (including an element's exit) or a scroll container being dragged or coasting.  A program that draws only when events arrive keeps drawing while this is true.

# Package `clay-sdl2`

System `clay-layout/sdl2`. Draws render commands with SDL2 (cl-sdl2, cl-sdl2-ttf).

## The renderer

### `make-sdl-renderer` *function*

`(make-sdl-renderer renderer context &key custom-fn (antialias :auto))`

Return an SDL-RENDERER that draws CONTEXT's render commands with the cl-sdl2 RENDERER.  CUSTOM-FN, if given, is called as (CUSTOM-FN sdl-renderer command) for :custom commands; DRAW-COLOR and FILL-BOX help it apply overlays.  ANTIALIAS feathers the edges of rounded rectangles and borders: T or NIL, or :AUTO (the default), which is on except with SDL's software renderer.  Free it with DESTROY-SDL-RENDERER.

### `sdl-renderer` *structure*

Draws a clay-layout context's render commands with an SDL renderer. SDL-RENDERER-RENDERER is the cl-sdl2 renderer, SDL-RENDERER-SCALE the device pixels per layout unit, and SDL-RENDERER-CUSTOM-FN the function called for :CUSTOM commands.  Make one with MAKE-SDL-RENDERER.

Accessors: `sdl-renderer-renderer`, `sdl-renderer-scale`, `sdl-renderer-custom-fn`.

### `draw` *function*

`(draw r)`

Draw the render commands of R's context's most recent layout.  Call between SDL_RenderClear and SDL_RenderPresent.

### `destroy-sdl-renderer` *function*

`(destroy-sdl-renderer r)`

Free R's cached textures and foreign buffers.  The SDL renderer itself is not destroyed.

## Fonts and measurement

### `register-font-file` *function*

`(register-font-file font path &key bold)`

Use the TrueType or OpenType file at PATH for FONT, e.g. (font :dejavu :weight :bold), and return FONT.  Signal an error if PATH doesn't exist.

If BOLD is true, draw and measure the font with SDL_ttf's synthetic bold style, which thickens every glyph.  Use it when there is no bold file, such as for macOS's SF Pro, which ships only as a variable font that SDL2_ttf draws at its regular weight:

```text
  (register-font-file (font :ui :weight :bold) "/System/Library/Fonts/SFNS.ttf" :bold t)
```

### `measure-text` *function*

`(measure-text string start end text-config)`

Return the width and height of STRING from START to END in TEXT-CONFIG's font and size.  A measure function for MAKE-CONTEXT; the font must have been given a file with REGISTER-FONT-FILE.

## High-DPI displays

### `update-scale` *function*

`(update-scale r window)`

Match the renderer to WINDOW's pixel density and return the window's size in points, (values width height), which is what to lay out in.  Call once per frame before WITH-LAYOUT: the density changes when the window moves to another display.  Create the window with the :ALLOW-HIGHDPI flag.

### `set-scale` *function*

`(set-scale r scale)`

Draw with SCALE device pixels per layout unit, and return SCALE. Usually called through UPDATE-SCALE.

## Custom drawing

For the function given as `:custom-fn`.

### `draw-color` *function*

`(draw-color r color)`

Return COLOR as a packed #xRRGGBBAA fixnum with any open overlays mixed in.  For custom drawing functions.

### `fill-box` *function*

`(fill-box r x y w h color)`

Fill the rectangle X, Y, W, H (layout units) with COLOR, mixing in any open overlays.  For custom drawing functions.

# Package `clay-widgets`

System `clay-layout/widgets`. Widgets built on clay-layout, independent of the platform.

## Widget state and focus

### `make-widgets` *function*

`(make-widgets context &key clipboard-get clipboard-set)`

Return widget state for the layout CONTEXT.  CLIPBOARD-GET (no arguments, returns a string or NIL) and CLIPBOARD-SET (one string) connect copy and paste to the system clipboard; without them a private clipboard is used.

### `widgets` *structure*

Widget state shared by all widgets of one layout context: the context (WIDGETS-CONTEXT), the id of the widget with keyboard focus (WIDGETS-FOCUS), each text field's state, and the clipboard functions. Make one with MAKE-WIDGETS.

Accessors: `widgets-context`, `widgets-focus`.

### `focus` *function*

`(focus w id)`

Give the keyboard to the widget ID.

### `blur` *function*

`(blur w)`

Take the keyboard away from whichever widget has it.

### `wants-text-input-p` *function*

`(wants-text-input-p w)`

Return true while a text field has focus: when the platform's text input (SDL_StartTextInput), which also enables IME composition, should be on.

### `caret-rect` *function*

`(caret-rect w)`

Return the focused field's caret as four values, X, Y, WIDTH and HEIGHT in layout coordinates from the last layout, or NIL if no field has focus: where an IME should show its candidate window.

## Text fields

### `make-text-field-style` *function*

`(make-text-field-style ctx text-config &key (width (grow)) (padding-x 8) (padding-y 6) (background (rgba 255 255 255)) (border (make-border :color (rgba 200 204 214) :left 1 :right 1 :top 1 :bottom 1)) (focus-border (make-border :color (rgba 80 110 200) :left 2 :right 2 :top 2 :bottom 2)) (corner-radius (corner-radius 5)) (placeholder-color (rgba 150 154 165)) (caret-color (text-config-color text-config)) (selection-color (rgba 80 130 230 90)))`

Return a text field style, to build once and share.  TEXT-CONFIG gives the font; the field uses a copy with :WRAP :NONE, so its text is never narrowed to fit (fields hold one line: typed and pasted newlines are dropped).  The keyword arguments set the width, padding, colors, borders and corner radius.  CTX's measure function sizes the field to one line of that font, so register the font first. SELECTION-COLOR is drawn over the text, so keep it translucent.

### `text-field-style` *structure*

The look of a text field: layout, text configs, colors and border. Shared; make one with MAKE-TEXT-FIELD-STYLE.

### `text-field` *function*

`(text-field w id style &key (initial "") placeholder password max-length)`

Declare a single-line text field with element id ID (a symbol or IDI key: it keys the field's state, so it must be stable).  Call inside WITH-LAYOUT, every frame.  Returns (values text changed-p submitted-p): the current text, whether it changed since the last call, and whether Enter was pressed.  INITIAL is the starting text (first frame only). PASSWORD draws * for each character and refuses to copy.  MAX-LENGTH caps the number of characters. Mouse: a press focuses the field and places the caret; dragging selects. A press anywhere else drops focus.

### `text-field-value` *function*

`(text-field-value w id)`

Return the text of field ID, or NIL if it hasn't been declared yet.

### `set-text-field-value` *function*

`(set-text-field-value w id string)`

Replace the text of field ID (e.g. clear it after Enter); the caret goes to the end.  Not reported as a change.

## Keyboard input

Call these from the event loop, between frames.

### `widget-text-input` *function*

`(widget-text-input w string)`

Insert STRING (typed or IME-composed text) into the focused field, replacing its selection.  Control characters are dropped.

### `widget-key` *function*

`(widget-key w key &key shift word)`

Apply an editing key to the focused field.  KEY is one of

```text
  :LEFT :RIGHT :HOME :END        move; with SHIFT, extend the selection;
                                 with WORD, by whole words (Ctrl on
                                 Windows/Linux, Option on macOS)
  :BACKSPACE :DELETE             delete the selection, or a character (a
                                 word with WORD) before / after the caret
  :SELECT-ALL :COPY :CUT :PASTE  the usual shortcuts
  :ENTER                         TEXT-FIELD reports SUBMITTED next frame
  :ESCAPE                        drop focus
```

Returns true if a focused field used the key.

# Package `clay-widgets-sdl2`

System `clay-layout/widgets-sdl2`. Connects clay-widgets to SDL2 keyboard events, text input and the clipboard.

## SDL2 input

### `make-sdl-widgets` *function*

`(make-sdl-widgets context)`

Return widget state for CONTEXT whose copy and paste use the system clipboard.

### `handle-sdl-key` *function*

`(handle-sdl-key ui keysym)`

Apply the SDL key event KEYSYM to the focused text field.  Return true if the field used it, so the application can ignore it.

### `sync-sdl-text-input` *function*

`(sync-sdl-text-input ui)`

Turn SDL text input, and with it IME composition, on while a text field has focus and off otherwise, and put the IME candidate window at the caret. Call once per frame after laying out.  SDL2 starts with text input on, so the first call turns it off until a field is focused.

### `sdl-clipboard-get` *function*

`(sdl-clipboard-get)`

Return the system clipboard's text, or NIL.

### `sdl-clipboard-set` *function*

`(sdl-clipboard-set string)`

Put STRING on the system clipboard.

