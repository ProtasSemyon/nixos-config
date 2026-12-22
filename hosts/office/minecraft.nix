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

  # Everything that differs from the official pack -- its version, the
  # Cleanroom release, mods taken out or added -- lives in
  # pkgs/dj2/cleanroom.json, shared with the Prism instances on the laptops
  # (dj2-cleanroom-instance). The dj2-update skill bumps it.
  dj2 = lib.importJSON ../../pkgs/dj2/cleanroom.json;
  serverSide = lib.filter (m: m.side != "client");

  # The official server pack. It has to match the client's pack version.
  serverPack = pkgs.fetchurl {
    name = "Divine_Journey_${dj2.pack.version}_Server_Pack.zip";
    inherit (dj2.pack.server) url hash;
  };

  crVersion = dj2.cleanroom.version;
  cleanroomInstaller = pkgs.fetchurl {
    name = "cleanroom-${crVersion}-installer.jar";
    inherit (dj2.cleanroom.installer) url hash;
  };
  # Only runs the installer on the host; the server itself uses the image's Java.
  jdk = pkgs."jdk${toString dj2.cleanroom.java}_headless";

  removeMods = map (m: m.file) (serverSide dj2.mods.remove);
  addMods = map (m: {
    inherit (m) file;
    src = pkgs.fetchurl {
      name = m.file;
      inherit (m) url hash;
    };
  }) (serverSide dj2.mods.add);
  # Files from pkgs/dj2/config/, copied into config/ by the image on every start.
  configFiles = map (c: c.file) (serverSide (dj2.configs or [ ]));

  docker = "${config.virtualisation.docker.package}/bin/docker";
in
{
  # Divine Journey 2 is Minecraft 1.12.2. It runs on Cleanroom, a Forge 1.12.2
  # fork for modern Java, rather than on Forge and Java 8: on Java 8 a full G1
  # collection is single-threaded and stalled the server for 70-80 s at a time
  # (2026-12-16), and Java 25 also loads the pack noticeably faster.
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
      image = "itzg/minecraft-server:java${toString dj2.cleanroom.java}";
      # docker stop gives 10 s by default, then SIGKILL. A big modded world
      # needs longer to save, and every redeploy of this unit stops the container.
      extraOptions = [
        "--network=host"
        "--stop-timeout=120"
      ];
      volumes = [
        "${dataDir}:/data"
        "${serverPack}:/modpacks/pack.zip:ro"
      ]
      # The image copies everything in /mods into /data/mods on start.
      ++ map (m: "${m.src}:/mods/${m.file}:ro") addMods
      # ...and everything in /config into /data/config.
      ++ map (f: "${../../pkgs/dj2/config + "/${f}"}:/config/${f}:ro") configFiles;
      environment = {
        # Accepting Mojang's EULA is the owner's decision; this records it.
        EULA = "TRUE";
        VERSION = "1.12.2";
        GENERIC_PACK = "/modpacks/pack.zip";
        # Renamed to *.disabled whenever the pack is (re)applied; preStart
        # removes them from an install that already has them.
        GENERIC_PACKS_DISABLE_MODS = lib.concatStringsSep " " removeMods;

        # Cleanroom is installed by preStart, not by the image: the image's
        # TYPE=CLEANROOM starts it with `java -cp`, which ZenUtils cannot cope
        # with (see pkgs/dj2/launcher-jar.py). The launcher jar is the same
        # classpath behind `java -jar`, and these are Cleanroom's own arguments.
        TYPE = "CUSTOM";
        CUSTOM_SERVER = "/data/cleanroom-launcher.jar";
        EXTRA_ARGS = "--tweakClass net.minecraftforge.fml.common.launcher.FMLServerTweaker";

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

        # The live heap stays under 2 GiB after a collection; 8 leaves room for
        # chunk loading. office has 31 GiB, and Canton work takes 10-14 of it.
        MEMORY = "8G";
        # Aikar's flags are Java 8 G1 tuning. Java 25's G1 needs none of it:
        # pauses stayed under 65 ms in testing. Compact headers shrink every
        # object by 4-8 bytes; the GC log is there to check pauses later.
        USE_AIKAR_FLAGS = "false";
        JVM_XX_OPTS = "-XX:+UseCompactObjectHeaders -Xlog:gc*:file=/data/logs/gc.log:time,uptime:filecount=5,filesize=20m";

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
    #
    # Cleanroom: install it when the pinned version changes (into a clean
    # libraries/, as its docs ask), then rebuild the launcher jar from the
    # installer's argument file, reinstalling if a library has gone missing. Mods the pack ships but Cleanroom cannot use
    # are deleted here as well, for installs that predate
    # GENERIC_PACKS_DISABLE_MODS. The installer needs the network only when
    # the version changes.
    preStart = lib.mkAfter ''
      cfg=${dataDir}/config/ftbbackups.cfg
      if [ -f "$cfg" ]; then
        ${pkgs.gnused}/bin/sed -i 's/B:enabled=true/B:enabled=false/' "$cfg"
        chown 1000:1000 "$cfg"
      fi

      cd ${dataDir}
      install_cleanroom() {
        ${jdk}/bin/java -jar ${cleanroomInstaller} server \
          --version ${crVersion} --dir ${dataDir} \
          --java ${jdk}/bin/java --no-provision-java --no-gui -y "$@"
      }
      launcher_jar() {
        ${pkgs.python3}/bin/python3 -I ${../../pkgs/dj2/launcher-jar.py} \
          libraries/com/cleanroommc/cleanroom/${crVersion}/unix_args.txt cleanroom-launcher.jar
      }
      if [ "$(cat .cleanroom-version 2>/dev/null)" != ${crVersion} ]; then
        rm -rf libraries
        install_cleanroom
        echo ${crVersion} > .cleanroom-version
        launcher_jar
      elif ! launcher_jar; then
        # The server pack ships a few of the same libraries (vecmath, lzma).
        # A pack update deletes the old pack's files first, and if the new
        # pack dropped one, Cleanroom is missing it until reinstalled.
        install_cleanroom --force
        launcher_jar
      fi
      rm -f ${lib.concatMapStringsSep " " (f: lib.escapeShellArg "mods/${f}") removeMods}
      chown -R 1000:1000 libraries cleanroom-launcher.jar .cleanroom-version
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
