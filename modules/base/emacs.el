;;; default.el --- Cosmos editor defaults -*- lexical-binding: t; -*-

(setq inhibit-startup-screen t
      initial-scratch-message nil
      use-short-answers t
      display-line-numbers-type 'relative
      evil-want-keybinding nil
      evil-want-C-u-scroll t
      completion-styles '(orderless basic)
      completion-category-overrides '((file (styles partial-completion basic)))
      backup-directory-alist `(("." . ,(expand-file-name "backups/" user-emacs-directory))))
(setq-default indent-tabs-mode nil)
(menu-bar-mode -1)
(when (fboundp 'tool-bar-mode) (tool-bar-mode -1))
(when (fboundp 'scroll-bar-mode) (scroll-bar-mode -1))
(column-number-mode 1)
(global-auto-revert-mode 1)
(which-key-mode 1)
(require 'evil)
(evil-mode 1)
(require 'evil-collection)
(evil-collection-init)
(vertico-mode 1)
(marginalia-mode 1)
(global-corfu-mode 1)
(dolist (hook '(prog-mode-hook text-mode-hook))
  (add-hook hook #'display-line-numbers-mode))

;; Preserve the usual Evil commands while keeping project actions under Space.
(defvar cosmos-leader-map (make-sparse-keymap))
(when (executable-find "knowledge")
  (autoload 'cosmos-knowledge "cosmos-knowledge" nil t)
  (autoload 'cosmos-knowledge-search "cosmos-knowledge" nil t)
  (define-key cosmos-leader-map (kbd "k") #'cosmos-knowledge)
  (define-key cosmos-leader-map (kbd "K") #'cosmos-knowledge-search))
(define-key evil-normal-state-map (kbd "SPC") cosmos-leader-map)
(dolist (pair '(("f" . find-file) ("b" . consult-buffer) ("p" . project-find-file)
                ("/" . consult-ripgrep) ("g" . magit-status) ("a" . cosmos-org-agenda)
                ("c" . cosmos-org-capture) ("s" . save-buffer) ("x" . execute-extended-command)
                ("q" . server-edit)))
  (define-key cosmos-leader-map (kbd (car pair)) (cdr pair)))
