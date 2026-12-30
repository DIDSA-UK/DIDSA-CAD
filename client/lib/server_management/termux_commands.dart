/// Builds the exact proot-distro/Termux commands the Server Management
/// screen dispatches to control an on-device standalone backend - see this
/// project's own manual walkthrough of setting one up (Termux +
/// `proot-distro install debian` + `backend/environment.yml`'s conda env,
/// named `didsa`, cloned to `~/DIDSA-CAD`).
///
/// Pure string-building only, no platform-channel/Termux dependency here -
/// [TermuxController] is what actually dispatches these. Kept separate
/// specifically so the command text itself is unit-testable without a
/// device (see client/test/server_management/termux_commands_test.dart).
class TermuxCommands {
  TermuxCommands._();

  static const String distroAlias = 'debian';
  static const String repoDir = '~/DIDSA-CAD';
  static const String backendDir = '$repoDir/backend';
  static const String condaEnv = 'didsa';
  static const String logFile = '~/didsa-backend.log';

  /// The py-slvs the backend needs: 1.0.6 with DIDSA-CAD's patch, installed from the release wheels
  /// `backend/environment.yml`'s pip section lists (`backend/third_party/py-slvs/README.md`). Keep it equal
  /// to `backend/app/py_slvs_check.py`'s `PATCHED_VERSION`.
  static const String patchedPySlvsVersion = '1.0.6+didsa.2';

  /// What the `didsa` env must be able to import for the backend to start: `uvicorn`, `uharfbuzz`
  /// (lays out sketch text; an env made before December 2026 has none), and `GeomFill_Gordon`, which exists only in pythonocc-core 8 (OCCT 8) - `app.document.loft_gordon`
  /// imports it, so an env still on the older 7.9.x pin (built before `backend/environment.yml`
  /// moved to 8.0.1.2) fails `import app.main` at start-up. Checking for the import, not just
  /// `uvicorn`, is what lets a stale env be told apart from a usable one; bump this if the
  /// backend starts needing something newer than that.
  ///
  /// And py-slvs must be [patchedPySlvsVersion]: an env made before environment.yml listed the
  /// release wheels has stock 1.0.6 from PyPI (every sketch freedom request then fails with
  /// AttributeError 'Absorbed'), or none at all. Failing the check is what makes [_envSyncScript] and
  /// setup stage 5 run `micromamba install -f`, whose pip step replaces it (checked with micromamba
  /// 1.5.10 and 2.10.0: the pip section runs even when every conda package is already installed, and
  /// pip swaps stock 1.0.6 for the URL's wheel).
  static const String envImportCheck = 'import uvicorn, uharfbuzz; from OCC.Core.GeomFill import GeomFill_Gordon; '
      // Escaped double quotes, not single ones: this sits inside `python -c "..."`, and the setup
      // stages single-quote whole scripts again (TermuxSetupCommands._nestInDebian).
      r'import importlib.metadata as m; assert m.version(\"py_slvs\") == \"' '$patchedPySlvsVersion' r'\"';

  /// Brings the `didsa` env in line with `backend/environment.yml` when it fails [envImportCheck]
  /// (a no-op, and fast, when it already passes) - a git pull alone never touches conda packages.
  /// Chains with `&&`: succeeds when nothing needed doing or the install succeeded.
  ///
  /// The install's output goes to [logFile], after a line saying an update is running: under proot
  /// it can take minutes, longer than Server Management waits for the server to answer, and that
  /// screen then points the user at [logFile] (the server's own output, once it starts, follows).
  ///
  /// After the install the check runs again: an install that fails (offline, GitHub unreachable) or
  /// leaves the env short (no py-slvs wheel for this machine) stops the chain before the server
  /// starts, with [envSyncFailedMessage] on the dispatch's own output (the screen's "Last Termux
  /// result") as well as in [logFile]. Without the re-check every later pull would re-run the
  /// install and start a server whose sketches fail.
  static const String _envSyncScript =
      '{ if ! micromamba run -n $condaEnv python -c "$envImportCheck" >/dev/null 2>&1; then '
      'echo "Updating the $condaEnv environment from backend/environment.yml (this can take several minutes)..." >> $logFile; '
      '{ micromamba install -n $condaEnv -y -f $backendDir/environment.yml >> $logFile 2>&1 '
      '&& micromamba run -n $condaEnv python -c "$envImportCheck" >/dev/null 2>&1; } '
      '|| { echo "$envSyncFailedMessage The server was not started: see $logFile." | tee -a $logFile; false; }; fi; }';

  /// What a failed env update prints (here and in setup stage 5); no single quote, `$` or backquote.
  static const String envSyncFailedMessage =
      'The didsa environment update failed or left it incomplete (it needs py-slvs $patchedPySlvsVersion, OCCT 8 and uharfbuzz).';

  /// Anchored ("^..."), deliberately not a bare substring - pkill -f
  /// matches a process's *entire* command line, and proot has no real
  /// PID-namespace isolation (it's ptrace-based emulation, not namespaces),
  /// so a search run "inside" the distro can see and signal host-side
  /// ancestor processes too, not just descendants. Every script this class
  /// builds embeds this constant's own eventual "exec python -m uvicorn
  /// ..." invocation as literal text *within* the same larger script
  /// string that is still the currently-running dispatching shell's own
  /// command line while pkill executes - an unanchored pattern therefore
  /// matches that shell (and every proot-distro/proot wrapper layer above
  /// it, which all carry the identical full script text as their own
  /// command line too) and kills the whole dispatch out from under itself.
  /// This was the real, complete explanation for every on-device "server
  /// won't start" failure investigated for this screen - confirmed by
  /// reproducing the exact "proot info: vpid 1: terminated with signal 15"
  /// failure by running this line's own script directly at an interactive
  /// Termux prompt, no RUN_COMMAND/backgrounding/Termux service involved
  /// at all, which self-matching pkill alone fully explains. Two earlier,
  /// plausible-looking fixes - foregrounding uvicorn via exec, then teeing
  /// its output instead of redirecting it away - did not and could not
  /// have fixed this, since neither touched it (kept anyway: both are
  /// still independently correct practice). Anchoring to the real uvicorn
  /// process's own argv0 ("python", from this class's own
  /// "exec python -m uvicorn ...") is the fix - no wrapper layer's command
  /// line starts with that, only a genuinely running uvicorn process's
  /// does.
  static const String processMatch = '^python -m uvicorn app.main:app';

  /// The executable RUN_COMMAND_PATH points at - proot-distro itself, not
  /// bash directly, since every command here needs to run inside the
  /// Debian environment the real backend is installed in.
  static const String executable = '/data/data/com.termux/files/usr/bin/proot-distro';

  /// A conservative allowlist for a git branch name entered by the user -
  /// correct shell-quoting (see [_shellQuote]) already prevents shell
  /// injection on its own, but this is a second, independent guard against
  /// a value that's syntactically safe yet semantically wrong (e.g. a
  /// leading "-" being read as a git flag rather than a branch name).
  /// Deliberately conservative (matches most real branch names, including
  /// this project's own "claude/foo-bar" convention) rather than
  /// attempting to replicate git's full, more permissive ref-name rules.
  static final RegExp _validBranchName = RegExp(r'^[A-Za-z0-9][A-Za-z0-9._/-]*$');

  static bool isValidBranchName(String branch) => _validBranchName.hasMatch(branch);

  /// `git fetch` + `checkout` + a hard reset to the fetched remote tip -
  /// deliberately discards any local drift in the Termux clone rather than
  /// merging/rebasing, since that clone exists purely to run whatever a
  /// branch currently contains, not to carry its own edits.
  static List<String> pullLatest(String branch) => _wrapInDistro(_pullScript(branch));

  /// [apiKey] should be [ApiConfig.apiKey] - the backend refuses to start
  /// without CAD_API_KEY set, and the client can only talk to it if that
  /// key matches what ConnectionScreen already has stored, so the caller
  /// must pass the same value rather than this screen collecting its own.
  ///
  /// [onWifi]: listen on every interface (`0.0.0.0`), so a VR headset on the same Wi-Fi can reach the server at the phone's
  /// address ([ApiConfig.localServerOnWifi]); otherwise only inside the phone (`127.0.0.1`).
  static List<String> startServer(String apiKey, {bool onWifi = false}) => _wrapInDistro(_startScript(apiKey, onWifi));

  static List<String> stopServer() =>
      _wrapInDistro("pkill -f ${_shellQuote(processMatch)} && echo stopped || echo not_running");

  /// Stop then start in one dispatched command (rather than two separate
  /// RUN_COMMAND intents) so there's no window where the app could observe
  /// "not running" between them and no ordering dependency on Android's
  /// own intent delivery timing.
  static List<String> restartServer(String apiKey, {bool onWifi = false}) =>
      _wrapInDistro("pkill -f ${_shellQuote(processMatch)} 2>/dev/null; sleep 1; ${_startScript(apiKey, onWifi)}");

  /// Pull then start in *one* dispatched command, not two separate
  /// RUN_COMMAND intents - RUN_COMMAND_BACKGROUND returns as soon as
  /// Android hands the intent to Termux, not when the command inside it
  /// finishes (see MainActivity.kt's own doc comment), so firing a second
  /// intent right after the first would race the git pull actually
  /// finishing. Chaining both inside one `&&`-joined script guarantees the
  /// pull completes before the start script even begins - the whole point
  /// of this being one shell parse rather than an ordering assumption
  /// about two independent ones.
  static List<String> pullAndStart(String branch, String apiKey, {bool onWifi = false}) =>
      _wrapInDistro('${_pullScript(branch)} && ${_startScript(apiKey, onWifi)}');

  static String _pullScript(String branch) {
    final quotedBranch = _shellQuote(branch);
    return 'cd $repoDir '
        '&& git fetch origin $quotedBranch '
        '&& git checkout $quotedBranch '
        // FETCH_HEAD (not "origin/$branch" interpolated again) - avoids a
        // third, unquoted embedding of the branch name in this script.
        '&& git reset --hard FETCH_HEAD '
        // A pull can bring code that needs newer conda packages than the env was built with
        // (the OCCT 7 -> 8 move did); see [_envSyncScript].
        '&& $_envSyncScript';
  }

  /// The address uvicorn listens on: inside the phone only, or every interface (see [startServer]'s `onWifi`).
  static const String phoneOnlyHost = '127.0.0.1';
  static const String wifiHost = '0.0.0.0';

  static String _startScript(String apiKey, bool onWifi) =>
      'cd $backendDir '
      '&& eval "\$(micromamba shell hook --shell bash)" '
      '&& micromamba activate $condaEnv '
      '&& export CAD_API_KEY=${_shellQuote(apiKey)} '
      // (pkill ... || true): pkill legitimately exits nonzero when nothing
      // was running to kill - expected, not a real failure - but that
      // still has to be normalized to a real success (0) rather than
      // joined with a bare ";", or every step before this one (cd, the
      // conda activation, export) would silently stop gating whether the
      // server actually starts: a bare ";" runs the next command
      // unconditionally, regardless of the exit status of an entire
      // preceding "&&" chain, not just the one command right before it -
      // confirmed by testing the failure path directly during this
      // feature's own development, not just by inspection.
      "&& (pkill -f ${_shellQuote(processMatch)} 2>/dev/null || true) "
      // exec (not backgrounding with "&"/setsid/nohup): makes uvicorn the
      // actual foreground process of the whole dispatched command, so the
      // proot-distro/bash/uvicorn chain stays alive together for as long
      // as the server runs. Output goes to $logFile via a teed process
      // substitution rather than a plain "> $logFile" redirect, so this
      // script's own stdout/stderr fds - the same pipe Termux's background-
      // execution runner reads to capture this dispatch's output - stay
      // connected for uvicorn's entire lifetime instead of being closed out
      // from under it the moment this line runs. Neither of these was
      // actually the fix for the real on-device "server won't start"
      // failures hit during this feature's development - see
      // [processMatch]'s own doc comment for what was - but both remain
      // independently correct practice, so they're kept.
      '&& exec python -m uvicorn app.main:app --host ${onWifi ? wifiHost : phoneOnlyHost} --port 8000 '
      '> >(tee -a $logFile) 2>&1';

  /// RUN_COMMAND_ARGUMENTS is delivered as a real argv array (see
  /// MainActivity.kt's own doc comment), never re-parsed as a shell string
  /// by Android or by proot-distro's own "-- " argument passthrough - so
  /// there is exactly one real shell parse in this whole chain (the final
  /// "bash -lc <script>"), not two. [script] only needs its own
  /// interpolated values ([_shellQuote]) escaped once, for that one parse -
  /// no separate escaping pass over the assembled script itself.
  static List<String> _wrapInDistro(String script) => ['login', distroAlias, '--', 'bash', '-lc', script];

  /// Standard POSIX single-quote escaping: close the quote, insert a
  /// literal quote via an adjacent escaped-quote sequence, reopen the
  /// quote. Verified against bash directly (not just by inspection) during
  /// this feature's own development - a value containing '/"/$ all
  /// round-tripped correctly.
  static String _shellQuote(String value) => "'${value.replaceAll("'", r"'\''")}'";
}
