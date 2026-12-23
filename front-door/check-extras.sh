#!/bin/sh
# Run by docker-compose.example.yml once the extras that are on have been started, and before the front door: each must answer its /health, or the whole
# start stops (owner's decision OS-6, docs/one-server-scope.md) and this says which one, and how to see why. Only at the start: one that stops later
# leaves the rest running.
wait="${DIDSA_START_WAIT:-180}" # seconds for all of them: a Raspberry Pi starting everything at once is slow
up="docker compose $([ -n "$COMPOSE_FILE" ] || echo '-f docker-compose.example.yml ')"
until=$(($(date +%s) + wait))
n=0

extra() { # $1 the switch, $2 its value, $3 the service, $4 its port, $5 its key, $6 what it is
  [ "$2" = on ] || return
  while true; do
    said=$(wget -q -Y off -T 5 --header "X-API-Key: $5" -O /dev/null "http://$3:$4/health" 2>&1) && return
    [ "$(date +%s)" -ge "$until" ] && break
    sleep 1
  done
  [ $n = 0 ] && printf '\n=== The start was stopped: something that is switched on did not come up. ===\nThe server may not answer, CAD included, until this is put right.\n'
  n=$((n + 1))
  printf '\n%s. %s (%s=on) did not answer within %s seconds.\n   Last try: %s\n   To see why:         %slogs --tail 30 %s\n   To do without it:   write %s=off in the file .env\n' \
    "$n" "$6" "$1" "$wait" "${said:-no answer}" "$up" "$3" "$1"
}

extra DIDSA_STORAGE "$DIDSA_STORAGE" project-store 8200 "$PROJECT_STORE_API_KEY" "Storage"
extra DIDSA_SESSIONS "$DIDSA_SESSIONS" session-hub 8300 "$SESSION_HUB_API_KEY" "Live sessions"
extra DIDSA_BROWSER "$DIDSA_BROWSER" browser-relay 8100 "$BROWSER_RELAY_API_KEY" "The VR browser"

[ $n = 0 ] && exit 0
printf '\nThen start it again:\n\n   %sup -d --build\n\n' "$up"
exit 1
