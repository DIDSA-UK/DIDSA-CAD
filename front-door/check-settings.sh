#!/bin/sh
# Run by docker-compose.example.yml before the front door starts: a switch in .env that would leave an extra off without a word stops the start instead.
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

check DIDSA_STORAGE "$DIDSA_STORAGE" storage-on
check DIDSA_SESSIONS "$DIDSA_SESSIONS" sessions-on
check DIDSA_BROWSER "$DIDSA_BROWSER" browser-on
exit $bad
