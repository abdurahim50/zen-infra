#!/usr/bin/env bash
# S3-finish (ZPP-87 session, Dec 14): S3 stopped at "schema" when the kubectl
# exec stream closed (websocket 1006) after psql had printed GRANT ROLE and
# CREATE SCHEMA. Re-running S3 would fail on CREATE USER. This finishes S3
# from the state the database is in: it reads that state first and stops
# unless it is exactly "users created, schema created, grant still present"
# or "grant already revoked"; then runs the same admin check, revoke and
# read-back as S3, with the same checks.
# shellcheck source=lib.sh
. "$(cd "$(dirname "$0")" && pwd)/lib.sh"
[ -n "${S2_DONE:-}" ] || stop "run S2 first"
[ -z "${S3_DONE:-}" ] || stop "S3 already done"
need_cluster
kubectl -n dbadmin wait --for=condition=Ready pod/dbadmin --timeout=60s > /dev/null || stop "admin pod not Ready"
state=$(admin_sql "SELECT string_agg(rolname || ':' || rolcanlogin, ',' ORDER BY rolname) FROM pg_roles WHERE rolname IN ('svc_inventory','svc_inventory_migrate');
SELECT coalesce((SELECT nspowner::regrole::text FROM pg_namespace WHERE nspname = 'inventory'), 'none');
SELECT pg_has_role('pharma_admin', 'svc_inventory_migrate', 'SET');
SELECT has_database_privilege('svc_inventory', 'pharmadb', 'CONNECT') AND has_database_privilege('svc_inventory_migrate', 'pharmadb', 'CONNECT');") \
  || stop "state query failed (admin login): do not retry blindly, paste this"
printf '%s\n' "$state" > "$EV/03-finish-state.txt"; show "$EV/03-finish-state.txt"
roles=$(sed -n 1p <<< "$state"); owner=$(sed -n 2p <<< "$state"); can_set=$(sed -n 3p <<< "$state"); conn=$(sed -n 4p <<< "$state")
[ "$roles" = "svc_inventory:true,svc_inventory_migrate:true" ] || stop "users not as S3 creates them ($roles)"
[ "$owner" = svc_inventory_migrate ] || stop "schema inventory owner is '$owner'"
[ "$conn" = t ] || stop "CONNECT grants missing"
pass "users exist with LOGIN, CONNECT granted, schema owned by svc_inventory_migrate (S3 SQL completed before the stream closed)"
if [ "$can_set" = t ]; then
  admin_sql "$(< "$SQL/s3-admin-check.sql")" > "$EV/03-admin-check.txt" 2>&1 \
    || { show "$EV/03-admin-check.txt"; stop "admin check failed (see ZPP-86)"; }
  why=$(check_admin "$EV/03-admin-check.txt") || { show "$EV/03-admin-check.txt"; stop "$why"; }
  pass "while the grant exists, the admin does not inherit rds_iam"
  admin_sql "$(< "$SQL/s3-revoke.sql")" > "$EV/03-revoke.txt" 2>&1 \
    || { show "$EV/03-revoke.txt"; stop "revoke"; }
  why=$(check_revoke "$EV/03-revoke.txt") || { show "$EV/03-revoke.txt"; stop "$why"; }
  pass "temporary grant revoked"
elif [ "$can_set" = f ]; then
  say "grant already absent: nothing to revoke"
else
  stop "unexpected grant state '$can_set'"
fi
admin_sql "$(< "$SQL/s3-readback.sql")" > "$EV/03-roles.txt" 2>&1 \
  || { show "$EV/03-roles.txt"; stop "roles query"; }
show "$EV/03-roles.txt"
why=$(check_readback "$EV/03-roles.txt" "$SQL/s3-readback.expected") || stop "$why"
pass "both users LOGIN + rds_iam; schema owned by svc_inventory_migrate; the admin never inherited rds_iam and cannot use the owner role"
save S3_DONE "$(now)"
echo "Next: bash S4-argocd.sh"
elapsed
