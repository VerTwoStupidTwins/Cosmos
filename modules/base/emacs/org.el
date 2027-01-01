;; Keep personal captures separate from the shared wiki. Create the directory
;; only when opening Org tools, including on hosts used mainly over SSH.
(setq org-directory (expand-file-name "~/org/")
      org-default-notes-file (expand-file-name "notes.org" org-directory)
      org-agenda-files (list org-directory)
      org-agenda-start-on-weekday nil
      org-agenda-span 7
      org-log-done 'time
      org-todo-keywords '((sequence "TODO(t)" "NEXT(n)" "WAIT(w)" "|" "DONE(d)" "CANCELLED(c)"))
      org-capture-templates
      '(("t" "Task" entry (file "tasks.org") "* TODO %?\n%U\n%i" :empty-lines 1)
        ("n" "Note" entry (file "notes.org") "* %?\n%U\n%i" :empty-lines 1)
        ("j" "Journal" entry (file+olp+datetree "journal.org") "* %<%H:%M> %?\n%i" :empty-lines 1))
      org-agenda-custom-commands
      '(("h" "Today and open tasks"
         ((agenda "" ((org-agenda-span 1) (org-agenda-start-day "0d")))
          (todo "NEXT" ((org-agenda-overriding-header "Next actions")))
          (todo "TODO" ((org-agenda-overriding-header "Inbox")))
          (todo "WAIT" ((org-agenda-overriding-header "Waiting"))))
         ((org-agenda-todo-ignore-scheduled (quote all))
          (org-agenda-todo-ignore-deadlines (quote near))))))

(defun cosmos-org-directory ()
  (unless (file-directory-p org-directory)
    (with-file-modes #o700
      (make-directory org-directory t)))
  org-directory)

(defun cosmos-org-capture ()
  (interactive)
  (cosmos-org-directory)
  (call-interactively #'org-capture))

(defun cosmos-org-agenda ()
  (interactive)
  (cosmos-org-directory)
  (call-interactively #'org-agenda))

(defun cosmos-org-today ()
  (interactive)
  (cosmos-org-directory)
  (org-agenda nil "h"))

(add-hook 'org-capture-mode-hook #'evil-insert-state)
(define-key cosmos-leader-map (kbd "A") #'cosmos-org-today)
(defvar cosmos-notes-map (make-sparse-keymap))
(define-key cosmos-leader-map (kbd "n") cosmos-notes-map)
(dolist (entry '(("t" . "tasks.org") ("n" . "notes.org") ("j" . "journal.org")))
  (let ((file (cdr entry)))
    (define-key cosmos-notes-map (kbd (car entry))
                (lambda () (interactive)
                  (find-file (expand-file-name file (cosmos-org-directory)))))))
(define-key cosmos-notes-map (kbd "S") #'org-schedule)
(define-key cosmos-notes-map (kbd "d") #'org-deadline)
(define-key cosmos-notes-map (kbd "x") #'org-todo)
(define-key cosmos-notes-map (kbd "s")
            (lambda () (interactive) (consult-ripgrep (cosmos-org-directory))))

;; The date-tree journal remains the quick capture target. Separate daily
;; files are available on demand without adding them to the task agenda.
(setq org-journal-dir (expand-file-name "daily/" org-directory)
      org-journal-file-format "%Y-%m-%d.org"
      org-timeblock-inbox-file (expand-file-name "tasks.org" org-directory)
      org-download-image-dir (expand-file-name "images/" org-directory)
      org-hide-emphasis-markers t
      org-appear-autolinks t
      org-modern-star 'replace
      org-super-agenda-groups '((:name "Overdue" :deadline past)
                                (:name "Due today" :deadline today)
                                (:name "Scheduled" :scheduled today)))
(add-hook 'org-mode-hook #'org-modern-mode)
(add-hook 'org-mode-hook #'org-appear-mode)
(add-hook 'org-mode-hook #'evil-org-mode)
(add-hook 'org-agenda-finalize-hook #'org-modern-agenda)
(with-eval-after-load 'org
  (require 'org-habit))
(with-eval-after-load 'org-agenda
  (org-super-agenda-mode 1))

(autoload 'org-ql-search "org-ql-search" nil t)
(autoload 'org-timeblock "org-timeblock" nil t)
(dolist (entry '(("q" . org-ql-search) ("b" . org-timeblock)
                 ("p" . org-pomodoro) ("J" . org-journal-new-entry)
                 ("l" . org-cliplink) ("i" . org-download-clipboard)
                 ("a" . org-noter) ("T" . org-transclusion-add)))
  (define-key cosmos-notes-map (kbd (car entry)) (cdr entry)))

;; A daemon may serve graphical and terminal frames in the same session.
(autoload 'pdf-view-mode "pdf-view" nil t)
(defun cosmos-pdf-open ()
  (if (display-graphic-p) (pdf-view-mode) (doc-view-mode)))
(add-to-list 'auto-mode-alist '("\\.pdf\\'" . cosmos-pdf-open))
