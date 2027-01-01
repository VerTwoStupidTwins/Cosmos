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
                ("/" . consult-ripgrep) ("g" . magit-status) ("a" . org-agenda)
                ("c" . org-capture) ("s" . save-buffer) ("x" . execute-extended-command)
                ("q" . server-edit)))
  (define-key cosmos-leader-map (kbd (car pair)) (cdr pair)))

;; Daemons may start before a graphical frame exists. Theme faces cover future frames too.
(load-theme 'modus-vivendi t)
(deftheme cosmos "Current desktop palette.")
(defun cosmos-load-palette ()
  (interactive)
  (let ((path (expand-file-name "theme/quickshell.json"
                                (or (getenv "XDG_STATE_HOME") "~/.local/state"))))
    (when (file-readable-p path)
      (let ((colors (with-temp-buffer
                      (insert-file-contents path)
                      (json-parse-buffer :object-type 'alist))))
        (apply #'custom-theme-set-faces 'cosmos
               (mapcar (lambda (spec)
                         (let ((fg (alist-get (nth 1 spec) colors))
                               (bg (alist-get (nth 2 spec) colors)))
                           `(,(car spec) ((t (:foreground ,fg ,@(when bg `(:background ,bg))))))))
                       '((default base05 base00) (fringe base03 base00)
                         (mode-line base00 accent) (mode-line-inactive base04 base01)
                         (region base05 base02) (highlight base05 base02)
                         (line-number base03 base00) (line-number-current-line accent base00)
                         (minibuffer-prompt accent) (font-lock-keyword-face base0e)
                         (font-lock-comment-face base03) (font-lock-string-face base0b)
                         (font-lock-function-name-face accent) (font-lock-type-face base0a))))
        (enable-theme 'cosmos)))))
(cosmos-load-palette)

;; SSH hosts have the same bindings but can lack the desktop language servers.
(require 'eglot)
(require 'apheleia)
(dolist (spec '((nix-mode "nixd") (rust-mode "rust-analyzer")
                (python-mode "basedpyright-langserver" "--stdio")
                (sh-mode "bash-language-server" "start")
                (typescript-mode "typescript-language-server" "--stdio")
                (js-mode "typescript-language-server" "--stdio")
                (svelte-mode "svelteserver" "--stdio")
                (qml-mode "qmlls") (toml-mode "taplo" "lsp" "stdio")
                (markdown-mode "marksman" "server")))
  (when (executable-find (cadr spec))
    (add-to-list 'eglot-server-programs spec)
    (add-hook (intern (concat (symbol-name (car spec)) "-hook"))
              (lambda () (when (and buffer-file-name (not (file-remote-p buffer-file-name)))
                           (eglot-ensure))))))
(dolist (spec '((nix-mode "nixfmt") (python-mode "ruff" "format" "-")
                (sh-mode "shfmt" "-i" "2") (rust-mode "rustfmt")))
  (when (executable-find (cadr spec))
    (let ((formatter (intern (concat "cosmos-" (cadr spec)))))
      (setf (alist-get formatter apheleia-formatters) (cdr spec)
            (alist-get (car spec) apheleia-mode-alist) formatter)
      (add-hook (intern (concat (symbol-name (car spec)) "-hook"))
                (lambda () (unless (file-remote-p default-directory)
                             (apheleia-mode 1)))))))

;; The daemon can start away from the network. Keep the launch screen local
;; and avoid probing saved paths until the user opens one.
(require 'button)
(require 'recentf)
(setq recentf-auto-cleanup 'never)
(add-to-list 'recentf-exclude #'file-remote-p)
(unless noninteractive (recentf-mode 1))

(define-derived-mode cosmos-dashboard-mode special-mode "Home"
  "Open files, projects and tools from the Cosmos dashboard."
  (use-local-map (copy-keymap cosmos-dashboard-mode-map))
  (setq-local truncate-lines t
              cursor-type 'box))

(evil-set-initial-state 'cosmos-dashboard-mode 'emacs)
(defconst cosmos-dashboard-actions
  '(("f" "Find file" find-file) ("b" "Switch buffer" consult-buffer)
    ("p" "Switch project" project-switch-project) ("g" "Git status" magit-status)
    ("a" "Org agenda" org-agenda) ("c" "Capture note" org-capture)
    ("k" "Knowledge" cosmos-knowledge) ("/" "Search wikis" cosmos-knowledge-search)))

(defun cosmos-dashboard-button (key title command)
  (insert (propertize (concat "[" key "] ") 'face 'font-lock-type-face))
  (insert-text-button title 'face 'default 'follow-link t
                      'action (lambda (_) (call-interactively command)))
  (local-set-key (kbd key) command))

(defun cosmos-dashboard-buffer ()
  "Return a refreshed dashboard for the current working directory."
  (let ((directory default-directory)
        (actions (seq-filter (lambda (item) (commandp (nth 2 item)))
                             cosmos-dashboard-actions))
        (files (seq-take (seq-remove #'file-remote-p recentf-list) 5)))
    (with-current-buffer (get-buffer-create "*Cosmos*")
      (cosmos-dashboard-mode)
      (setq default-directory directory)
      (let ((inhibit-read-only t)
            (wide (>= (window-body-width) 50))
            (i 0))
        (erase-buffer)
        (insert "\n    " (propertize "✦  COSMOS" 'face '(:inherit font-lock-function-name-face :height 1.55 :weight bold))
                (propertize (format "    %s  ·  %s\n\n" (system-name) (format-time-string "%a %d %b")) 'face 'shadow))
        (dolist (item actions)
          (if (and wide (cl-oddp i)) (indent-to 30) (insert "    "))
          (apply #'cosmos-dashboard-button item)
          (when (or (not wide) (cl-oddp i)) (insert "\n"))
          (cl-incf i))
        (insert "\n    " (propertize "RECENT FILES" 'face 'font-lock-function-name-face) "\n\n")
        (unless files
          (insert (propertize "    Open a file to see it here.\n" 'face 'shadow)))
        (cl-loop for path in files for n from 1 do
                 (let ((file path))
                   (insert "    ")
                   (cosmos-dashboard-button (number-to-string n) (file-name-nondirectory file)
                                            (lambda () (interactive) (find-file file)))
                   (insert (propertize (concat "   " (abbreviate-file-name (file-name-directory file)) "\n")
                                       'face 'shadow))))
        (insert (propertize "\n    TAB  Navigate    RET  Open    r  Refresh    q  Close\n" 'face 'shadow))
        (goto-char (button-start (next-button (point-min))))
        (set-buffer-modified-p nil))
      (current-buffer))))

(defun cosmos-dashboard ()
  "Show the Cosmos dashboard in the selected window."
  (interactive)
  (switch-to-buffer (cosmos-dashboard-buffer)))

(define-key cosmos-leader-map (kbd "d") #'cosmos-dashboard)
(define-key cosmos-dashboard-mode-map (kbd "SPC") cosmos-leader-map)
(define-key cosmos-dashboard-mode-map (kbd "r") #'cosmos-dashboard)
(define-key cosmos-dashboard-mode-map (kbd "TAB") #'forward-button)
(define-key cosmos-dashboard-mode-map (kbd "<backtab>") #'backward-button)
(define-key cosmos-dashboard-mode-map (kbd "RET") #'push-button)

;; A direct Emacs invocation would split the window if given both an initial
;; buffer and a file. Set the client preference after parsing startup files.
(add-hook 'emacs-startup-hook
          (lambda ()
            (setq initial-buffer-choice #'cosmos-dashboard-buffer)
            (when (and (not (daemonp)) (eq (current-buffer) (get-buffer "*scratch*")))
              (cosmos-dashboard))))
