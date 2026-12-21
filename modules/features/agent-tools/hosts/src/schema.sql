-- The hosts tool's own record, which only it (hermes-hosts) writes: the agent, as hermes, can't change an approval or the
-- history of what ran.

-- Requests waiting for, or decided by, the owner. The owner decides through decide() alone (granted to their login
-- and, later, the chat bridge's), so a decision is always pending -> approved/denied, stamped with who made it.
CREATE TABLE approvals (
    id bigserial PRIMARY KEY,
    asked_at timestamptz NOT NULL DEFAULT now(),
    host text NOT NULL,
    kind text NOT NULL CHECK (kind IN ('run', 'fix', 'root')),
    -- Exactly what runs once approved: the request hermes-remote receives.
    request jsonb NOT NULL,
    -- The same, as the owner reads it.
    command text NOT NULL,
    why text NOT NULL,
    incident_id bigint,
    -- The decision model's verdict, for the owner to weigh.
    decision text,
    status text NOT NULL DEFAULT 'pending'
        CHECK (status IN ('pending', 'approved', 'denied', 'expired', 'running', 'done')),
    decided_at timestamptz,
    decided_by text,
    result jsonb
);
CREATE INDEX approvals_open ON approvals (asked_at) WHERE status IN ('pending', 'approved');

-- Everything sent to a host, approved or not, and how it went.
CREATE TABLE commands (
    id bigserial PRIMARY KEY,
    at timestamptz NOT NULL DEFAULT now(),
    host text NOT NULL,
    kind text NOT NULL CHECK (kind IN ('check', 'read', 'run', 'fix', 'root')),
    command text NOT NULL,
    unit text,
    why text,
    incident_id bigint,
    approved_by text NOT NULL CHECK (approved_by IN ('allow-list', 'decision-model', 'owner')),
    approval_id bigint REFERENCES approvals (id),
    ok boolean NOT NULL,
    exit_code integer,
    error text,
    output_bytes integer
);
-- The decision model's fixes per unit in the last day (two at most, then the owner).
CREATE INDEX commands_solo ON commands (host, unit, at) WHERE kind = 'fix' AND approved_by = 'decision-model';

CREATE FUNCTION decide(request_id bigint, approve boolean) RETURNS text
LANGUAGE plpgsql SECURITY DEFINER SET search_path = public AS $$
DECLARE
    r approvals;
BEGIN
    UPDATE approvals
    SET status = CASE WHEN approve THEN 'approved' ELSE 'denied' END, decided_at = now(), decided_by = session_user
    WHERE id = request_id AND status = 'pending' AND asked_at > now() - interval '24 hours'
    RETURNING * INTO r;
    IF NOT FOUND THEN
        RETURN 'no request #' || request_id || ' is waiting (decided already, expired after a day, or never asked)';
    END IF;
    RETURN r.status || ' #' || request_id || ' on ' || r.host || ': ' || r.command;
END
$$;
REVOKE ALL ON FUNCTION decide(bigint, boolean) FROM PUBLIC;
