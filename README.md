# clay-layout

A Common Lisp port of [Clay](https://github.com/nicbarker/clay), the immediate-mode UI layout library written in C. Every frame you declare your interface as nested elements. clay-layout sizes and positions them with flexbox-like rules and returns a list of render commands for you to draw. An SDL2 renderer and a text field widget come with it.

```lisp
(with-layout (*ctx* 400 300)
  (with-element (:id :toolbar :layout *row* :background (rgba 230 232 240))
    (with-element (:id :icon :layout *icon* :background (rgba 200 60 60)))
    (text "Settings" *label*)))

(do-render-commands (c *ctx*) (print c))
;; #<RENDER-COMMAND :RECTANGLE :TOOLBAR 0.0 0.0 400.0 48.0>
;; #<RENDER-COMMAND :RECTANGLE :ICON 8.0 8.0 32.0 32.0>
;; #<RENDER-COMMAND :TEXT 1142115700 48.0 16.0 64.0 16.0 "Settings">
```

The engine follows Clay's layout algorithm. For scroll containers, floating elements and aspect ratio, its output has been compared with the C library's and matches. It adds a few things Clay doesn't have, such as click detection that doesn't miss fast clicks between frames. The [API reference](docs/reference.md) notes where it deliberately differs from Clay.

## Systems

| System | Package | Contents |
|---|---|---|
| `clay-layout` | `clay-layout` | The layout engine: sizing, text wrapping, scrolling, floating elements, pointer input, transitions. No dependencies. |
| `clay-layout/sdl2` | `clay-sdl2` | Draws render commands with SDL2, with HiDPI support. |
| `clay-layout/widgets` | `clay-widgets` | A single-line text field with selection, clipboard, placeholder text and password masking. Independent of the platform. |
| `clay-layout/widgets-sdl2` | `clay-widgets-sdl2` | SDL2 keyboard, text input and clipboard for the widgets. |
| `clay-layout/demo` | `clay-sdl2-demo` | A five-page demo window. |

## Installation

clay-layout isn't in Quicklisp. Clone it where ASDF can find it, such as `~/common-lisp/` or `~/quicklisp/local-projects/`, then load the system you need:

```lisp
(ql:quickload "clay-layout")        ; the engine only
(ql:quickload "clay-layout/sdl2")   ; the engine and the SDL2 renderer
```

The SDL2 systems use cl-sdl2, cl-sdl2-ttf and CFFI, which Quicklisp fetches, and need the SDL2 and SDL2_ttf C libraries:

```sh
brew install sdl2 sdl2_ttf                            # macOS
sudo apt install libsdl2-2.0-0 libsdl2-ttf-2.0-0      # Debian, Ubuntu
```

clay-layout has only been tested on SBCL. The engine and widgets use only standard Common Lisp, but other implementations haven't been tried yet.

To see what it can do, run the demo:

```lisp
(ql:quickload "clay-layout/demo")
(clay-sdl2-demo:run)
```

## Usage

A context holds everything that lasts between frames: the text measurement cache, element state and memory pools. It needs a function that measures text. The SDL renderer provides one; the example at the top uses this stand-in, which treats every character as half the font size wide:

```lisp
(defun measure (string start end config)
  (declare (ignore string))
  (let ((size (text-config-font-size config)))
    (values (* (- end start) size 0.5) size)))

(defparameter *ctx* (make-context :measure-fn #'measure))
```

Layouts, colors and text configs are built once and shared by every element and frame:

```lisp
(defparameter *row* (make-layout :width (grow) :child-gap 8.0 :align-y :center
                                 :padding-left 8.0 :padding-top 8.0 :padding-bottom 8.0))
(defparameter *icon* (make-layout :width (fixed 32) :height (fixed 32)))
(defparameter *label* (make-text-config :font-size 16))
```

`with-layout` lays out what its body declares and returns the render commands. Element boxes from the last layout can be looked up by id:

```lisp
(get-element-data *ctx* :icon)   ; => 8.0, 8.0, 32.0, 32.0, T
```

Each frame, report the pointer before laying out, and elements can ask whether they are hovered or clicked:

```lisp
(set-pointer-state *ctx* mouse-x mouse-y nil)
(with-layout (*ctx* width height)
  (with-element (:id :save :layout *button*
                 :background (if (hovered) *button-hover* *button-color*))
    (when (clicked) (save-document))
    (text "Save" *button-label*)))
```

With SDL2, register fonts after `(sdl2-ttf:init)`, give the context the renderer's `measure-text` and call `draw` between clearing and presenting:

```lisp
(clay-sdl2:register-font-file (font :ui) "/path/to/DejaVuSans.ttf")
(let* ((ctx (make-context :measure-fn #'clay-sdl2:measure-text))
       (r (clay-sdl2:make-sdl-renderer sdl-renderer ctx)))
  ;; each frame:
  (multiple-value-bind (w h) (clay-sdl2:update-scale r window)
    (with-layout (ctx w h) ...))
  (sdl2:render-clear sdl-renderer)
  (clay-sdl2:draw r)
  (sdl2:render-present sdl-renderer))
```

The tutorials build complete programs from this.

## Documentation

- [API reference](docs/reference.md): every exported symbol, grouped by topic. It's generated from the docstrings: run `sbcl --non-interactive --load docs/generate-reference.lisp` to update it after changing them.
- HTML API documentation, generated from the docstrings with [Staple](https://shinmera.github.io/staple/): run `sbcl --non-interactive --load docs/generate.lisp` from the project directory and open `docs/api/index.html`. It needs Quicklisp, which fetches Staple, and the SDL2 libraries, since the SDL systems are documented too.
- [Tutorial: a task list window](tutorials/tutorial.md): opening a window, layout, text and clicks with SDL2.
- [Tutorial: a dropdown widget](tutorials/tutorial-dropdown.md): a reusable widget with custom drawing and a floating list.
- [Tutorial: an animated accordion](tutorials/tutorial-transitions.md): height, color, enter and exit transitions.
- [Tutorial: a line graph](tutorials/tutorial-graph.md): a custom element drawn with SDL calls, with a minimum size.
- [Tutorial: a table](tutorials/tutorial-table.md): columns that line up while their text wraps, and a scrolling body under a fixed header.
- [Tutorial: drawing only when something changes](tutorials/tutorial-on-demand.md): an event-driven loop that sleeps while idle and keeps animations, clicks and timers working.

## License

The zlib/libpng license, the same as Clay's. See [LICENSE](LICENSE). This is an altered, translated version of Clay, not the original C library.
