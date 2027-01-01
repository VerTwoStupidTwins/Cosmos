;;; cosmos-knowledge.el --- Read the indexed Cosmos library -*- lexical-binding: t; -*-

(require 'button)
(require 'markdown-mode)
(require 'evil)

(defvar-local cosmos-kb--request nil)
(defvar-local cosmos-kb--history nil)
(defvar-local cosmos-kb--view nil)
(defvar-local cosmos-kb--wiki nil)
(defvar-local cosmos-kb--paths nil)

(defun cosmos-kb--link (label args)
  (insert-text-button label 'follow-link t 'help-echo (string-join args " ")
                      'cosmos-target args
                      'action (lambda (button)
                                (cosmos-kb--fetch (button-get button 'cosmos-target)))))

(defun cosmos-kb--heading (label)
  (insert (propertize label 'face '(:inherit font-lock-function-name-face :weight bold :height 1.2)) "\n\n"))

(defun cosmos-kb--page-link (item)
  (cosmos-kb--link (alist-get 'title item) (list "read" (alist-get 'id item)))
  (insert (propertize (format "   %s · %s\n" (alist-get 'wiki item) (alist-get 'status item))
                      'face 'shadow))
  (when-let* ((detail (or (alist-get 'excerpt item) (alist-get 'description item))))
    (insert "  " (string-trim detail) "\n"))
  (insert "\n"))

(defun cosmos-kb--document (doc)
  (let ((id (alist-get 'id doc))
        (path (alist-get 'path doc)))
    (cosmos-kb--link (alist-get 'wiki doc) (list "pages" (alist-get 'wiki doc)))
    (insert (format "   %s · %s   " (alist-get 'kind doc) (alist-get 'status doc)))
    (cosmos-kb--link "Related" (list "related" id))
    (insert "   ")
    (cosmos-kb--link "Sources" (list "sources" id))
    (insert "\n" (propertize id 'face 'shadow) "\n\n")
    (when-let* ((file (alist-get 'file doc)))
      (insert "Original file   " file "\n\n"))
    ;; Render Markdown as text. Only indexed destinations become buttons, never
    ;; local filenames, external URLs, commands or file-local variables.
    (let ((start (point)))
      (insert (with-temp-buffer
                (insert (alist-get 'body doc))
                (delay-mode-hooks (markdown-mode))
                (font-lock-ensure)
                (buffer-substring (point-min) (point-max))))
      (remove-list-of-text-properties start (point) '(keymap local-map mouse-face follow-link))
      (save-excursion
        (goto-char start)
        (while (re-search-forward "\\[\\([^]\n]+\\)\\](\\([^()\n]+\\.md\\))" nil t)
          (let* ((relative (match-string-no-properties 2))
                 (target (and path (not (file-name-absolute-p relative)) (not (string-match-p "[:~]" relative))
                              (gethash (expand-file-name relative (concat "/" (file-name-directory path)))
                                       cosmos-kb--paths))))
            (when target
              (let ((title (match-string-no-properties 1)))
                (replace-match "" t t)
                (cosmos-kb--link title (list "read" target))))))))
    (insert "\n\n")
    (when-let* ((refs (alist-get 'sources doc)))
      (cosmos-kb--heading "Citations")
      (dolist (ref refs)
        (cosmos-kb--link (or (alist-get 'locator ref) (alist-get 'id ref))
                         (list "read" (alist-get 'id ref)))
        (insert "\n")))))

(defun cosmos-kb--render (view)
  (pcase-let* ((`(,args ,payload ,pos) view)
               (rows (alist-get 'results payload))
               (inhibit-read-only t))
    (erase-buffer)
    (setq cosmos-kb--view view
          cosmos-kb--wiki (pcase (car args)
                            ("pages" (cadr args))
                            ("read" (alist-get 'wiki (car rows)))
                            ("search" (cadr (member "--wiki" args)))))
    (pcase (car args)
      ("list"
       (cosmos-kb--heading "Knowledge library")
       (insert "Choose a collection or press / to search the library.\n\n")
       (dolist (row rows)
         (cosmos-kb--link (alist-get 'title row) (list "pages" (alist-get 'wiki row)))
         (insert "   " (propertize (alist-get 'wiki row) 'face 'shadow) "\n\n")))
      ("pages"
       (cosmos-kb--heading (format "%s   ·   %d pages" cosmos-kb--wiki (length rows)))
       (let (kind)
         (dolist (row rows)
           (puthash (concat "/" (alist-get 'path row)) (alist-get 'id row) cosmos-kb--paths)
           (unless (equal kind (alist-get 'kind row))
             (setq kind (alist-get 'kind row))
             (cosmos-kb--heading kind))
           (cosmos-kb--page-link row))))
      ("read" (when rows (cosmos-kb--document (car rows))))
      ("sources"
       (cosmos-kb--heading (concat "Sources for " (cadr args)))
       (dolist (row rows)
         (cosmos-kb--link (alist-get 'title row) (list "read" (alist-get 'id row)))
         (insert "\n")
         (dolist (loc (alist-get 'locators row))
           (when loc (insert "  " loc "\n")))
         (insert "\n")))
      (_
       (cosmos-kb--heading (if (equal (car args) "search")
                               (format "Search · %s · %s" (or cosmos-kb--wiki "all wikis") (car (last args)))
                             (concat "Related to " (cadr args))))
       (dolist (warning (alist-get 'warnings payload))
         (insert (propertize warning 'face 'warning) "\n"))
       (mapc #'cosmos-kb--page-link rows)))
    (unless rows (insert "No matching entries.\n"))
    (goto-char (or pos (point-min)))
    (unless (or pos (equal (car args) "read"))
      (when-let* ((button (next-button (point-min) t))) (goto-char (button-start button))))
    (set-buffer-modified-p nil)))

(defun cosmos-kb--cancel ()
  (when-let* ((proc cosmos-kb--request))
    (setq cosmos-kb--request nil)
    (delete-process proc)))

(defun cosmos-kb--fetch (args &optional refresh)
  (let* ((client (or (executable-find "knowledge") (user-error "Knowledge client unavailable")))
         (buffer (get-buffer-create "*Cosmos Knowledge*"))
         (default-directory (expand-file-name "~/")))
    (pop-to-buffer-same-window buffer)
    (unless (derived-mode-p 'cosmos-knowledge-mode) (cosmos-knowledge-mode))
    (cosmos-kb--cancel)
    (setq mode-line-process " Loading…")
    (let ((out (generate-new-buffer " *knowledge response*"))
          (err (generate-new-buffer " *knowledge errors*")))
      (setq cosmos-kb--request
            (make-process
             :name "cosmos-knowledge" :noquery t :connection-type 'pipe
             :command (cons client args) :buffer out :stderr err :coding 'utf-8-unix
             :sentinel
             (lambda (proc _event)
               (when (memq (process-status proc) '(exit signal))
                 (unwind-protect
                     (when (buffer-live-p buffer)
                       (with-current-buffer buffer
                         (when (eq proc cosmos-kb--request)
                           (setq cosmos-kb--request nil mode-line-process nil)
                           (condition-case problem
                               (let ((data (with-current-buffer out
                                             (unless (zerop (process-exit-status proc))
                                               (error "Check Lugh, NetBird and SSH access"))
                                             (goto-char (point-min))
                                             (json-parse-buffer :object-type 'alist :array-type 'list :null-object nil :false-object nil))))
                                 (when (and cosmos-kb--view (not refresh))
                                   (push (list (car cosmos-kb--view) (cadr cosmos-kb--view) (point))
                                         cosmos-kb--history)
                                   (setq cosmos-kb--history (seq-take cosmos-kb--history 32)))
                                 (cosmos-kb--render (list args data nil)))
                             (error (message "Knowledge request failed. %s" (error-message-string problem))))
                           (force-mode-line-update))))
                   (kill-buffer out)
                   (kill-buffer err)))))))))

(defun cosmos-knowledge ()
  "Browse the live wiki collections."
  (interactive)
  (cosmos-kb--fetch '("list")))

(defun cosmos-knowledge-search (query &optional wiki)
  "Search published pages, optionally restricted to WIKI."
  (interactive (list (read-string "Search knowledge: ")))
  (when (string-blank-p query) (user-error "Enter a search term"))
  (cosmos-kb--fetch (append '("search" "--limit" "15" "--max-tokens" "8000" "--sources")
                            (when wiki (list "--wiki" wiki)) (list "--" query))))

(defun cosmos-kb--back ()
  (interactive)
  (cosmos-kb--cancel)
  (setq mode-line-process nil)
  (if cosmos-kb--history (cosmos-kb--render (pop cosmos-kb--history)) (quit-window)))

(define-derived-mode cosmos-knowledge-mode special-mode "Knowledge"
  "Read-only browser for the validated library on Lugh."
  (setq-local cosmos-kb--paths (make-hash-table :test 'equal)
              header-line-format "  RET Open    TAB Next    / Search all    s Search wiki    b Back    h Home    g Refresh    q Close")
  (visual-line-mode 1)
  (add-hook 'kill-buffer-hook #'cosmos-kb--cancel nil t))

(evil-set-initial-state 'cosmos-knowledge-mode 'emacs)
(let ((map cosmos-knowledge-mode-map))
  (define-key map (kbd "RET") #'push-button)
  (define-key map (kbd "TAB") #'forward-button)
  (define-key map (kbd "<backtab>") #'backward-button)
  (define-key map (kbd "j") #'next-line)
  (define-key map (kbd "k") #'previous-line)
  (define-key map (kbd "b") #'cosmos-kb--back)
  (define-key map (kbd "h") #'cosmos-knowledge)
  (define-key map (kbd "/") #'cosmos-knowledge-search)
  (define-key map (kbd "s") (lambda () (interactive)
                              (cosmos-knowledge-search (read-string "Search this wiki: ") cosmos-kb--wiki)))
  (define-key map (kbd "g") (lambda () (interactive)
                              (cosmos-kb--fetch (or (car cosmos-kb--view) '("list")) t))))

(provide 'cosmos-knowledge)
