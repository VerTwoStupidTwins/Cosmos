"""Sends research, design and planning subagents to ChatGPT, coding to the code profile, and keeps every other subagent local.

Hermes' default delegation strategy gives every subagent the same model. This one adds a
`route` choice to each delegate_task task:
  local          the route the delegation section of config.yaml describes, which is the
                 parent's local model when that section is empty (the default)
  research       ChatGPT at everyday reasoning
  deep-research  ChatGPT thinking hardest, only when the owner asks for a deep dive
  design         ChatGPT thinking hard, for designing a user interface (with the design skills)
  plan           ChatGPT thinking hard, for planning a change to the Cosmos repo before it is made
  code           a subagent running as the code profile, which changes the Cosmos repo in its own clone
                 and opens a pull request

Each ChatGPT route has a model and a reasoning effort, under delegation.backends.research-routing:
  model, effort:               research (default "gpt-6-sol", "medium")
  deep_model, deep_effort:     deep research (default "gpt-6-sol", "xhigh")
  design_model, design_effort: UI design (default "gpt-6-sol", "high")
  plan_model, plan_effort:     planning; without plan_model there is no plan route (effort default "high")
  designs_dir:  where design subagents keep their mock-ups and screenshots
  code_profile: the Hermes profile coding subagents run as; without it there is no code route
                (the code profile itself leaves it unset, so it never hands work to itself)
  repo:         the code profile's clone of Cosmos, for the guidance
  provider:     the provider's ID (default Hermes' own ChatGPT subscription provider)
"""

from agent.delegation_provider import DelegationProvider, DelegationRouteError

# Hermes' bundled provider for a ChatGPT subscription, signed in with `hermes auth add openai-codex`.
CHATGPT_PROVIDER = "openai-codex"
# gpt-6-sol is the strongest model every paid ChatGPT plan has (Hermes' own default for this provider); the routes
# differ in how long it thinks rather than in the model.
DEFAULT_MODEL = "gpt-6-sol"
TIERS = {
    # route: (model setting, default model, effort setting, default effort, label)
    "research": ("model", DEFAULT_MODEL, "effort", "medium", "ChatGPT research"),
    "deep-research": ("deep_model", DEFAULT_MODEL, "deep_effort", "xhigh", "ChatGPT deep research"),
    "design": ("design_model", DEFAULT_MODEL, "design_effort", "high", "ChatGPT design"),
    "plan": ("plan_model", None, "plan_effort", "high", "ChatGPT planning"),
}

# Routes whose subagent needs the whole brief in the task's context, and the shortest context accepted for them.
BRIEFED_ROUTES = ("plan", "code")
MIN_BRIEF = 300

ROUTE_DESCRIPTION = (
    "Which model runs this subagent. 'research' is for research only: gathering and "
    "comparing information from many web sources, checking claims, or writing a sourced "
    "report. 'deep-research' uses a stronger, costlier model and is only for when the user "
    "explicitly asks for a deep dive or an in-depth, thorough investigation. 'design' is for designing "
    "or redesigning a user interface (an app, page, dashboard, panel or desktop element): it returns "
    "rendered mock-ups and a spec, not finished code."
)
PLAN_DESCRIPTION = (
    " 'plan' is for planning a change to the homelab's configuration (the Cosmos repo) that is more than a "
    "small edit: it reads the repo and returns a plan, and changes nothing."
)
CODE_DESCRIPTION = (
    " 'code' is for changing the homelab's configuration or code (the Cosmos repo): it makes the change on a "
    "branch and opens a pull request."
)
LOCAL_DESCRIPTION = " Everything else, including file work, system tasks and images, uses 'local'. Defaults to 'local'."

GUIDANCE = (
    "Set route='research' on a task only when it is research, and route='deep-research' only "
    "when the user asks for a deep dive. Give research tasks the web and browser toolsets. Both "
    "research routes use the owner's limited ChatGPT subscription and send the task to OpenAI, "
    "so never send them private files, secrets, the owner's notes or memories, or explicit content. If a "
    "research task fails, for example at a usage limit, tell the user and redo it with route='local'. "
    "Ask research tasks for figures where a picture explains better than words (examples of each kind, a "
    "process, a map): the subagent makes them itself with the figures tools of the vault the report is for "
    "(mcp__figures__* for the Notes vault, mcp__campaign_figures__* for the campaigns vault) and puts their embed "
    "lines and captions in its report. Keep those lines as they are when filing it. "
    "Tell every research task to return its report to you and not to file anything itself: one question "
    "is one report, so when several tasks share a question, merge their reports into one. "
    "File the report yourself: game research in the campaigns vault with mcp__campaign_research__create, "
    "everything else in the Notes vault's Wiki folder with mcp__wiki__create. Search the vault first, so a "
    "report adds to what is there rather than repeating it, and link related notes."
)

DESIGN_GUIDANCE = (
    " Set route='design' when the user asks for a user interface to be designed or redesigned, or when a "
    "build needs its UI designed before anyone writes it. Put the whole brief in the task: what it is, who uses "
    "it and on what (desktop, phone, TV), what it must show and do, the user's own words about the look, and "
    "whether it belongs to Cosmos (the user's desktop, homepage and homelab pages) or stands alone. Tell it to "
    "load the ui-design and frontend-design skills with skill_view before anything else, and to work in "
    "{dir}/<short-name>. The first pass returns two or three rendered directions and a recommendation. Before "
    "showing them, have Gemini review each direction's screenshots with design_review (the user finds it the "
    "better eye for visual design), then show the user the screenshots with Gemini's verdict and main points and "
    "let them choose. Continue that same subagent (action='continue') with the choice, any changes, and the "
    "points of Gemini's review that apply to the chosen direction, to refine it; review the refined screenshots "
    "again with design_review's conversation_id before calling it done. When the design is settled, build it yourself or hand it "
    "on with its spec; never start building from a direction the user hasn't chosen. The same rules on "
    "private content apply as for research."
)

PLAN_GUIDANCE = (
    " Set route='plan' before a change to the Cosmos repo that touches more than one or two files, adds a "
    "service, or where the right approach isn't obvious. Give it the request in the user's words, what you "
    "already found, and the repo's path ({repo}); tell it to read AGENTS.md there first and to change nothing "
    "in the repo. It designs the change and writes it as a diff against origin/main, trying it in a scratch "
    "copy and checking it only by evaluating each affected host (nix eval of toplevel.drvPath, about a minute "
    "each): no full builds, since CI builds every host on the pull request. It returns the decisions and why, "
    "the whole diff inline in its reply (not as a file: scratch files are deleted after a day), how it was "
    "checked, what the owner has to do by hand, and a last line naming the model it runs on, for the commit's "
    "Co-Authored-By line. The repo is public, so the plan route may read it, but "
    "never send it secrets, the owner's notes or memories. If it fails, for example at a usage limit, plan "
    "the change yourself."
)

CODE_GUIDANCE = (
    " Set route='code' when the user asks for a change to the homelab's configuration or code: a new service, "
    "a setting, an update, or a fix whose cause is in the config. The subagent works in its own clone of the "
    "Cosmos repo ({repo}), makes the change on a branch and opens a pull request "
    "on git.gatica.one; it never deploys, and it can't read or add secrets. Put everything it needs in the task: "
    "the user's request in their words, what you found while diagnosing (logs, metrics, the cause), and, when a "
    "plan subagent made one, its whole plan with the diff verbatim. With a diff, its job is short: apply it on "
    "a new branch, adapt only where the files have moved on, evaluate the affected hosts, commit with the "
    "plan's reasons in the message, push, open the pull request, and fix the branch if CI fails; it doesn't "
    "redesign the change. Tell it to read AGENTS.md in the repo before anything else (it says how to work "
    "there), and to return the pull request's link, which hosts it affects, and what the owner must do by "
    "hand. Pass all of that on to the user: they review and merge the pull request, then deploy. Let it "
    "finish rather than doing its work yourself; if it fails, continue it with what went wrong."
)


class ResearchRoutingProvider(DelegationProvider):
    @property
    def name(self) -> str:
        return "research-routing"

    @property
    def display_name(self) -> str:
        return "Research on ChatGPT"

    @property
    def summary(self) -> str:
        return (
            "Research, UI design and planning subagents run on ChatGPT, coding subagents as the code profile; "
            "every other subagent stays local."
        )

    def _routes(self, config):
        settings = self.settings(config)
        routes = ["local", "research", "deep-research", "design"]
        if settings.get("plan_model"):
            routes.append("plan")
        if settings.get("code_profile"):
            routes.append("code")
        return routes

    def task_parameters(self, config):
        routes = self._routes(config)
        description = ROUTE_DESCRIPTION
        if "plan" in routes:
            description += PLAN_DESCRIPTION
        if "code" in routes:
            description += CODE_DESCRIPTION
        description += LOCAL_DESCRIPTION
        return {"route": {"type": "string", "enum": routes, "description": description}}

    def description(self, config):
        settings = self.settings(config)
        routes = self._routes(config)
        designs = str(settings.get("designs_dir") or "~/designs")
        repo = str(settings.get("repo") or "the code profile's clone")
        text = GUIDANCE + DESIGN_GUIDANCE.format(dir=designs)
        if "plan" in routes:
            text += PLAN_GUIDANCE.format(repo=repo)
        if "code" in routes:
            text += CODE_GUIDANCE.format(repo=repo)
        return text

    def route_task(self, task, config):
        route = task.get("route") or "local"
        settings = self.settings(config)
        if route not in self._routes(config):
            raise DelegationRouteError(f"There is no '{route}' route here; use one of {self._routes(config)}.")
        # A plan or code subagent starts with nothing but its task. Sent with a goal alone (it happened: the plan a
        # plan subagent had made was left out), it starts the work over from scratch, so such a task is refused.
        if route in BRIEFED_ROUTES and len(str(task.get("context") or "")) < MIN_BRIEF:
            raise DelegationRouteError(
                f"A '{route}' task needs a full brief in its context (at least {MIN_BRIEF} characters): the user's "
                "request in their words, what you found, the repo path, and for 'code' the plan if one was made. "
                "Send it again with that context."
            )
        if route == "code":
            return {"profile": str(settings["code_profile"]), "label": "Cosmos coding"}
        tier = TIERS.get(route)
        if tier is None:
            # The same route Hermes' default strategy takes.
            return {k: v for k, v in config.items() if k != "service_tier"}
        model_setting, default_model, effort_setting, default_effort, label = tier
        return {
            "provider": str(settings.get("provider") or CHATGPT_PROVIDER),
            "model": str(settings.get(model_setting) or default_model),
            "reasoning_effort": str(settings.get(effort_setting) or default_effort),
            "label": label,
            # A failed ChatGPT task is reported back, so the agent can redo it locally on purpose.
            "fallback_providers": [],
        }


def register(ctx) -> None:
    ctx.register_delegation_provider(ResearchRoutingProvider())
