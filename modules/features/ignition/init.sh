# The official image sources this file as postgres during first initialization.
# Keep the JDBC password out of the Nix store, process arguments and logs.
(
  umask 077
  od -An -tx1 -N32 /dev/urandom | tr -d ' \n' > /var/lib/postgresql/ignition-password
  test "$(wc -c < /var/lib/postgresql/ignition-password)" -eq 64
)
psql -v ON_ERROR_STOP=1 -U postgres -d postgres <<'SQL'
ALTER ROLE postgres PASSWORD NULL;
CREATE ROLE ignition LOGIN;
DO $$
BEGIN
  EXECUTE format('ALTER ROLE ignition PASSWORD %L',
    pg_read_file('/var/lib/postgresql/ignition-password'));
END $$;
CREATE DATABASE ignition OWNER ignition;
REVOKE CONNECT ON DATABASE postgres, template1 FROM PUBLIC;
SQL
