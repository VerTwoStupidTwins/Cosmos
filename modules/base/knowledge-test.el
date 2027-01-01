;;; knowledge-test.el --- Browser checks -*- lexical-binding: t; -*-

(require 'ert)
(require 'cosmos-knowledge)

(ert-deftest cosmos-kb-navigation ()
  (with-temp-buffer
    (cosmos-knowledge-mode)
    (cosmos-kb--render '(("pages" "demo")
                         ((results . (((title . "Example") (wiki . "demo") (kind . "Concept")
                                       (status . "draft") (id . "demo.one") (path . "demo/one.md"))))) nil))
    (should buffer-read-only)
    (should (equal (button-get (button-at (point)) 'cosmos-target) '("read" "demo.one")))
    (push cosmos-kb--view cosmos-kb--history)
    (cosmos-kb--render '(("read" "demo.two")
                         ((results . (((wiki . "demo") (id . "demo.two") (path . "demo/two.md")
                                       (body . "# Two\n\n[One](one.md)"))))) nil))
    (search-forward "One")
    (should (equal (button-get (button-at (1- (point))) 'cosmos-target) '("read" "demo.one")))
    (cosmos-kb--back)
    (should (equal (car cosmos-kb--view) '("pages" "demo")))))

(ert-deftest cosmos-kb-query ()
  (cl-letf (((symbol-function 'cosmos-kb--fetch) #'identity))
    (should (equal (last (cosmos-knowledge-search "--two words" "demo") 4)
                   '("--wiki" "demo" "--" "--two words")))
    (should-error (cosmos-knowledge-search " ") :type 'user-error)))
