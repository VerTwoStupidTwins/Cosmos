;; State and position should stay readable when the same buffer is opened
;; from both a graphical client and an SSH terminal without patched fonts.
(setq doom-modeline-height 26
      doom-modeline-bar-width 3
      doom-modeline-icon nil
      doom-modeline-modal-icon nil
      doom-modeline-buffer-file-name-style 'buffer-name
      doom-modeline-buffer-encoding nil
      doom-modeline-env-version nil
      doom-modeline-vcs-max-length 18
      doom-modeline-project-detection 'project)
(require 'doom-modeline)
(doom-modeline-mode 1)
(doom-modeline-def-modeline 'cosmos
  '(bar modals matches buffer-info remote-host selection-info)
  '(vcs lsp check major-mode buffer-position))
(defun cosmos-file-modeline ()
  (doom-modeline-set-modeline 'cosmos))
(dolist (hook '(prog-mode-hook text-mode-hook))
  (add-hook hook #'cosmos-file-modeline))

;; Only file buffers belong on the tab strip. Using one group avoids
;; project discovery and remote filesystem calls during redisplay.
(defun cosmos-hide-tab (buffer)
  (not (buffer-file-name buffer)))
(setq centaur-tabs-style "bar"
      centaur-tabs-height 25
      centaur-tabs-set-close-button nil
      centaur-tabs-show-new-tab-button nil
      centaur-tabs-set-modified-marker t
      centaur-tabs-modified-marker "*"
      centaur-tabs-cycle-scope 'tabs
      centaur-tabs-buffer-groups-function (lambda () '("Files"))
      centaur-tabs-hide-tab-function #'cosmos-hide-tab
      centaur-tabs-buffer-list-function
      (lambda () (seq-filter #'buffer-file-name (buffer-list))))
(require 'centaur-tabs)
(centaur-tabs-mode 1)
(add-hook 'cosmos-dashboard-mode-hook
          (lambda () (setq-local tab-line-format nil mode-line-format nil)))

;; Treemacs keeps separate icon tables for text and graphical frames.
;; The Nerd Icons theme supplies font glyphs for both, so keep the stock
;; terminal table when loading it.
(setq treemacs-width 30
      treemacs-is-never-other-window t
      treemacs-silent-refresh t
      treemacs-silent-filewatch t)
(with-eval-after-load 'treemacs
  (require 'treemacs-evil)
  (let ((terminal-icons (copy-hash-table (treemacs-theme->tui-icons (treemacs-current-theme)))))
    (require 'treemacs-nerd-icons)
    (treemacs-load-theme "nerd-icons")
    (let ((icons (treemacs-theme->tui-icons (treemacs-current-theme))))
      (clrhash icons)
      (maphash (lambda (name glyph) (puthash name glyph icons)) terminal-icons)))
  (evil-define-key 'treemacs treemacs-mode-map (kbd "SPC") cosmos-leader-map))

;; Avoid a full indentation pass over generated files or remote buffers.
(setq highlight-indent-guides-method 'character
      highlight-indent-guides-auto-enabled nil
      highlight-indent-guides-responsive nil)
(with-eval-after-load 'highlight-indent-guides
  (unless (custom-theme-enabled-p 'cosmos)
    (set-face-attribute 'highlight-indent-guides-character-face nil :inherit 'shadow)))
(defun cosmos-code-guides ()
  (when (and (< (buffer-size) (* 1024 1024))
             (not (file-remote-p default-directory))
             (not (bound-and-true-p so-long-mode)))
    (rainbow-delimiters-mode 1)
    (highlight-indent-guides-mode 1)))
(add-hook 'prog-mode-hook #'cosmos-code-guides)
(show-paren-mode 1)
(winner-mode 1)
(setq show-paren-delay 0.08
      scroll-conservatively 101
      scroll-margin 3
      avy-keys '(?a ?s ?d ?f ?g ?h ?j ?k ?l)
      aw-keys avy-keys
      aw-scope 'frame
      avy-all-windows t
      pulsar-delay 0.04
      pulsar-iterations 6
      pulsar-face 'highlight
      pulsar-pulse-functions '(avy-goto-char-timer avy-goto-line evil-avy-goto-char-timer
                               evil-avy-goto-line ace-window
                               consult-line xref-find-definitions xref-go-back
                               evil-jump-forward evil-jump-backward))
(require 'pulsar)
(pulsar-global-mode 1)

;; Keep Emacs's undo records so Vundo can display branches after a redo.
(require 'undo-fu)
(evil-set-undo-system 'undo-fu)
(defun cosmos-split-right ()
  (interactive)
  (select-window (split-window-right)))
(defun cosmos-split-below ()
  (interactive)
  (select-window (split-window-below)))

(dolist (entry '(("e" . treemacs) ("E" . treemacs-find-file)
                 ("P" . treemacs-add-and-display-current-project)
                 ("j" . avy-goto-char-timer) ("J" . avy-goto-line)
                 ("u" . vundo)
                 ("w w" . ace-window) ("w v" . cosmos-split-right)
                 ("w s" . cosmos-split-below) ("w d" . delete-window)
                 ("w o" . delete-other-windows) ("w =" . balance-windows)
                 ("w u" . winner-undo) ("w r" . winner-redo)
                 ("w h" . windmove-left) ("w j" . windmove-down)
                 ("w k" . windmove-up) ("w l" . windmove-right)
                 ("t t" . centaur-tabs-mode) ("t n" . centaur-tabs-forward)
                 ("t p" . centaur-tabs-backward) ("t l" . display-line-numbers-mode)
                 ("t i" . highlight-indent-guides-mode) ("t r" . rainbow-delimiters-mode)
                 ("t h" . hl-line-mode) ("t a" . pulsar-global-mode)
                 ("t f" . cosmos-load-palette)))
  (define-key cosmos-leader-map (kbd (car entry)) (cdr entry)))

(which-key-add-keymap-based-replacements cosmos-leader-map
  "w" "Windows" "t" "Tabs and display" "n" "Notes" "r" "Roam" "R" "Research")
