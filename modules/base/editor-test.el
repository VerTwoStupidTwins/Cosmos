;;; editor-test.el --- Exercise the shared Emacs interface -*- lexical-binding: t; -*-

(require 'ert)

(ert-deftest cosmos-editor-navigation ()
  (with-temp-buffer
    (rename-buffer "editor navigation" t)
    (emacs-lisp-mode)
    (dolist (entry '(("e" . treemacs) ("P" . treemacs-add-and-display-current-project)
                     ("w w" . ace-window) ("w u" . winner-undo)
                     ("t t" . centaur-tabs-mode) ("u" . vundo)
                     ("p" . project-find-file) ("R a" . cosmos-research-ask)
                     ("d" . cosmos-dashboard)))
      (should (eq (key-binding (kbd (concat "SPC " (car entry)))) (cdr entry))))
    (should (and doom-modeline-mode pulsar-mode show-paren-mode
                 highlight-indent-guides-mode rainbow-delimiters-mode))
    (should (local-variable-p 'mode-line-format))
    (insert "(list\n  (list 1 2))")
    (font-lock-ensure)
    (should (memq 'rainbow-delimiters-depth-1-face (ensure-list (get-text-property 1 'face)))))
  (save-window-excursion
    (delete-other-windows)
    (let ((start (selected-window)))
      (call-interactively (lookup-key cosmos-leader-map (kbd "w v")))
      (should-not (eq (selected-window) start))
      (should (= (count-windows) 2)))))

(ert-deftest cosmos-editor-undo ()
  (with-temp-buffer
    (emacs-lisp-mode)
    (buffer-enable-undo)
    (insert "first")
    (undo-boundary)
    (insert " second")
    (undo-boundary)
    (evil-undo 1)
    (should (equal (buffer-string) "first"))
    (evil-redo 1)
    (should (equal (buffer-string) "first second"))
    (require 'vundo)
    (should (commandp 'vundo))))

(ert-deftest cosmos-editor-guides-skip-expensive-buffers ()
  (dolist (remote '(nil t))
    (with-temp-buffer
      (if remote
          (setq default-directory "/ssh:example.invalid:/")
        (insert (make-string (* 1024 1024) ?x)))
      (cosmos-code-guides)
      (should-not (bound-and-true-p highlight-indent-guides-mode))
      (should-not (bound-and-true-p rainbow-delimiters-mode)))))

(ert-deftest cosmos-editor-dashboard-and-tabs ()
  (save-window-excursion
    (cosmos-dashboard)
    (should-not mode-line-format)
    (should-not tab-line-format)
    (should (funcall centaur-tabs-hide-tab-function (current-buffer)))
    (let* ((dir (make-temp-file "editor" t))
           (a (find-file-noselect (expand-file-name "alpha.el" dir)))
           (b (find-file-noselect (expand-file-name "beta.el" dir))))
      (unwind-protect
          (progn
            (switch-to-buffer b)
            (should (centaur-tabs-current-tabset t))
            (should (memq a (funcall centaur-tabs-buffer-list-function)))
            (should-not (memq (get-buffer "*Cosmos*") (funcall centaur-tabs-buffer-list-function)))
            (centaur-tabs-forward)
            (should (eq (current-buffer) a))
            (centaur-tabs-backward)
            (should (eq (current-buffer) b)))
        (kill-buffer a)
        (kill-buffer b)))))

(ert-deftest cosmos-editor-tree ()
  (require 'treemacs)
  (let ((dir (make-temp-file "tree" t)))
    (with-temp-file (expand-file-name "sample.el" dir) (insert ";; Sample"))
    (save-window-excursion
      (treemacs-add-project-to-workspace dir "sample")
      (treemacs-select-window)
      (should (eq major-mode 'treemacs-mode))
      (should (eq (key-binding (kbd "SPC e")) 'treemacs))
      (should (string-match-p "sample.el" (buffer-string)))
      (should-not (string-match-p "[[:nonascii:]]" (buffer-string))))))
