;;; campaign.el --- Campaign notebooks -*- lexical-binding: t; -*-
;; Keep the selection separate from the notes so switching or archiving a
;; campaign never changes file paths, Org IDs or links in a shared setting.
(require 'json)
(require 'transient)

(defun cosmos-campaign-name (name)
  (unless (and (stringp name)
               (string-match-p "\\`[[:alnum:]][[:alnum:] _'’&.,()-]*\\'" name))
    (user-error "Use a name beginning with a letter or number and no path separators"))
  name)

(defun cosmos-campaign-path (relative)
  (expand-file-name (concat "dnd/" relative) org-roam-directory))

(defun cosmos-campaign-read (path)
  (let ((file (cosmos-campaign-path path)))
    (when (file-exists-p file)
      (with-temp-buffer
        (insert-file-contents file)
        (json-parse-buffer :object-type 'alist)))))

(defun cosmos-campaign-write (path data)
  (let* ((file (cosmos-campaign-path path))
         (dir (file-name-directory file)))
    (with-file-modes #o700 (make-directory dir t))
    (let ((tmp (make-temp-file (expand-file-name ".saving-" dir))))
      (unwind-protect
          (progn
            (with-temp-file tmp
              (insert (json-serialize data) "\n"))
            (rename-file tmp file t))
        (when (file-exists-p tmp) (delete-file tmp))))))

(defun cosmos-campaign-file (name)
  (concat "campaigns/" (cosmos-campaign-name name) "/campaign.json"))

(defun cosmos-campaign-current ()
  (let* ((selection (cosmos-campaign-read "active.json"))
         (name (alist-get 'campaign selection)))
    (if name
        (let ((info (cosmos-campaign-read (cosmos-campaign-file name))))
          (unless (or (null info) (alist-get 'archived info))
            (cons (cons 'campaign name) info)))
      selection)))

(defun cosmos-campaign-settings ()
  (let ((dir (cosmos-campaign-path "settings")))
    (when (file-directory-p dir)
      (seq-filter (lambda (name) (file-directory-p (expand-file-name name dir)))
                  (directory-files dir nil "^[[:alnum:]]")))))

(defun cosmos-campaign-read-setting (&optional current)
  (cosmos-campaign-name
   (string-trim (completing-read "Setting (existing or new): "
                                 (cosmos-campaign-settings) nil nil nil nil current))))

(defun cosmos-campaign-save (name setting system date foundry)
  (let ((path (cosmos-campaign-file name)))
    (cosmos-campaign-ensure-overview 'setting setting)
    (cosmos-campaign-write path `((setting . ,setting) (system . ,system)
                                  (date . ,date) (foundry . ,foundry)))
    (cosmos-campaign-write "active.json" `((campaign . ,name)))
    (cosmos-campaign-ensure-overview 'campaign name (cosmos-campaign-current))
    (message "Active campaign: %s in %s" name setting)))

(defun cosmos-campaign-edit (&optional new)
  (interactive)
  (let* ((info (unless new (cosmos-campaign-current)))
         (name (if new
                   (cosmos-campaign-name (string-trim (read-string "Campaign name: ")))
                 (or (alist-get 'campaign info) (user-error "Select a campaign first")))))
    (when (and new (file-exists-p (cosmos-campaign-path (cosmos-campaign-file name))))
      (user-error "Campaign already exists, including archived campaigns"))
    (cosmos-campaign-save
     name (cosmos-campaign-read-setting (alist-get 'setting info))
     (read-string "Game system: " (or (alist-get 'system info) "D&D 5e"))
     (read-string "Start date: " (or (alist-get 'date info) (format-time-string "%F")))
     (read-string "Foundry world ID (optional): " (alist-get 'foundry info)))))

(defun cosmos-campaign-new ()
  (interactive)
  (cosmos-campaign-edit t)
  (cosmos-campaign-overview))

(defun cosmos-campaign-setting ()
  "Work on a setting without attaching it to a campaign."
  (interactive)
  (let ((setting (cosmos-campaign-read-setting)))
    (cosmos-campaign-ensure-overview 'setting setting)
    (cosmos-campaign-write "active.json" `((setting . ,setting)))
    (cosmos-setting-overview)
    (message "Working on setting: %s" setting)))

(defun cosmos-campaign-switch (&optional archived)
  (interactive)
  (let* ((root (cosmos-campaign-path "campaigns"))
         (choices
          (and (file-directory-p root)
               (seq-filter
                (lambda (name)
                  (let ((info (cosmos-campaign-read (cosmos-campaign-file name))))
                    (and info (eq archived (alist-get 'archived info)))))
                (directory-files root nil "^[[:alnum:]]")))))
    (unless choices (user-error "No %scampaigns available" (if archived "archived " "")))
    (let ((name (completing-read (if archived "Restore: " "Switch to: ") choices nil t)))
      (unless (member name choices) (user-error "Choose a campaign"))
      (when archived
        (let ((path (cosmos-campaign-file name)))
          (cosmos-campaign-write path (assq-delete-all 'archived (cosmos-campaign-read path)))))
      (cosmos-campaign-write "active.json" `((campaign . ,name)))
      (message "Active campaign: %s" name))))

(defun cosmos-campaign-restore ()
  (interactive)
  (cosmos-campaign-switch t))

(defun cosmos-campaign-archive ()
  (interactive)
  (let* ((info (cosmos-campaign-current))
         (name (or (alist-get 'campaign info) (user-error "Select a campaign first"))))
    (when (yes-or-no-p (format "Archive %s and keep its notes? " name))
      (cosmos-campaign-write (cosmos-campaign-file name)
                             (cons '(archived . t) (assq-delete-all 'campaign info)))
      (cosmos-campaign-write "active.json" (list (assq 'setting info)))
      (message "Archived %s. Its setting remains active" name))))

;; Keep campaign captures out of the personal note menu. The same templates
;; apply when a link introduces a new character or place mid-sentence.
(defconst cosmos-campaign-base-templates
  (mapcar
   (lambda (entry)
     (pcase-let ((`(,key ,label ,folder ,tag ,state . ,sections) entry))
       (list key label 'plain
             (concat "* " (car sections) "\n%?\n"
                     (mapconcat (lambda (section) (concat "\n* " section "\n"))
                                (cdr sections) ""))
             :target
             (list 'file+head
                   (concat folder "/${slug}-${id}.org")
                   (concat "#+title: ${title}\n#+filetags: :dnd:" tag ":" state ":\n\n"))
             :unnarrowed t)))
   '(("w" "World lore" "world" "world" "draft"
      "Premise" "How it shapes daily life" "History" "Open questions")
     ("c" "Civilization" "civilizations" "civilization" "draft"
      "Homeland" "Customs" "Power and trade" "Neighbors")
     ("r" "Religion or deity" "religions" "religion" "draft"
      "Beliefs" "Rituals and taboos" "Worshippers" "Conflicting accounts")
     ("f" "Faction" "factions" "faction" "draft"
      "Goal" "Resources" "Allies and rivals" "Next move")
     ("n" "Character" "characters" "character" "draft"
      "First impression" "Motivation" "Relationships" "Where to find them")
     ("l" "Location" "locations" "location" "draft"
      "What visitors notice" "People and factions" "Nearby places" "Current tension")
     ("a" "Artifact" "artifacts" "artifact" "draft"
      "Appearance" "Origin" "Power and cost" "Who wants it")
     ("p" "Story arc" "arcs" "arc" "draft"
      "Stakes" "People and places" "Choices" "Consequences")
     ("s" "DM secret" "secrets" "secret" "draft"
      "Hidden truth" "Who knows" "Clues" "Impact of discovery")
     ("i" "Inspiration" "inspiration" "inspiration" "reference"
      "Source" "Motif" "Possible adaptations")
     ("u" "Unconfirmed idea" "ideas" "idea" "draft"
      "What if" "Connections" "What needs deciding")
     ("h" "Session history" "sessions" "session" "draft"
      "Foundry journal" "Lasting changes" "Loose ends"))))

(defun cosmos-campaign-roots (info)
  (let ((name (alist-get 'campaign info))
        (world (alist-get 'setting info)))
    (append (when name `((campaign . ,(concat "dnd/campaigns/" (cosmos-campaign-name name) "/"))))
            (when world `((setting . ,(concat "dnd/settings/" (cosmos-campaign-name world) "/"))))
            '((library . "dnd/library/")))))

(defun cosmos-campaign-templates (roots)
  (cl-loop for base in cosmos-campaign-base-templates
           for scope = (pcase (car base)
                         ((or "w" "c" "r" "l" "f" "a") 'setting)
                         ("i" 'library)
                         (_ 'campaign))
           for parent = (alist-get scope roots)
           when parent collect
           (let* ((copy (copy-tree base))
                  (target (plist-get (nthcdr 4 copy) :target))
                  (path (concat parent (cadr target))))
             (setf (cadr target) path
                   (cadr copy) (format "%s (%s)" (cadr base) scope))
             (with-file-modes #o700
               (make-directory (expand-file-name (file-name-directory path) org-roam-directory) t))
             copy)))

(defun cosmos-campaign-filter (roots)
  (let ((dirs (mapcar (lambda (root) (expand-file-name (cdr root) org-roam-directory)) roots)))
    (lambda (node)
      (let ((file (org-roam-node-file node)))
        (and file (seq-some (lambda (dir) (file-in-directory-p file dir)) dirs))))))

(defun cosmos-campaign-notes (action)
  (cosmos-roam-start)
  (let* ((roots (if (eq action 'library)
                    (cosmos-campaign-roots nil)
                  (cosmos-campaign-roots
                   (or (cosmos-campaign-current)
                       (user-error "Choose n for a campaign or w for a setting first")))))
         (filter (cosmos-campaign-filter roots))
         (templates (cosmos-campaign-templates roots)))
    (pcase action
      ('capture (org-roam-capture :filter-fn filter :templates templates))
      ('insert (org-roam-node-insert filter :templates templates))
      (_ (org-roam-node-find nil nil filter nil :templates templates)))))

(defun cosmos-campaign-capture () (interactive) (cosmos-campaign-notes 'capture))
(defun cosmos-campaign-find () (interactive) (cosmos-campaign-notes 'find))
(defun cosmos-campaign-insert () (interactive) (cosmos-campaign-notes 'insert))
(defun cosmos-campaign-library () (interactive) (cosmos-campaign-notes 'library))

(defun cosmos-campaign-backlinks ()
  (interactive)
  (cosmos-roam-start)
  (org-roam-buffer-toggle))

(defun cosmos-campaign-heading ()
  (let* ((info (cosmos-campaign-current))
         (name (alist-get 'campaign info))
         (world (alist-get 'setting info)))
    (cond (name (format "D&D campaign — %s · %s" name world))
          (world (format "D&D campaign — Setting only · %s" world))
          (t "D&D campaign — Choose n or w to start"))))

(defun cosmos-campaign-dashboard ()
  "Show a fresh, linked index without writing generated notes into Roam."
  (interactive)
  (cosmos-roam-start)
  (let* ((info (cosmos-campaign-current))
         (roots (cosmos-campaign-roots info))
         (nodes (org-roam-node-list)))
    (pop-to-buffer (get-buffer-create "*D&D campaign*"))
    (let ((inhibit-read-only t))
      (erase-buffer)
      (insert (cosmos-campaign-heading) "\n")
      (when (alist-get 'campaign info)
        (insert (format "%s · Started %s\n" (alist-get 'system info) (alist-get 'date info)))
        (unless (string-empty-p (alist-get 'foundry info))
          (insert "Foundry world: " (alist-get 'foundry info) "\n")))
      (insert "\nSPC r w  Menu     g  Refresh     q  Close\n")
      (dolist (root roots)
        (insert "\n" (propertize (cdr root) 'face 'bold) "\n")
        (let ((matches (seq-filter (cosmos-campaign-filter (list root)) nodes)))
          (unless matches (insert "  No notes yet\n"))
          (dolist (node (sort matches (lambda (a b) (string-lessp (org-roam-node-title a)
                                                                   (org-roam-node-title b)))))
            (insert "  ")
            (insert-text-button (org-roam-node-title node)
                                'follow-link t 'node node
                                'action (lambda (button)
                                          (org-roam-node-visit (button-get button 'node))))
            (insert "\n"))))
      (goto-char (point-min))
      (special-mode)
      (use-local-map (copy-keymap special-mode-map))
      (local-set-key (kbd "SPC") cosmos-leader-map)
      (local-set-key (kbd "g") #'cosmos-campaign-dashboard)
      (local-set-key (kbd "TAB") #'forward-button)
      (local-set-key (kbd "RET") #'push-button)
      (evil-emacs-state))))

(transient-define-prefix cosmos-campaign-menu ()
  "Manage settings, campaigns and shared inspiration."
  [:description cosmos-campaign-heading
   ["Campaign"
    ("n" "New campaign" cosmos-campaign-new)
    ("s" "Switch campaign" cosmos-campaign-switch)
    ("d" "Dashboard" cosmos-campaign-dashboard)
    ("o" "Campaign overview" cosmos-campaign-overview)
    ("e" "Edit details" cosmos-campaign-edit)]
   ["Notes"
    ("c" "Capture" cosmos-campaign-capture)
    ("f" "Find" cosmos-campaign-find)
    ("i" "Insert link" cosmos-campaign-insert)
    ("b" "Roam backlinks" cosmos-campaign-backlinks)]
   ["World"
    ("w" "Setting only" cosmos-campaign-setting)
    ("v" "Setting overview" cosmos-setting-overview)
    ("l" "Shared library" cosmos-campaign-library)
    ("a" "Archive" cosmos-campaign-archive)
    ("r" "Restore" cosmos-campaign-restore)
    ("q" "Close" transient-quit-one)]])
(define-key cosmos-roam-map (kbd "w") #'cosmos-campaign-menu)
