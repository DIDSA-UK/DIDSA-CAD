# One lasting key for the phone app

Android installs a new app over an old one only when both are signed with the same key. Each build on GitHub runs on a new computer, which makes a key of its own, so Android refuses the update. With one lasting key every new build installs over the last, and nothing on the phone is lost.

**You make the key yourself, once.** Nobody else needs to see it. **Never paste the key, its text or its password into a chat, a file in the repository or an issue:** the repository is public.

## Setting it up, about 15 minutes

**1. Make the key,** on the Raspberry Pi:

```
cd ~/DIDSA-CAD
git pull
sh tools/make_app_key.sh
```

It asks for a password twice. Nothing shows while you type. Write the password down. The key is now in the folder `didsa-app-key` in your home folder.

**2. Keep a copy** of `didsa.p12` somewhere other than the Pi, with its password: a password manager is best. **If you lose it,** the app has to be removed from the phone once more, and all of this done again.

**3. Give it to GitHub.** Show the text, and copy all of it. It is one very long line, and ends just before the Pi's next prompt:

```
cat ~/didsa-app-key/ANDROID_KEYSTORE_BASE64.txt; echo
```

On github.com, in the DIDSA-CAD repository: **Settings**, then **Secrets and variables**, **Actions**, **New repository secret**. Make two:

| Name | Secret |
|---|---|
| `ANDROID_KEYSTORE_BASE64` | the long line |
| `ANDROID_KEYSTORE_PASSWORD` | the password |

GitHub never shows them again, to you either.

**4. Delete the text:** `rm ~/didsa-app-key/ANDROID_KEYSTORE_BASE64.txt`

**5. Build the app:** **Actions**, **Client - build and test**, **Run workflow**, on `main`. The text of the release then says "Signed with the lasting key". If something was not copied whole, the run stops and says which of the two it is.

**6. The first time only,** the old app on the phone still has another key, so Android will probably refuse. Save what is only on the phone and remove the old app, as in step 3 of "For the owner to check" in `docs/slicer-worker-briefs.md`. From then on every build from GitHub installs over the last one.

## Good to know

- Without the two secrets everything works as before.
- Whoever may change this repository's workflows could use the key. If it ever gets out, make a new one, and replace both secrets.
- An app built on a computer of your own has that computer's key, not this one, unless `DIDSA_APP_KEY` (the path of `didsa.p12`) and `ANDROID_KEYSTORE_PASSWORD` are set there.
- This is for DIDSA CAD only. DIDSA VR is built in its own way.

**How it works:** `tools/make_app_key.sh` makes the key, `.github/android_signing.sh` unpacks and checks it, `client/android/app/build.gradle` signs with it. `client-signing.yml` tries all of that with a throwaway key whenever one of them changes.
