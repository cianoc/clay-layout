;;;; Generate the HTML API documentation into docs/api/ with Staple.
;;;;
;;;;   sbcl --non-interactive --load docs/generate.lisp
;;;;
;;;; Needs Quicklisp, which fetches Staple and the project's dependencies, and
;;;; the SDL2 and SDL2_ttf C libraries.  The project doesn't have to be in
;;;; Quicklisp's local-projects: this script tells ASDF where it is.

(unless (find-package :ql)
  (let ((setup (merge-pathnames "quicklisp/setup.lisp" (user-homedir-pathname))))
    (if (probe-file setup)
        (load setup)
        (error "Quicklisp isn't installed (no ~a). See https://www.quicklisp.org/" setup))))

;; The project root is the parent of this file's directory.
(push (merge-pathnames "../" (make-pathname :name nil :type nil
                                            :defaults (or *load-truename* *compile-file-truename*)))
      asdf:*central-registry*)

(funcall (intern "QUICKLOAD" :ql) '(:staple-markdown :clay-layout))
(funcall (intern "GENERATE" :staple) :clay-layout :if-exists :supersede)
(format t "~&Wrote ~a~%" (asdf:system-relative-pathname :clay-layout "docs/api/index.html"))
