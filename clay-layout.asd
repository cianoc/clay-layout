(asdf:defsystem "clay-layout"
  :description "A Common Lisp port of the Clay layout engine (nicbarker/clay)"
  :license "Zlib"
  :pathname "src/"
  :components ((:file "clay-layout")))

(asdf:defsystem "clay-layout/sdl2"
  :description "SDL2 renderer for clay-layout, using cl-sdl2 and cl-sdl2-ttf"
  :license "Zlib"
  :depends-on ("clay-layout" "sdl2" "sdl2-ttf" "cffi")
  :pathname "src/renderers/sdl2/"
  :components ((:file "clay-sdl2")))

(asdf:defsystem "clay-layout/demo"
  :description "A windowed demo of clay-layout with the SDL2 renderer"
  :license "Zlib"
  :depends-on ("clay-layout/sdl2" "clay-layout/widgets-sdl2")
  :pathname "demos/"
  :components ((:file "clay-sdl2-demo")))

(asdf:defsystem "clay-layout/widgets"
  :description "Interactive widgets (text fields) for clay-layout; platform-independent"
  :license "Zlib"
  :depends-on ("clay-layout")
  :pathname "src/widgets/"
  :components ((:file "clay-widgets")))

(asdf:defsystem "clay-layout/widgets-sdl2"
  :description "SDL2 keyboard, clipboard and IME glue for clay-layout/widgets"
  :license "Zlib"
  :depends-on ("clay-layout/widgets" "sdl2")
  :pathname "src/renderers/sdl2/widgets/"
  :components ((:file "clay-widgets-sdl2")))
