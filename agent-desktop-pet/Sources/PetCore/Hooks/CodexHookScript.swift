import Foundation

/// Script and curl configuration used by the Codex hook commands.
public enum CodexHookScript {
    /// Reads stdin before sending in the background so Codex never waits on the local receiver.
    public static let script = """
    #!/bin/zsh -f
    # PetX's Codex hook forwards lifecycle events to the local receiver.
    zmodload zsh/datetime 2>/dev/null
    D="${0:A:h}"
    case "${1:-}" in
      codex) ;;
      --agent) [[ "${2:-}" == codex ]] || exit 0 ;;
      *) exit 0 ;;
    esac
    IN=$(cat 2>/dev/null)
    [[ -r "$D/curl.cfg" ]] || exit 0
    print -r -- "$IN" | /usr/bin/curl -s -m 1 -K "$D/curl.cfg" \\
      -H "X-Pet-Agent: codex" \\
      -H "X-Pet-TS: $EPOCHREALTIME" \\
      -H "X-Pet-Term: $TERM_PROGRAM" \\
      -H "X-Pet-TSID: $TERM_SESSION_ID" \\
      -H "X-Pet-ITSID: $ITERM_SESSION_ID" \\
      -H "X-Pet-Tmux: $TMUX_PANE" \\
      -H "X-Pet-Ghostty: $GHOSTTY_SURFACE_ID" \\
      -H "X-Pet-PPID: $PPID" \\
      --data-binary @- >/dev/null 2>&1 &!
    exit 0

    """

    public static func curlConfig(port: UInt16, token: String) -> String {
        """
        url = "http://127.0.0.1:\(port)/event"
        header = "X-Pet-Token: \(token)"
        header = "Content-Type: application/json"
        silent
        max-time = 1

        """
    }

    /// Writes the hook executable (0700) and private curl config (0600).
    public static func write(config: AppConfig, paths: PetPaths) throws {
        try paths.ensureDirectories()
        try SecureFile.write(Data(script.utf8), to: paths.hookScript, mode: 0o700)
        try SecureFile.write(Data(curlConfig(port: config.port, token: config.token).utf8),
                             to: paths.curlConfig, mode: 0o600)
    }
}
