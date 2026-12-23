#!/bin/sh
# Run by docker-compose.example.yml before the front door starts: a .env that would start the server with the example's key, or
# leave an extra off without a word, stops the start instead.
bad=0

check() { # $1 the switch, $2 its value, $3 the Compose profile it needs
  case "$2" in
    "" | off) return ;;
    on)
      case ",$COMPOSE_PROFILES," in
        *",$3,"* | *",*,"*) return ;;
      esac
      echo "$1=on, but COMPOSE_PROFILES does not name $3. Copy the two lines under 'Leave these two as they are' from .env.example into .env." ;;
    *) echo "$1=$2 does not turn it on: only 'on' does. Write $1=on, or remove the line." ;;
  esac
  bad=1
}

# A .env from before the switches: an extra's own key is there, but nothing turns the extra on any more. Said, not stopped: an update must still
# bring CAD up, and a key left behind when an extra is switched off is no mistake. `DIDSA_...=off` says it is meant, and ends the note.
note() { # $1 the switch, $2 its value, $3 "yes" when the key is set, $4 the key's name, $5 what the extra is
  if [ -z "$2" ] && [ "$3" = "yes" ]; then
    echo "Note: $4 is set, but $1 is not, so $5 will not start. To use it, write $1=on in .env and add COMPOSE_PROFILES (see .env.example); if it is meant to be off, write $1=off."
  fi
}

# The key in .env.example is public: whoever has read the repository has it.
if [ "$CAD_API_KEY" = "pick-a-long-random-key" ]; then
  echo "CAD_API_KEY is still the example's. Set a long random key of your own in .env (the apps need the same one)."
  bad=1
fi

check DIDSA_STORAGE "$DIDSA_STORAGE" storage-on
check DIDSA_SESSIONS "$DIDSA_SESSIONS" sessions-on
check DIDSA_BROWSER "$DIDSA_BROWSER" browser-on
note DIDSA_STORAGE "$DIDSA_STORAGE" "$HAS_PROJECT_STORE_API_KEY" PROJECT_STORE_API_KEY "the project store"
note DIDSA_SESSIONS "$DIDSA_SESSIONS" "$HAS_SESSION_HUB_API_KEY" SESSION_HUB_API_KEY "the session hub"
note DIDSA_BROWSER "$DIDSA_BROWSER" "$HAS_BROWSER_RELAY_API_KEY" BROWSER_RELAY_API_KEY "the browser relay"
exit $bad
