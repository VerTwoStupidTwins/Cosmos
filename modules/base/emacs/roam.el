;; Only personal notes belong in this database. The remote wiki keeps its
;; own indexes and access controls, and can be offline during a capture.
(setq org-roam-directory (expand-file-name "roam/" org-directory)
      org-roam-db-location (expand-file-name "cosmos-roam.db" user-emacs-directory)
      org-roam-file-extensions '("org" "md")
      org-roam-capture-templates
      '(("o" "Org" plain "%?"
         :target (file+head "%<%Y%m%d%H%M%S>-${slug}.org" "#+title: ${title}\n\n")
         :unnarrowed t)
        ("m" "Markdown" plain "---\ntitle: ${title}\nid: ${id}\n---\n\n%?"
         :target (file "%<%Y%m%d%H%M%S>-${slug}.md")
         :unnarrowed t))
      md-roam-node-insert-type 'id
      httpd-host 'local)

(defun cosmos-roam-start ()
  "Load both formats before the first scan, including on a fresh host."
  (unless (bound-and-true-p org-roam-db-autosync-mode)
    (cosmos-org-directory)
    (with-file-modes #o700
      (make-directory org-roam-directory t)
      (make-directory (expand-file-name "daily" org-roam-directory) t)
      (make-directory user-emacs-directory t))
    (require 'org-roam)
    (require 'org-roam-dailies)
    (require 'md-roam)
    (md-roam-mode 1)
    (unless md-roam-mode (user-error "Md-roam does not support this database version"))
    (org-roam-db-autosync-mode 1)))

;; Load the index on demand when using a Roam key or visiting a note directly.
(add-hook 'find-file-hook
          (lambda ()
            (when (and buffer-file-name (not (file-remote-p buffer-file-name))
                       (string-prefix-p org-roam-directory buffer-file-name))
              (cosmos-roam-start))))
(defvar cosmos-roam-map (make-sparse-keymap))
(define-key cosmos-leader-map (kbd "r") cosmos-roam-map)
(dolist (entry '(("f" . org-roam-node-find) ("c" . org-roam-capture)
                 ("i" . org-roam-node-insert) ("b" . org-roam-buffer-toggle)
                 ("s" . consult-org-roam-search) ("g" . org-roam-ui-mode)
                 ("d" . org-roam-dailies-capture-today) ("D" . org-roam-dailies-goto-today)
                 ("r" . org-roam-db-sync)))
  (let ((cmd (cdr entry)))
    (define-key cosmos-roam-map (kbd (car entry))
                (lambda () (interactive)
                  (cosmos-roam-start)
                  (call-interactively cmd)))))

(when (executable-find "knowledge")
  (with-eval-after-load 'org
    (org-link-set-parameters
     "knowledge" :follow
     (lambda (id _)
       (unless (string-match-p "\\`[a-z0-9-]+\\.[a-z0-9-]+\\'" id)
         (user-error "Expected a wiki.page ID"))
       (require 'cosmos-knowledge)
       (cosmos-kb--fetch (list "read" id))))))
