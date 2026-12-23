#!/bin/sh
# Run by docker-compose.example.yml before anything else starts. Any mistake in .env stops the whole start (owner's decision OS-6, docs/one-server-scope.md):
# this lists every one at once, with the line as it is and the line to write. A key is never printed.
LC_ALL=C
n=0

wrong() { # $1 the line as it is, $2 what is wrong with it, $3 what to write instead
  [ $n = 0 ] && printf '\n=== The start was stopped. Put this right in the file .env: ===\n'
  n=$((n + 1))
  printf '\n%s. Now:    %s\n   Why:    %s\n   Write:  %s\n' "$n" "$1" "$2" "$3"
}

line() { # $1 the name, $2 its value: the line as .env has it
  if [ -n "$2" ]; then echo "$1=$2"; else echo "(no $1 line, or an empty one)"; fi
}

key() { # $1 the name, $2 its value (never printed)
  case "$2" in
    " "* | *" " | "	"* | *"	") wrong "$1=..." "The key has a space at its start or end." "$1= and the key, with no spaces or quotes round it" ;;
    \"* | *\" | \'* | *\') wrong "$1=..." "The key has a quote mark at its start or end." "$1= and the key, with no spaces or quotes round it" ;;
    *[!\ -~]*) wrong "$1=..." "The key has a character the apps cannot send (an accent, a curly quote)." "$1= and a key of plain letters and digits" ;;
  esac
}

missing=""
switch() { # $1 the switch, $2 its value, $3 the Compose profile it needs, $4 "yes" when the extra has a key of its own, $5 that key's name, $6 what the extra is
  case "$2" in
    off) ;;
    on)
      case ",$COMPOSE_PROFILES," in
        *",$3,"* | *",*,"*) ;;
        *) missing="$missing $3" ;;
      esac ;;
    "")
      # A .env from before the switches, when every extra with a key was started: it would now be left out without a word.
      [ "$4" = yes ] && wrong "$(line "$1" "$2")" "$5 is there, but nothing says whether to start $6." "$1=on   (or $1=off to do without $6)" ;;
    *) wrong "$1=$2" "Only on or off, in small letters, works for $6." "$1=on   (or $1=off to do without $6)" ;;
  esac
}

if [ "$CAD_API_KEY" = "pick-a-long-random-key" ]; then # public: whoever has read the repository has it
  wrong "CAD_API_KEY=pick-a-long-random-key" "This is still the example's key, which anyone can read." "CAD_API_KEY= and a long random key of your own (the apps need the same one)"
else
  key CAD_API_KEY "$CAD_API_KEY"
fi
key PROJECT_STORE_API_KEY "$PROJECT_STORE_API_KEY"
key SESSION_HUB_API_KEY "$SESSION_HUB_API_KEY"
key BROWSER_RELAY_API_KEY "$BROWSER_RELAY_API_KEY"
switch DIDSA_STORAGE "$DIDSA_STORAGE" storage-on "${PROJECT_STORE_API_KEY:+yes}" PROJECT_STORE_API_KEY "storage"
switch DIDSA_SESSIONS "$DIDSA_SESSIONS" sessions-on "${SESSION_HUB_API_KEY:+yes}" SESSION_HUB_API_KEY "live sessions"
switch DIDSA_BROWSER "$DIDSA_BROWSER" browser-on "${BROWSER_RELAY_API_KEY:+yes}" BROWSER_RELAY_API_KEY "the VR browser"
[ -n "$missing" ] && wrong "$(line COMPOSE_PROFILES "$COMPOSE_PROFILES")" "Without$missing in it, what you switched on does not start." "COMPOSE_PROFILES=storage-on,sessions-on,browser-on"

[ $n = 0 ] && exit 0
printf '\nThen start it again:\n\n   docker compose %sup -d --build\n\n' "$([ -n "$COMPOSE_FILE" ] || echo '-f docker-compose.example.yml ')"
exit 1
