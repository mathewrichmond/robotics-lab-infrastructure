#!/usr/bin/env bash
set -u
SENTINEL=Z
A='[{"role":"user","content":"hi: '"$SENTENEL"'"}]'
echo "A ok: $A"
B='x'"$SENTENEL"'y'
echo "B ok: $B"
