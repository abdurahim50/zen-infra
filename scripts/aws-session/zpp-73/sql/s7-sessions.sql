-- S7: the service users' database sessions and whether each uses TLS.
-- A boolean joined to text renders as true/false (never t/f): check_sessions
-- in checks.sh matches that form.
SELECT a.usename || '|' || s.ssl || '|' || count(*)
  FROM pg_stat_activity a JOIN pg_stat_ssl s ON s.pid = a.pid
 WHERE a.usename LIKE 'svc_%' GROUP BY a.usename, s.ssl ORDER BY 1;
