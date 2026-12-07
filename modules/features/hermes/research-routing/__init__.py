"""Sends research and UI design subagents to Claude and keeps every other subagent local.

Hermes' default delegation strategy gives every subagent the same model. This one adds a
`route` choice to each delegate_task task:
  local          the route the delegation section of config.yaml describes, which is the
                 parent's local model when that section is empty (the default)
  research       Claude's everyday research model
  deep-research  Claude's strongest model, only when the owner asks for a deep dive
  design         Claude's strongest model, for designing a user interface (with the design skills)

Settings, under delegation.backends.research-routing:
  model:       the Claude model alias for research (default "sonnet")
  deep_model:  the Claude model alias for deep research (default "opus")
  design_model: the Claude model alias for UI design (default "opus")
  designs_dir: where design subagents keep their mock-ups and screenshots
  provider:    the Claude provider's ID (default the subscription plugin's)
"""

from agent.delegation_provider import DelegationProvider

CLAUDE_PROVIDER = "claude-subscription-directsdk-experimental"
TIERS = {
    # route: (setting name, default model, label)
    "research": ("model", "sonnet", "Claude research"),
    "deep-research": ("deep_model", "opus", "Claude deep research"),
    "design": ("design_model", "opus", "Claude design"),
}

ROUTE_PARAMETER = {
    "type": "string",
    "enum": ["local", *TIERS],
    "description": (
        "Which model runs this subagent. 'research' is for research only: gathering and "
        "comparing information from many web sources, checking claims, or writing a sourced "
        "report. 'deep-research' uses a stronger, costlier model and is only for when the user "
        "explicitly asks for a deep dive or an in-depth, thorough investigation. 'design' is for designing "
        "or redesigning a user interface (an app, page, dashboard, panel or desktop element): it returns "
        "rendered mock-ups and a spec, not finished code. Everything else, "
        "including coding, file work, system tasks and images, uses 'local'. Defaults to 'local'."
    ),
}

GUIDANCE = (
    "Set route='research' on a task only when it is research, and route='deep-research' only "
    "when the user asks for a deep dive. Give research tasks the web and browser toolsets. Both "
    "research routes use the owner's limited Claude subscription and send the task to Anthropic, "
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
    "{dir}/<short-name>. The first pass returns two or three rendered directions and a recommendation: show "
    "the user their screenshots and let them choose, then continue that same subagent (action='continue') "
    "with the choice and any changes to refine it. When the design is settled, build it yourself or hand it "
    "on with its spec; never start building from a direction the user hasn't chosen. The same rules on "
    "private content apply as for research."
)


class ResearchRoutingProvider(DelegationProvider):
    @property
    def name(self) -> str:
        return "research-routing"

    @property
    def display_name(self) -> str:
        return "Research on Claude"

    @property
    def summary(self) -> str:
        return "Research and UI design subagents run on Claude, deep dives and design on its strongest model; every other subagent stays local."

    def task_parameters(self, config):
        return {"route": ROUTE_PARAMETER}

    def description(self, config):
        designs = str(self.settings(config).get("designs_dir") or "~/designs")
        return GUIDANCE + DESIGN_GUIDANCE.format(dir=designs)

    def route_task(self, task, config):
        tier = TIERS.get(task.get("route"))
        if tier is None:
            # The same route Hermes' default strategy takes.
            return {k: v for k, v in config.items() if k != "service_tier"}
        setting, default_model, label = tier
        settings = self.settings(config)
        return {
            "provider": str(settings.get("provider") or CLAUDE_PROVIDER),
            "model": str(settings.get(setting) or default_model),
            "label": label,
            # A failed Claude task is reported back, so the agent can redo it locally on purpose.
            "fallback_providers": [],
        }


def register(ctx) -> None:
    ctx.register_delegation_provider(ResearchRoutingProvider())
