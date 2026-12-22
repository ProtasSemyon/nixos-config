{
  config,
  lib,
  pkgs,
  ...
}:

let
  name = "dj2";
  # Where players connect, and where the server itself listens (loopback only).
  publicPort = 25565;
  serverPort = 25566;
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
  # The server only runs while someone plays. Systemd owns port 25565 (the
  # socket below); the first connection starts the container, and the image's
  # autostop stops it again after the last player has been gone for a while.
  # Host networking on purpose: Docker's published ports bypass the NixOS
  # firewall, whereas here 25565 is subject to it. Only tailscale0 is a trusted
  # interface (modules/nixos/networking.nix), so the server is reachable over
  # the tailnet and not from the LAN or the internet.
  virtualisation.oci-containers = {
    backend = "docker";
    containers.${name} = {
      # Not wanted by multi-user.target: the socket starts it on demand.
      autoStart = false;
      image = "itzg/minecraft-server:java8";
      # docker stop gives 10 s by default, then SIGKILL. A big modded world
      # needs longer to save, and every redeploy of this unit stops the container.
      extraOptions = [
        "--network=host"
        "--stop-timeout=120"
      ];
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

        # Lets `docker exec dj2 mc-send-to-console <cmd>` reach the console
        # before RCON is up, which is the only way to answer Forge's
        # "/fml confirm" prompt at start. Deliberately not -Dfml.queryResult:
        # that would confirm every future registry loss unseen.
        CREATE_CONSOLE_IN_PIPE = "true";

        # Loopback only, behind the socket proxy below, so nothing reaches the
        # server without going through the wake-up path.
        SERVER_PORT = toString serverPort;
        SERVER_IP = "127.0.0.1";

        # Stop (saving the world first) once nobody has been online for 10
        # minutes, or 20 if nobody ever joins after a start (booting takes
        # about 4, and the waking client has to retry).
        ENABLE_AUTOSTOP = "TRUE";
        AUTOSTOP_TIMEOUT_EST = "600";
        AUTOSTOP_TIMEOUT_INIT = "1200";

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

  # A clean exit after autostop must stay stopped, not be restarted. The stop
  # timeout has to outlast docker's --stop-timeout above.
  systemd.services."docker-${name}" = {
    serviceConfig = {
      Restart = lib.mkForce "no";
      TimeoutStopSec = lib.mkForce 150;
    };

    # The pack's FTB Backups duplicates minecraft-dj2-backup below, only worse:
    # a 2 GB zip every 30 minutes on the SSD, ~1.5 min of extra lag each time.
    # Forced off on every start, so a pack update that rewrites the config
    # cannot re-enable it.
    preStart = lib.mkAfter ''
      cfg=${dataDir}/config/ftbbackups.cfg
      if [ -f "$cfg" ]; then
        ${pkgs.gnused}/bin/sed -i 's/B:enabled=true/B:enabled=false/' "$cfg"
        chown 1000:1000 "$cfg"
      fi
    '';
  };

  # Wake-up path: a connection to 25565 starts minecraft-dj2.service, which
  # requires the container and forwards to it. While the server boots (a few
  # minutes) the forward is refused and the client has to retry. A server-list
  # ping wakes it too, which is a feature: refresh the list, wait, join.
  # The proxy must die with the container, and BindsTo= is what does that:
  # Requires= only propagates an explicit stop, not the container exiting on its
  # own after autostop. With Requires= the proxy outlived the container, so the
  # socket never activated it again and every connection got "failed to
  # connect" until someone restarted it by hand. Once the proxy is gone the
  # socket stays and wakes everything on the next connection.
  systemd.sockets."minecraft-${name}" = {
    wantedBy = [ "sockets.target" ];
    listenStreams = [ (toString publicPort) ];
  };
  systemd.services."minecraft-${name}" = {
    description = "Wake and proxy the ${name} server";
    bindsTo = [ "docker-${name}.service" ];
    after = [ "docker-${name}.service" ];
    serviceConfig.ExecStart = "${config.systemd.package}/lib/systemd/systemd-socket-proxyd 127.0.0.1:${toString serverPort}";
  };

  # SSD, not /data: chunk loading is latency-bound and /data is a spinning disk.
  # 1000 is the user the image runs as.
  systemd.tmpfiles.rules = [
    "d ${dataDir} 0755 1000 1000 -"
    "d ${backupDir} 0755 root root -"
  ];

  # World snapshots: stop autosave, let pending writes land, archive, resume.
  # The trap turns autosave back on even if tar fails. Backups go to the HDD.
  # No save-all: in 1.12 RCON commands run on the RCON thread, and save-all
  # queues chunk unloads into the set ChunkProviderServer.tick is iterating on
  # the server thread. ConcurrentModificationException, server down (crashes
  # 2026-12-16 and 2026-12-19, both at the 20:00 backup). save-off only sets a
  # flag, so the snapshot is the last autosave, under a minute old, which is
  # fine. The sleep lets the async chunk writer drain before tar reads.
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
      sleep 10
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
