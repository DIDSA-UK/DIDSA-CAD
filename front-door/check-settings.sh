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

# The key in .env.example is public: whoever has read the repository has it.
if [ "$CAD_API_KEY" = "pick-a-long-random-key" ]; then
  echo "CAD_API_KEY is still the example's. Set a long random key of your own in .env (the apps need the same one)."
  bad=1
fi

check DIDSA_STORAGE "$DIDSA_STORAGE" storage-on
check DIDSA_SESSIONS "$DIDSA_SESSIONS" sessions-on
check DIDSA_BROWSER "$DIDSA_BROWSER" browser-on
exit $bad
