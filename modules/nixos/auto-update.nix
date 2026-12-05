{
  config,
  lib,
  pkgs,
  username,
  ...
}:

# Weekly system updates, built once on the cache host and fetched by everyone.
#
#   builder   (the cache host) Once a week: fresh clone of main, `nix flake
#             update`, build the toplevel of every nixosConfiguration. Only if
#             all of them build is the new flake.lock committed and pushed to
#             main. The results stay rooted on the builder, so harmonia
#             (modules/nixos/build-cache.nix) serves them until the next run.
#
#   upgrade   (every machine, the builder included) A few times a day: resolve
#             main on GitHub, evaluate this machine's toplevel from exactly
#             that revision, and install it, but only once the cache host
#             already has it. A machine never builds its own system here; if
#             the cache does not have it yet, it waits for the next tick.
#
# The upgrade also stands down while ~/nixos-config holds uncommitted or
# unpushed work, because installing main would quietly drop it at the next
# boot. `nrs` remains the way to apply local changes.
#
# Assumes the nixosConfigurations attribute names are the hostnames, which is
# what nh relies on too.
let
  cfg = config.autoUpdate;
  cache = config.buildCache;
  inherit (config.networking) hostName;

  httpsUrl = "https://github.com/${cfg.repo}";
  sshUrl = "git@github.com:${cfg.repo}.git";
  localRepo = "/home/${username}/nixos-config";
  stateDir = "/var/lib/nixos-auto-update";
in
{
  options.autoUpdate = {
    repo = lib.mkOption {
      type = lib.types.str;
      default = "ProtasSemyon/nixos-config";
      description = "GitHub owner/name of this flake.";
    };

    operation = lib.mkOption {
      type = lib.types.enum [
        "boot"
        "switch"
      ];
      default = "boot";
      description = ''
        `boot` makes the new system the default for the next boot and leaves
        the running session alone; `switch` activates it immediately.
      '';
    };

    builder = {
      enable = lib.mkEnableOption "the weekly flake update and build of every host on this machine";

      dates = lib.mkOption {
        type = lib.types.str;
        default = "Sun 04:00";
        description = "systemd OnCalendar expression for the weekly build.";
      };
    };
  };

  config = lib.mkMerge [
    # --- every machine: install what the builder published ----------------
    {
      systemd.services.nixos-auto-upgrade = {
        description = "Install the latest system from main, if the build cache has it";
        restartIfChanged = false;
        unitConfig.ConditionACPower = true;
        path = [
          config.nix.package
          pkgs.coreutils
          pkgs.gitMinimal
          pkgs.gnutar
          pkgs.gzip
          pkgs.xz
        ];
        serviceConfig.Type = "oneshot";
        script = ''
          set -euo pipefail

          if [ -d ${localRepo}/.git ]; then
            g() { git -c safe.directory=${localRepo} -C ${localRepo} "$@"; }
            if [ -n "$(g status --porcelain)" ] || [ -n "$(g log --oneline '@{upstream}..HEAD' 2>/dev/null)" ]; then
              echo "${localRepo} has uncommitted or unpushed work; not touching the system."
              exit 0
            fi
          fi

          if ! rev=$(git ls-remote ${httpsUrl} refs/heads/main | cut -f1) || [ -z "$rev" ]; then
            echo "GitHub unreachable; trying again later."
            exit 0
          fi

          out=$(nix eval --raw "github:${cfg.repo}/$rev#nixosConfigurations.${hostName}.config.system.build.toplevel.outPath")

          if [ "$out" = "$(readlink -f /nix/var/nix/profiles/system)" ]; then
            echo "Already on main ($rev)."
            exit 0
          fi

          if ! nix path-info --store "http://${cache.host}:${toString cache.nixPort}" "$out" >/dev/null 2>&1; then
            echo "$out is not in the build cache yet; waiting for the builder."
            exit 0
          fi

          echo "Installing $out (main at $rev), operation ${cfg.operation}."
          nix-store --realise "$out" >/dev/null
          nix-env --profile /nix/var/nix/profiles/system --set "$out"
          "$out/bin/switch-to-configuration" ${cfg.operation}
        '';
      };

      systemd.timers.nixos-auto-upgrade = {
        wantedBy = [ "timers.target" ];
        timerConfig = {
          OnBootSec = "15min";
          OnUnitActiveSec = "6h";
          RandomizedDelaySec = "10min";
        };
      };
    }

    # --- the builder ------------------------------------------------------
    (lib.mkIf cfg.builder.enable {
      # Write access to this one repository and nothing else (a GitHub deploy
      # key), so the push works unattended without the personal keys.
      sops.secrets.nixos-config-deploy-key = { };

      programs.ssh.knownHosts."github.com".publicKey =
        "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl";

      systemd.services.nixos-auto-update = {
        description = "Update flake inputs, build every host, publish the lock";
        restartIfChanged = false;
        path = [
          config.nix.package
          pkgs.coreutils
          pkgs.gitMinimal
          pkgs.jq
          pkgs.openssh
          pkgs.systemd
        ];
        environment.GIT_SSH_COMMAND = "ssh -F none -i ${config.sops.secrets.nixos-config-deploy-key.path} -o IdentitiesOnly=yes -o BatchMode=yes";
        serviceConfig = {
          Type = "oneshot";
          StateDirectory = "nixos-auto-update";
        };
        script = ''
          set -euo pipefail
          repo=${stateDir}/repo
          roots=${stateDir}/roots

          [ -d "$repo/.git" ] || git clone --quiet ${httpsUrl} "$repo"
          cd "$repo"
          git fetch --quiet origin main
          git reset --quiet --hard origin/main

          old=$(git show HEAD:flake.lock)
          nix flake update

          # A failed build stops the script here, before anything is pushed.
          mkdir -p "$roots"
          for host in $(nix eval --json .#nixosConfigurations --apply builtins.attrNames | jq -r '.[]'); do
            echo "Building $host"
            nix build --out-link "$roots/$host" ".#nixosConfigurations.$host.config.system.build.toplevel"
          done

          if git diff --quiet -- flake.lock; then
            echo "flake.lock unchanged."
          else
            changes=$(jq -rn --argjson a "$old" --slurpfile b flake.lock -f ${../../lib/flake-lock-changes.jq})
            git -c user.name="${hostName} auto-update" -c user.email="auto-update@${hostName}" \
              commit --quiet -m "flake: update inputs" -m "$changes" -- flake.lock
            git push --quiet ${sshUrl} HEAD:main
            printf 'Pushed:\n%s\n' "$changes"
          fi

          systemctl start --no-block nixos-auto-upgrade.service
        '';
      };

      systemd.timers.nixos-auto-update = {
        wantedBy = [ "timers.target" ];
        timerConfig = {
          OnCalendar = cfg.builder.dates;
          Persistent = true;
        };
      };
    })
  ];
}
