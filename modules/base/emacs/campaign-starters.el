;;; campaign-starters.el --- Editable campaign and setting overviews -*- lexical-binding: t; -*-

(defconst cosmos-setting-outline
  "* World overview
What would a traveler notice here before the end of their first day?

* Creation myth
What story do children learn, and who tells a different version?

* Cosmology
Where do souls go after death? What could bring one back?

* Planes of existence
Where can someone cross between worlds, and what does passage cost?

* Pantheon
Which gods share a temple? Whose name is forbidden there?

* Magic system
What can magic never fix? Who gets to learn it?

* Geography and climate
Which natural barrier shapes travel? When is it passable?

* Continents
Sketch the starting region. What do people believe lies beyond the map?

* Nations and civilizations
Who claims the borderlands, and who actually governs them?

* Peoples and cultures
Which traditions cross borders? What do outsiders misunderstand?

* Languages
How do strangers trade, swear an oath or ask for shelter?

* Historical timeline
Which past event still decides who holds power today?

* Calendar and timekeeping
What marks the new year? Which approaching festival changes daily life?

* Economics and trade
What must the starting town import? Who controls the route?

* Technology
What tool or invention is changing how people work?

* Flora and fauna
Which creature or plant do locals rely on, fear or protect?

* Major conflicts
What do two rival powers both need, and why is it scarce?

* Mysteries and secrets
What is true across every campaign here? Keep party discoveries in their own notes.

* Inspiration and references
Link sources and record what you changed for this setting.
")

(defconst cosmos-campaign-outline
  "* Campaign overview
** Elevator pitch
In two sentences, who are the heroes and what do they risk?
** Themes
Which question should the party face more than once?
** Tone and atmosphere
What should the opening scene feel like?
** Genre
What kinds of adventures will players spend time on?
** Central conflict
Who wants incompatible outcomes, and why now?

* Player information
** Party members
Link each character and record what holds the group together.
** Character motivations
What does each hero want badly enough to take a risk?
** Personal storylines
Which person, place or promise could draw each hero into the conflict?

* Campaign structure
** Starting location
Link the home base and name someone the party can trust.
** Inciting incident
What interrupts ordinary life and demands a decision?
** Major story arcs
Link the conflicts that will advance if the party does nothing.
** Potential endings
How could different player choices change the world?

* Major powers
** Allies
What help can they offer, and what will they ask in return?
** Antagonists
What is their next move? What could make them change course?
** Neutral factions
What would persuade them to take a side?

* Dungeon Master notes
** Secrets
Who knows the truth? Where can the party find clues?
** Unresolved questions
What can the players decide through play?
** House rules
Which rules should everyone agree on before making characters?
** Session zero
- [ ] Agree on tone, boundaries and how to pause play.
- [ ] Connect the characters to each other and the opening situation.
- [ ] Decide how to handle absences, recaps and any recording.

* Foundry integration
** Journals
Link player handouts and record who can see them.
** Maps and scenes
Which scene opens the game? What must stay hidden?
")

(defun cosmos-campaign-overview-file (kind name)
  (cosmos-campaign-path
   (format "%ss/%s/overview.org" kind (cosmos-campaign-name name))))

(defun cosmos-campaign-ensure-overview (kind name &optional info)
  "Create a missing overview once. Leave existing files and open edits alone."
  (cosmos-roam-start)
  (let ((file (cosmos-campaign-overview-file kind name)))
    (unless (file-exists-p file)
      (with-file-modes #o700 (make-directory (file-name-directory file) t))
      (with-temp-buffer
        (insert ":PROPERTIES:\n:ID: " (org-id-new) "\n:END:\n"
                "#+title: " name " — " (capitalize (symbol-name kind)) " overview\n"
                "#+filetags: :dnd:" (symbol-name kind) ":overview:draft:\n\n")
        (if (eq kind 'setting)
            (insert cosmos-setting-outline)
          (let* ((world (alist-get 'setting info))
                 (source (cosmos-campaign-ensure-overview 'setting world))
                 (id (with-temp-buffer
                       (insert-file-contents source)
                       (when (re-search-forward "^:ID:[ \t]+\\([^ \t\n]+\\)" nil t)
                         (match-string 1)))))
            (insert "At creation\n"
                    "- Setting :: " (if id (format "[[id:%s][%s]]" id world) world) "\n"
                    "- System :: " (alist-get 'system info) "\n"
                    "- Start date :: " (alist-get 'date info) "\n"
                    "- Foundry world ID :: " (alist-get 'foundry info) "\n\n"
                    cosmos-campaign-outline)))
        ;; Two Emacs sessions can open the same starter before either saves.
        (let ((coding-system-for-write 'utf-8-unix))
          (with-file-modes #o600
            (write-region (point-min) (point-max) file nil 'silent nil 'excl))))
      (org-roam-db-update-file file))
    file))

(defun cosmos-campaign-open-overview (kind)
  (let* ((info (cosmos-campaign-current))
         (name (or (alist-get kind info) (user-error "Select a %s first" kind))))
    (find-file (cosmos-campaign-ensure-overview kind name info))))

(defun cosmos-campaign-overview ()
  (interactive)
  (cosmos-campaign-open-overview 'campaign))

(defun cosmos-setting-overview ()
  (interactive)
  (cosmos-campaign-open-overview 'setting))
