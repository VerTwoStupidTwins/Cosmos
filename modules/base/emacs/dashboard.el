;; The daemon can start away from the network. Keep the launch screen local
;; and avoid probing saved paths until the user opens one.
(require 'button)
(require 'recentf)
(setq recentf-auto-cleanup 'never)
(add-to-list 'recentf-exclude #'file-remote-p)
(unless noninteractive (recentf-mode 1))

(defun cosmos-dashboard-layout (window)
  "Center the dashboard independently in each daemon client WINDOW."
  (let* ((width (apply #'+ (window-body-width window)
                       (mapcar (lambda (n) (or n 0)) (window-margins window))))
         (wide (>= width 50))
         (margin (max 0 (/ (- width (if wide 50 32)) 2)))
         (lines (count-lines (point-min) (point-max))))
    ;; A GUI frame and a narrow terminal can show the same buffer at once.
    ;; Restrict the spacing overlays to the window that needs them.
    (dolist (ov (overlays-in (point-min) (point-max)))
      (when (and (overlay-get ov 'cosmos-spacing)
                 (or (eq (overlay-get ov 'window) window)
                     (not (window-live-p (overlay-get ov 'window)))))
        (delete-overlay ov)))
    (cl-flet ((space (start prop text)
                (let ((ov (make-overlay start (1+ start))))
                  (overlay-put ov 'cosmos-spacing t)
                  (overlay-put ov 'window window)
                  (overlay-put ov prop text))))
      (when wide
        (save-excursion
          (goto-char (point-min))
          (while (text-property-search-forward 'cosmos-column t t)
            (backward-char)
            (space (point) 'display (make-string (max 1 (- 26 (current-column))) ?\s))
            (forward-char)
            (cl-decf lines))))
      (let ((top (max 0 (/ (- (window-body-height window) lines 1) 2))))
        (space (point-min) 'before-string (make-string top ?\n))))
    (unless (= margin (or (car (window-margins window)) 0))
      (set-window-margins window margin 0))
    (set-window-start window (point-min) t)))

(define-derived-mode cosmos-dashboard-mode special-mode "Home"
  "Open files, projects and tools from the Cosmos dashboard."
  (use-local-map (copy-keymap cosmos-dashboard-mode-map))
  (add-hook 'window-size-change-functions #'cosmos-dashboard-layout nil t)
  (setq-local truncate-lines t
              cursor-type 'box))

(evil-set-initial-state 'cosmos-dashboard-mode 'emacs)
(defconst cosmos-dashboard-actions
  '(("f" "Find file" find-file) ("b" "Switch buffer" consult-buffer)
    ("p" "Switch project" project-switch-project) ("g" "Git status" magit-status)
    ("e" "File tree" treemacs) ("w" "Select window" ace-window)
    ("v" "Split right" cosmos-split-right) ("s" "Split below" cosmos-split-below)
    ("a" "Today" cosmos-org-today) ("c" "Org capture" cosmos-org-capture)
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
            (i 0))
        (erase-buffer)
        (insert "\n" (propertize "✦  COSMOS" 'face '(:inherit font-lock-function-name-face :height 1.55 :weight bold))
                (propertize (format "    %s  ·  %s\n\n" (system-name) (format-time-string "%a %d %b")) 'face 'shadow))
        (dolist (item actions)
          (apply #'cosmos-dashboard-button item)
          (insert (propertize "\n" 'cosmos-column (and (cl-evenp i) (< (1+ i) (length actions)))))
          (cl-incf i))
        (insert "\n" (propertize "RECENT FILES" 'face 'font-lock-function-name-face) "\n\n")
        (unless files
          (insert (propertize "Open a file to see it here.\n" 'face 'shadow)))
        (cl-loop for path in files for n from 1 do
                 (let ((file path))
                   (cosmos-dashboard-button (number-to-string n) (file-name-nondirectory file)
                                            (lambda () (interactive) (find-file file)))
                   (insert (propertize (concat "   " (abbreviate-file-name (file-name-directory file)) "\n")
                                       'face 'shadow))))
        (insert "\n")
        (dolist (pair '(("SPC w  Windows" "SPC t  Tabs & display")
                        ("SPC r w  Campaign" "SPC r f  Roam notes")
                        ("TAB    Navigate" "RET    Open")
                        ("r      Refresh" "q      Close")))
          (insert (propertize (car pair) 'face 'shadow)
                  (propertize "\n" 'cosmos-column t)
                  (propertize (concat (cadr pair) "\n") 'face 'shadow)))
        (goto-char (button-start (next-button (point-min))))
        (set-buffer-modified-p nil)
        (mapc #'cosmos-dashboard-layout (get-buffer-window-list (current-buffer) nil t)))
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
