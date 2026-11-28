{ config, pkgs, ... }:

let
  name = "dj2";
  dataDir = "/var/lib/minecraft-${name}";
  backupDir = "/data/backups/minecraft";

  # Official Divine Journey 2 server pack. It has to match the client's pack
  # version exactly, so bump this together with the Prism instance.
  # https://www.curseforge.com/minecraft/modpacks/divine-journey-2/files/8203809
  serverPack = pkgs.fetchurl {
    name = "Divine_Journey_2.23.4_Server_Pack.zip";
    url = "https://edge.forgecdn.net/files/8203/809/Divine_Journey_2.23.4_Server_Pack.zip";
    hash = "sha256-aSyCCmNqtZoFC6VgI146+YUvWY0Y9drZMSceTL1ymDE=";
  };

  # Quarry Opt: a server-side Mixin patch for Extra Utilities 2's Quantum
  # Quarry (cached filters, no throwaway item entities, smaller chunk wipe).
  # Not in the pack yet, see
  # https://github.com/Divine-Journey-2/Divine-Journey-2/pull/1368
  # Server-only, so the Prism instance does not get it. Drop this once the pack
  # ships it. The jar was read before use: it touches no network, process or
  # reflection APIs, only Forge's config file.
  quarryOpt = pkgs.fetchurl {
    url = "https://mediafilez.forgecdn.net/files/9006/969/quarryopt-1.0.1.jar";
    hash = "sha256-NU0aS9gwmGinN3NC9QWhMdI1OlVmpW1PnPprSGwCd6M=";
  };

  docker = "${config.virtualisation.docker.package}/bin/docker";
in
{
  # Divine Journey 2 is Minecraft 1.12.2 / Forge, so it needs Java 8 and a
  # fast core for the single-threaded tick, which is what the laptops lacked.
  #
  # Host networking on purpose: Docker's published ports bypass the NixOS
  # firewall, whereas here 25565 is subject to it. Only tailscale0 is a trusted
  # interface (modules/nixos/networking.nix), so the server is reachable over
  # the tailnet and not from the LAN or the internet.
  virtualisation.oci-containers = {
    backend = "docker";
    containers.${name} = {
      image = "itzg/minecraft-server:java8";
      extraOptions = [ "--network=host" ];
      volumes = [
        "${dataDir}:/data"
        "${serverPack}:/modpacks/pack.zip:ro"
        # The image copies everything in /mods into /data/mods on start.
        "${quarryOpt}:/mods/quarryopt-1.0.1.jar:ro"
      ];
      environment = {
        # Accepting Mojang's EULA is the owner's decision; this records it.
        EULA = "TRUE";
        TYPE = "FORGE";
        VERSION = "1.12.2";
        FORGE_VERSION = "14.23.5.2860";
        GENERIC_PACK = "/modpacks/pack.zip";

        # office has 16 GiB and a desktop session that takes about 4.
        MEMORY = "7G";
        USE_AIKAR_FLAGS = "true";

        # The pack ships max-tick-time=-1; the image's default would kill the
        # server on the first long tick.
        MAX_TICK_TIME = "-1";
        VIEW_DISTANCE = "10";
        MOTD = "Divine Journey 2";

        # The world is only reachable over the tailnet, but a whitelist costs
        # nothing and covers a shared tailnet device.
        ENABLE_WHITELIST = "true";
        ENFORCE_WHITELIST = "true";
        WHITELIST = "SaymoonAmogus";
        OPS = "SaymoonAmogus";
      };
    };
  };

  # SSD, not /data: chunk loading is latency-bound and /data is a spinning disk.
  # 1000 is the user the image runs as.
  systemd.tmpfiles.rules = [
    "d ${dataDir} 0755 1000 1000 -"
    "d ${backupDir} 0755 root root -"
  ];

  # Consistent world snapshots: stop autosave, flush, archive, resume. The
  # trap turns autosave back on even if tar fails. Backups go to the HDD.
  systemd.services."minecraft-${name}-backup" = {
    description = "Snapshot the ${name} world";
    path = with pkgs; [
      coreutils
      findutils
      gnugrep
      gnutar
      zstd
    ];
    serviceConfig.Type = "oneshot";
    script = ''
      if ! ${docker} inspect -f '{{.State.Running}}' ${name} 2>/dev/null | grep -q true; then
        echo "${name} is not running, nothing to back up"
        exit 0
      fi
      trap '${docker} exec ${name} rcon-cli save-on' EXIT
      ${docker} exec ${name} rcon-cli save-off
      ${docker} exec ${name} rcon-cli save-all flush
      tar -C ${dataDir} -I zstd -cf ${backupDir}/world-$(date +%F-%H%M).tar.zst world
      find ${backupDir} -name 'world-*.tar.zst' -mtime +3 -delete
    '';
  };
  systemd.timers."minecraft-${name}-backup" = {
    wantedBy = [ "timers.target" ];
    timerConfig = {
      OnCalendar = "*-*-* 00/2:00:00";
      Persistent = true;
    };
  };
}
