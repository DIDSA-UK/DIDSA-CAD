#!/bin/sh
# Makes the lasting key for the phone app, once, on a computer of your own: docs/app-signing.md. Nothing is sent anywhere.
#   sh tools/make_app_key.sh            in ~/didsa-app-key
#   sh tools/make_app_key.sh FOLDER     in another folder, not inside this repository
set -eu
folder=${1:-"$HOME/didsa-app-key"}
key="$folder/didsa.p12"
if [ -e "$key" ]; then
    echo "There is a key already: $key. It is not touched: an app signed with another one would not install over yours." >&2
    exit 1
fi
umask 077
mkdir -p "$folder"
folder=$(cd "$folder" && pwd)
key="$folder/didsa.p12"
if git -C "$folder" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    echo "$folder is inside a git repository, where a key could be published by mistake. Choose another folder." >&2
    exit 1
fi

make() { # the command before keytool, and where it sees the folder
    where=$1
    shift
    "$@" keytool -genkeypair -keystore "$where/didsa.p12" -storetype PKCS12 -alias didsa -keyalg RSA -keysize 4096 -validity 36500 -dname "CN=DIDSA CAD"
}

echo "Choose a password of at least 6 letters or digits, and write it down. You are asked for it twice, and nothing shows while you type."
if command -v keytool >/dev/null 2>&1; then
    make "$folder" env
elif command -v docker >/dev/null 2>&1; then
    # As you, so that the file is yours. Java comes with the image, and goes with it.
    make /key docker run --rm -it --user "$(id -u):$(id -g)" -v "$folder:/key" eclipse-temurin:21-jdk
else
    echo "This needs Docker or Java." >&2
    exit 1
fi
[ -s "$key" ] || { echo "No key was made." >&2; exit 1; }
base64 < "$key" | tr -d '\n' > "$folder/ANDROID_KEYSTORE_BASE64.txt"
echo
echo "Done. In $folder:"
echo "  didsa.p12                      the key. Keep a copy somewhere safe, with its password."
echo "  ANDROID_KEYSTORE_BASE64.txt    the same as text, for GitHub. Delete it when it is there."
