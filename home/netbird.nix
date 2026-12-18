{
  config,
  osConfig,
  pkgs,
  ...
}:

# The management server expires SSO peers after 24 hours, and an expired peer
# drops the tunnel until someone logs in again. The expiry itself is server
# policy and cannot be lifted from here; this renews it unattended, so that it
# also works on a machine nobody is sitting at (office over SSH, a weekend).
#
# The login is PKCE with a callback on localhost:53000, so whatever browser
# completes it has to run on the same machine as the daemon. Each machine
# therefore keeps a dedicated Firefox profile holding nothing but a signed-in
# work Google account, and opens the login in it headless:
#
#   1. `netbird login --extend --no-browser` (or `up` once the session has
#      lapsed) prints the IdP URL. That is NetBird's embedded Dex, whose first
#      page is a connector picker. The picker's Google link is read from the
#      page and opened directly, so nothing needs clicking.
#   2. Dex sends the browser to Google without `prompt`, and with a live
#      session and prior consent Google redirects straight back. No automation
#      driver is attached, so Google sees an ordinary Firefox.
#
# When the Google session in that profile has expired (about monthly, by
# Workspace policy), the silent attempt times out. Close to expiry the same URL
# is then opened in the normal browser if there is a graphical session, and
# logged to the journal either way. To renew the profile's Google login:
#
#   netbird-sso-seed                          # on a desktop
#   waypipe ssh office netbird-sso-seed       # or ssh -X; or rsync a seeded
#                                             # profile from another machine
#
# Last resort on a headless machine with a lapsed session:
# `ssh -L 53000:localhost:53000 office`, run `netbird up --no-browser` there
# and open its URL locally: the callback travels back through the tunnel.
let
  netbird = "${osConfig.services.netbird.clients.default.wrapper}/bin/netbird";
  firefox = "${osConfig.programs.firefox.finalPackage}/bin/firefox";
  profile = "${config.xdg.dataHome}/netbird-sso/profile";

  # Silent attempts start this many seconds before expiry, every timer tick.
  window = 2 * 3600;
  # Inside this many seconds the interactive fallback is used as well.
  urgent = 3600;
  # How long the headless browser gets before the attempt counts as failed.
  silentTimeout = 90;

  seed = pkgs.writeShellApplication {
    name = "netbird-sso-seed";
    text = ''
      mkdir -p ${profile}
      echo "Sign in to the work Google account, then close the window." >&2
      exec ${firefox} --no-remote --profile ${profile} https://accounts.google.com/
    '';
  };

  renew = pkgs.writeShellApplication {
    name = "netbird-renew";
    runtimeInputs = [
      pkgs.jq
      pkgs.curl
      pkgs.gnugrep
      pkgs.coreutils
      pkgs.libnotify
      pkgs.xdg-utils
    ];
    text = ''
      status=$(${netbird} status --json) || exit 0
      daemon=$(jq -r .daemonStatus <<<"$status")
      expires=$(jq -r '.sessionExpiresAt // empty' <<<"$status")

      notify() {
        notify-send -a NetBird -i network-vpn "$1" "$2" 2>/dev/null || true
      }

      interactive=0
      case "$daemon" in
        Connected)
          # Peers added with a setup key, or with expiry disabled, carry no date.
          [ -n "$expires" ] || exit 0
          left=$(( $(date -d "$expires" +%s) - $(date +%s) ))
          [ "$left" -lt ${toString window} ] || exit 0
          [ "$left" -lt ${toString urgent} ] && interactive=1
          # Refreshes the session without tearing the tunnel down; needs a
          # live connection, hence only before expiry.
          cmd=(login --extend)
          ;;
        SessionExpired | NeedsLogin)
          interactive=1
          cmd=(up)
          ;;
        # Idle is a deliberate `netbird down`; leave it alone, along with the
        # transient states.
        *) exit 0 ;;
      esac

      log=$(mktemp)
      ff=
      # shellcheck disable=SC2329 # invoked by the trap
      cleanup() {
        [ -n "$ff" ] && kill "$ff" 2>/dev/null || true
        rm -f "$log"
      }
      trap cleanup EXIT

      ${netbird} "''${cmd[@]}" --no-browser >"$log" 2>&1 &
      nb=$!

      finish() {
        rc=0
        wait "$nb" || rc=$?
        cat "$log"
        exit "$rc"
      }

      # Wait until the netbird CLI either prints the login URL or exits.
      url=
      for _ in $(seq 30); do
        url=$(grep -oE 'https://[^[:space:]]+/oauth2/auth\?[^[:space:]]+' "$log" | head -n1) || true
        [ -n "$url" ] && break
        kill -0 "$nb" 2>/dev/null || break
        sleep 1
      done
      # No URL: it finished without SSO, or failed. Either way, report.
      [ -n "$url" ] || finish

      # Skip Dex's connector picker. The link is taken from the page rather
      # than spelled out, so a renamed connector needs no change here.
      conn=$(curl -fsS --max-time 20 "$url" | grep -oE '/oauth2/auth/google-[^?"]+' | head -n1) || true
      if [ -n "$conn" ]; then
        direct="''${url%%/oauth2/auth\?*}$conn?''${url#*\?}"
      else
        direct=$url
      fi

      if [ -f ${profile}/cookies.sqlite ]; then
        ${firefox} --headless --no-remote --profile ${profile} "$direct" >/dev/null 2>&1 &
        ff=$!
        for _ in $(seq ${toString silentTimeout}); do
          kill -0 "$nb" 2>/dev/null || break
          sleep 1
        done
        kill "$ff" 2>/dev/null || true
        ff=
        kill -0 "$nb" 2>/dev/null || finish
        echo "Silent login did not complete; the Google session in ${profile} may have expired (netbird-sso-seed)."
      else
        echo "No seeded profile at ${profile}; run netbird-sso-seed."
      fi

      if [ "$interactive" = 0 ]; then
        # Still time left: try silently again on the next tick.
        kill "$nb" 2>/dev/null || true
        exit 1
      fi

      echo "Log in at: $direct"
      if [ -n "''${WAYLAND_DISPLAY:-}" ]; then
        notify "NetBird session needs a login" \
          "Automatic renewal failed. Log in in the browser tab; run netbird-sso-seed to fix it for next time."
        xdg-open "$direct" >/dev/null 2>&1 || true
      else
        notify "NetBird session needs a login" "See journalctl --user -u netbird-renew."
      fi
      finish
    '';
  };
in
{
  home.packages = [ seed ];

  systemd.user.services.netbird-renew = {
    Unit.Description = "Extend the NetBird SSO session before it expires";
    Service = {
      Type = "oneshot";
      ExecStart = "${renew}/bin/netbird-renew";
      # The CLI waits for the browser login; give up on an ignored tab so the
      # next tick can reopen it.
      TimeoutStartSec = "10min";
    };
  };

  systemd.user.timers.netbird-renew = {
    Unit.Description = "Check the NetBird session expiry";
    Timer = {
      # Wall-clock, so a run missed during suspend fires right after resume.
      OnCalendar = "*:0/15";
      Persistent = true;
    };
    # default.target rather than graphical-session.target: with linger
    # (modules/nixos/networking.nix) it runs from boot, without anyone logged
    # in.
    Install.WantedBy = [ "default.target" ];
  };
}
