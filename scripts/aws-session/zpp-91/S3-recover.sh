#!/usr/bin/env bash
# S3-recover (ZPP-87 session, Dec 14): the admin's password login is refused
# ("PAM authentication failed") while it holds the temporary grant of
# svc_inventory_migrate, even with INHERIT FALSE (ZPP-86; fixed in ZPP-89 by
# creating the schema in one transaction, so this is for an older S3 or an
# unexpected lockout; ZPP-88 session copy). Same recovery as
# the ZPP-73 session: one login as pharma_admin with an IAM token, REVOKE the
# grant, then prove the password login works again. The token is a credential:
# it goes to psql on stdin only and is never printed or saved.
# shellcheck source=lib.sh
. "$(cd "$(dirname "$0")" && pwd)/lib.sh"
[ -n "${S2_DONE:-}" ] || stop "run S2 first"
[ -z "${S3_DONE:-}" ] || stop "S3 already done"
need_cluster
kubectl -n dbadmin wait --for=condition=Ready pod/dbadmin --timeout=60s > /dev/null || stop "admin pod not Ready"
echo "== password login (expected to be refused now)"
if admin_sql "SELECT 1;" > "$EV/03-recover-before.txt" 2>&1; then
  say "password login works: nothing to recover; run S3-users.sh"; exit 0
fi
grep -q 'PAM authentication failed' "$EV/03-recover-before.txt" || { show "$EV/03-recover-before.txt"; stop "refused for another reason"; }
pass "password login refused with PAM: the admin is treated as IAM-only"
echo "== one IAM token login as pharma_admin: REVOKE the temporary grant"
tok=$(aws rds generate-db-auth-token --hostname "$PGHOST" --port 5432 --username pharma_admin --region "$AWS_REGION") || stop "token"
[ -n "$tok" ] || stop "empty token"
# shellcheck disable=SC2016  # expands in the pod
printf '%s\n' "$tok" | kubectl -n dbadmin exec -i dbadmin -- sh -c \
  'read -r PGPASSWORD; export PGPASSWORD; psql "host='"$PGHOST"' port=5432 dbname=pharmadb user=pharma_admin sslmode=verify-full sslrootcert=/certs/global-bundle.pem" -v ON_ERROR_STOP=1 -Atc "$1"' sh "$(< "$SQL/s3-revoke.sql")" \
  > "$EV/03-revoke.txt" 2>&1; rc=$?
unset tok
[ "$rc" = 0 ] || { show "$EV/03-revoke.txt"; stop "IAM token login or REVOKE failed"; }
why=$(check_revoke "$EV/03-revoke.txt") || { show "$EV/03-revoke.txt"; stop "$why"; }
pass "grant revoked through the IAM token login"
echo "== password login again"
ok=no; for _ in 1 2 3 4 5 6; do admin_sql "SELECT 1;" > "$EV/03-recover-after.txt" 2>&1 && { ok=yes; break; }; sleep 10; done
[ "$ok" = yes ] || { show "$EV/03-recover-after.txt"; stop "password login still refused after the revoke"; }
pass "admin password login works again"
echo "Next: bash S3-users.sh (re-runnable since ZPP-89)"
elapsed
