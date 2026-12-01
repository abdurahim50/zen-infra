#!/usr/bin/env bash
# Fixture for run-tests.sh: check-raw-output.sh MUST flag exactly 3 lines here.
EV=/tmp/evidence
cat "$EV/04-positive.txt"
kubectl -n inventory logs p1 --all-containers
tail -5 "$EV/08-destroy.log"
# The lines below are allowed and must not be flagged.
show "$EV/04-positive.txt"
kubectl -n inventory logs p1 --all-containers 2>&1 | mask
tail -5 "$EV/08-destroy.log" | mask
kubectl -n inventory logs p1 -c psql > "$EV/p1.txt" 2>&1
h=$(cat "$EV/hash")
