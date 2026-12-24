#!/bin/sh
# One lasting key for the phone app, so that a new build installs over an old one (docs/app-signing.md). Never prints the key or its password.
#   android_signing.sh unpack FILE.p12    from ANDROID_KEYSTORE_BASE64 and ANDROID_KEYSTORE_PASSWORD. Without them: says so, and makes nothing.
#   android_signing.sh check APP.apk FILE.p12    fails unless the app is signed with that key. Prints the certificate's fingerprint, which is public.
set -eu

fingerprint_of_key() {
    keytool -exportcert -keystore "$1" -storetype PKCS12 -alias didsa -storepass:env ANDROID_KEYSTORE_PASSWORD 2>/dev/null | sha256sum | cut -d' ' -f1
}

case "$1" in
unpack)
    if [ -z "${ANDROID_KEYSTORE_BASE64:-}" ] && [ -z "${ANDROID_KEYSTORE_PASSWORD:-}" ]; then
        echo "No lasting key is set up, so this build gets one of its own (docs/app-signing.md)."
        exit 0
    fi
    if [ -z "${ANDROID_KEYSTORE_BASE64:-}" ] || [ -z "${ANDROID_KEYSTORE_PASSWORD:-}" ]; then
        echo "Only one of the secrets ANDROID_KEYSTORE_BASE64 and ANDROID_KEYSTORE_PASSWORD is there. Both are needed." >&2
        exit 1
    fi
    umask 077
    if ! printf '%s' "$ANDROID_KEYSTORE_BASE64" | tr -d '[:space:]' | base64 -d > "$2" 2>/dev/null; then
        rm -f "$2"
        echo "ANDROID_KEYSTORE_BASE64 is not complete: copy the whole text again." >&2
        exit 1
    fi
    if ! keytool -list -keystore "$2" -storetype PKCS12 -alias didsa -storepass:env ANDROID_KEYSTORE_PASSWORD >/dev/null 2>&1; then
        rm -f "$2"
        echo "The key cannot be opened: ANDROID_KEYSTORE_PASSWORD is not its password, or ANDROID_KEYSTORE_BASE64 is not the text of tools/make_app_key.sh." >&2
        exit 1
    fi
    echo "The lasting key is there."
    ;;
check)
    apksigner=$(ls "$ANDROID_HOME"/build-tools/*/apksigner | sort -V | tail -1)
    # More than one certificate, or none, is not what we want either.
    in_app=$("$apksigner" verify --print-certs "$2" | sed -n 's/.*certificate SHA-256 digest: *//p' | sort -u)
    wanted=$(fingerprint_of_key "$3")
    if [ -z "$in_app" ] || [ "$in_app" != "$wanted" ]; then
        echo "The app is not signed with the lasting key." >&2
        exit 1
    fi
    echo "$in_app"
    ;;
*)
    exit 2
    ;;
esac
