-- The incident log, version 1. Applied once by the incidents tool at start (schema_version says which versions are in).

CREATE TABLE incidents (
    id bigserial PRIMARY KEY,
    opened_at timestamptz NOT NULL DEFAULT now(),
    updated_at timestamptz NOT NULL DEFAULT now(),
    closed_at timestamptz,
    -- open: just seen; investigating; fixing: a fix is under way; waiting: on the owner (an approval, a merge);
    -- resolved or dismissed (a false alarm, or nothing to do) close it.
    status text NOT NULL DEFAULT 'open'
        CHECK (status IN ('open', 'investigating', 'fixing', 'waiting', 'resolved', 'dismissed')),
    severity text NOT NULL DEFAULT 'warning' CHECK (severity IN ('info', 'warning', 'critical')),
    -- What opened it: an Alertmanager alert, the daily check, the owner, or the agent noticing something itself.
    source text NOT NULL CHECK (source IN ('alert', 'daily-check', 'owner', 'agent')),
    title text NOT NULL,
    host text,
    service text,
    symptom text NOT NULL DEFAULT '',
    diagnosis text NOT NULL DEFAULT '',
    resolution text NOT NULL DEFAULT '',
    pr_url text,
    -- Alertmanager's fingerprint: a repeat of the same alert finds the incident already open.
    alert_fingerprint text,
    -- The agent's conversation that works on it, for picking it up elsewhere.
    conversation_id text,
    -- The memory item its summary went into when it closed.
    memory_id bigint,
    search tsvector GENERATED ALWAYS AS (
        to_tsvector('english', title || ' ' || coalesce(host, '') || ' ' || coalesce(service, '') || ' ' || symptom
            || ' ' || diagnosis || ' ' || resolution)
    ) STORED,
    CHECK ((closed_at IS NULL) = (status NOT IN ('resolved', 'dismissed')))
);
CREATE INDEX incidents_search ON incidents USING gin (search);
CREATE INDEX incidents_open ON incidents (opened_at) WHERE closed_at IS NULL;
CREATE UNIQUE INDEX incidents_open_alert ON incidents (alert_fingerprint)
    WHERE closed_at IS NULL AND alert_fingerprint IS NOT NULL;

-- Everything done on an incident, in order: what was looked at, run, changed, and who allowed it.
CREATE TABLE steps (
    id bigserial PRIMARY KEY,
    incident_id bigint NOT NULL REFERENCES incidents ON DELETE CASCADE,
    at timestamptz NOT NULL DEFAULT now(),
    -- observation: something found; command: a read-only check run; action: a change made on a host;
    -- approval: an approval asked or given; note: anything else.
    kind text NOT NULL CHECK (kind IN ('observation', 'command', 'action', 'approval', 'note')),
    summary text NOT NULL,
    host text,
    -- What an action acted on, such as a systemd unit: the decision model's daily limit counts by host and target.
    target text,
    command text,
    approved_by text CHECK (approved_by IN ('allow-list', 'decision-model', 'owner', 'none')),
    outcome text CHECK (outcome IN ('ok', 'failed', 'denied', 'pending'))
);
CREATE INDEX steps_incident ON steps (incident_id, at);
CREATE INDEX steps_actions ON steps (host, target, at) WHERE kind = 'action';
