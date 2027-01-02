;; Keep campaign captures out of the personal note menu. The same templates
;; apply when a link introduces a new character or place mid-sentence.
(defconst cosmos-campaign-templates
  (mapcar
   (lambda (entry)
     (pcase-let ((`(,key ,label ,folder ,tag ,state . ,sections) entry))
       (list key label 'plain
             (concat "* " (car sections) "\n%?\n"
                     (mapconcat (lambda (section) (concat "\n* " section "\n"))
                                (cdr sections) ""))
             :target
             (list 'file+head
                   (concat "campaign/" folder "/${slug}-${id}.org")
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

(defun cosmos-campaign-start ()
  "Create template parents before Roam visits a new file in a missing directory."
  (cosmos-roam-start)
  (with-file-modes #o700
    (dolist (template cosmos-campaign-templates)
      (let ((path (cadr (plist-get (nthcdr 4 template) :target))))
        (make-directory (expand-file-name (file-name-directory path) org-roam-directory) t)))))

(defun cosmos-campaign-node-p (node)
  (let ((file (org-roam-node-file node)))
    (and file (file-in-directory-p file (expand-file-name "campaign/" org-roam-directory)))))

(require 'transient)

(defun cosmos-campaign-capture ()
  (interactive)
  (cosmos-campaign-start)
  (org-roam-capture :filter-fn #'cosmos-campaign-node-p
                    :templates cosmos-campaign-templates))

(defun cosmos-campaign-find ()
  (interactive)
  (cosmos-campaign-start)
  (org-roam-node-find nil nil #'cosmos-campaign-node-p nil
                      :templates cosmos-campaign-templates))

(defun cosmos-campaign-insert ()
  (interactive)
  (cosmos-campaign-start)
  (org-roam-node-insert #'cosmos-campaign-node-p
                        :templates cosmos-campaign-templates))

(transient-define-prefix cosmos-campaign-menu ()
  "Open the campaign notebook."
  ["D&D campaign"
   ("c" "Capture a note" cosmos-campaign-capture)
   ("f" "Find a note" cosmos-campaign-find)
   ("i" "Insert a link" cosmos-campaign-insert)
   ("q" "Close" transient-quit-one)])

(define-key cosmos-roam-map (kbd "w") #'cosmos-campaign-menu)
