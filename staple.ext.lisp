;;;; staple.ext.lisp: configuration for Staple, the documentation generator.
;;;; Staple loads this file itself when it documents clay-layout; see
;;;; docs/generate.lisp for how to run it.

;; Staple renders the Markdown README with this extension.
(staple:load-system-quietly :staple-markdown)

;; The subsystems are documented on their own pages, so they must be loaded
;; for their packages to exist.  The SDL2 systems need the SDL2 and SDL2_ttf
;; C libraries installed.
(dolist (system '(:clay-layout/sdl2 :clay-layout/widgets :clay-layout/widgets-sdl2))
  (staple:load-system-quietly system))

(defmethod staple:output-directory ((system (eql (asdf:find-system :clay-layout))))
  (asdf:system-relative-pathname system "docs/api/"))

;; One page per library system.  The demo is left out: it is an example, not
;; part of the API.
(defmethod staple:subsystems ((system (eql (asdf:find-system :clay-layout))))
  (list (asdf:find-system :clay-layout/sdl2)
        (asdf:find-system :clay-layout/widgets)
        (asdf:find-system :clay-layout/widgets-sdl2)))

(defmethod staple:packages ((system (eql (asdf:find-system :clay-layout))))
  (list (find-package :clay-layout)))

(defmethod staple:packages ((system (eql (asdf:find-system :clay-layout/sdl2))))
  (list (find-package :clay-sdl2)))

(defmethod staple:packages ((system (eql (asdf:find-system :clay-layout/widgets))))
  (list (find-package :clay-widgets)))

(defmethod staple:packages ((system (eql (asdf:find-system :clay-layout/widgets-sdl2))))
  (list (find-package :clay-widgets-sdl2)))

;; Staple copies every image it finds near the source into the output by
;; default, which here means the tutorials' screenshots and the pictures in
;; Clay's C examples.  The API pages use none.
(dolist (name '(:clay-layout :clay-layout/sdl2 :clay-layout/widgets :clay-layout/widgets-sdl2))
  (let ((system (asdf:find-system name)))
    (eval `(defmethod staple:images ((system (eql ,system))) '()))))

;; The front page shows docs/overview.md rather than the README, whose relative
;; links would break from docs/api/.  (Staple reads any two- or three-letter
;; word in the file name as a language code, so "api.md" would not do.)  The
;; subsystem pages list their API only.
(defmethod staple:documents ((system (eql (asdf:find-system :clay-layout))))
  (list (asdf:system-relative-pathname system "docs/overview.md")))

;; Without this, Staple would make a subsystem page for every README-like
;; file it finds under the project, including those in Clay's C sources.
(dolist (name '(:clay-layout/sdl2 :clay-layout/widgets :clay-layout/widgets-sdl2))
  (let ((system (asdf:find-system name)))
    (eval `(defmethod staple:documents ((system (eql ,system))) '()))))

;; On SBCL, the definitions library also reports each struct accessor's
;; compiler source transform, an implementation detail.  Leave them out.
(let ((class (find-symbol "SOURCE-TRANSFORM" :definitions)))
  (when (and class (find-class class nil))
    (eval `(defmethod staple:definition-wanted-p ((definition ,class) (page staple:simple-page))
             nil))))
