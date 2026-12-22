---
name: dj2-update
description: Check for a new Divine Journey 2 modpack, Cleanroom, ZenUtils or CraftTweaker release and move the office server and the laptops' Prism instances to it, keeping the Cleanroom setup working. Use when asked whether DJ2/Cleanroom has updates, to update the modpack or the Minecraft server, to "обнови DJ2 / сборку / майн", or when a pack update broke the Cleanroom instance or server.
---

# Divine Journey 2 on Cleanroom: check and update

Divine Journey 2 (DJ2) is a Forge 1.12.2 pack. Here it runs on Cleanroom (a
Forge 1.12.2 fork for Java 25), on the office server and in Prism on the
laptops. Everything that differs from the official pack is in **one file,
`pkgs/dj2/cleanroom.json`**. An update edits that file:

- `pack`: DJ2 version and the server pack URL and hash.
- `cleanroom`: loader version, the Java it needs, installer URL and hash.
- `mods.remove`: pack jars Cleanroom cannot use, by exact file name.
- `mods.add`: jars to add or use in place of the removed ones, with a `why`.
- `configs`: our own files under `pkgs/dj2/config/`, copied into the
  instance's `config/` (for example a Modular Machinery recipe), with a `why`.
- `side` on each entry: `both`, `server` or `client`.

Who reads it:

| Consumer | What it does |
|---|---|
| `hosts/office/minecraft.nix` | itzg container `dj2` (image `java<cleanroom.java>`, `TYPE=CUSTOM`). Its preStart installs Cleanroom when `.cleanroom-version` differs and builds `cleanroom-launcher.jar` with `pkgs/dj2/launcher-jar.py`. It deletes the `remove` jars, and `GENERIC_PACKS_DISABLE_MODS` disables them when the pack is reapplied. `add` jars are mounted into `/mods`. |
| `home/minecraft.nix` → `pkgs/dj2/instance.nix` | The `dj2-cleanroom-instance` command. It mirrors the Prism CurseForge (Forge) instance into "Divine Journey 2 (cleanroom)", runs the Cleanroom installer in `mmc` mode and applies the mod list. Java is `~/.local/share/dj2/jdk`, a link Home Manager keeps current. |

The launcher jar exists because Cleanroom's own `java -cp` start breaks
ZenUtils on a dedicated server (friendlyhj/ZenUtils#153). The jar carries the
same classpath in its manifest, and the server starts with `java -jar`. Drop it
once ZenUtils handles `-cp`: then use `TYPE=CLEANROOM` with `CLEANROOM_LOADER_VERSION`.

## 1. Check what is new

```sh
jq '{pack: .pack.version, cleanroom: .cleanroom.version, java: .cleanroom.java}' pkgs/dj2/cleanroom.json
gh api repos/Divine-Journey-2/Divine-Journey-2/releases --jq '.[0:3][] | "\(.tag_name) \(.published_at[:10])"'
gh api repos/CleanroomMC/Cleanroom/releases --jq '.[0:3][] | "\(.tag_name) \(.published_at[:10])"'
# ZenUtils (CurseForge 401178), CraftTweaker (239197); cfwidget works without an API key.
for id in 401178 239197; do curl -s "https://api.cfwidget.com/$id" | jq -r '[.files[] | select(.versions | index("1.12.2"))] | sort_by(.uploaded_at) | reverse | .[0:2][] | "\(.id) \(.name) \(.uploaded_at[:10])"'; done
```

Report what changed, and the release notes for DJ2 and Cleanroom. A Cleanroom
release can raise the Java version: `run.sh` from its installer checks it.

Nothing new: say so and stop.

## 2. Update `pkgs/dj2/cleanroom.json`

Hashes: `nix store prefetch-file --json <url> | jq -r .hash`. For a URL
whose file name has a space, download the file and run
`nix hash file --sri --type sha256 <file>`. CurseForge download URLs:
`https://mediafilez.forgecdn.net/files/<first 4 digits of file id>/<rest, leading zeros dropped>/<file name>`.

**New pack version.** Download both server packs and compare their mod lists:

```sh
unzip -Z1 old.zip | grep '^mods/' | sort > old.txt
unzip -Z1 new.zip | grep '^mods/' | sort > new.txt
diff old.txt new.txt
```

Then check every entry:

- `remove`: if the new pack still has the exact file, nothing to do. If it
  renamed or upgraded it (`zenutils-1.27.2.jar` → `zenutils-1.30.0.jar`),
  ask whether the reason in `why` still holds for the new version:
  - The pack now ships a version at least as new as our `add` replacement
    (and ZenUtils ≥ 1.29.1 works on Cleanroom): delete both the `remove`
    entry and its `add` entry.
  - Otherwise: put the new file name into `remove`.
  - FermiumBooter and SerializationIsBad stay removed whatever their version.
- `add`: if the pack now ships the mod itself (for example Quarry Opt, once
  DJ2 PR #1368 is merged), delete the `add` entry.
- `configs`: re-check each `why` against the new pack. The empty-jar recipe
  (jar in, jar out: moves it to the output bus) for `lightningcraft_infusion_multiblock` is needed only as long as a recipe
  of that machine consumes an item whose container is `bewitchment:empty_jar`
  (Bewitchment's `ItemFume`, here `bewitchment:stone_ichor` in the `ichor` recipe of
  `scripts/ModSpecific/LightningCraft.zs`). If the machine was renamed, the
  recipe silently stops matching: grep the new
  `config/modularmachinery/machinery/` for it.
- CraftTweaker: the pack's CraftTweaker must be at least the version our
  ZenUtils requires, or keep the replacement.
- Update `pack.version`, `pack.server.url` (GitHub release asset
  `Divine_Journey_<v>_Server_Pack.zip`) and `pack.server.hash`.

**New Cleanroom version.** Update `cleanroom.version`, the installer URL
(`cleanroom-<v>-installer.jar` from the GitHub release) and its hash. Set
`cleanroom.java` to the major version the release requires; an image tag
`itzg/minecraft-server:java<N>` must exist for it. Compare the
`unix_args.txt` of the new install with the shape that `launcher-jar.py`
checks, see step 3.

Then: `git add -A pkgs/dj2 && nix fmt . && nix flake check` and the
`drvPath` evals from CLAUDE.md for all three hosts.

## 3. Test on office before deploying

Never test on the production directory. Copy it and run a second container on
port 25567, **with the production server stopped**. Two servers at once take
14+ GB, office starts swapping, and every measurement is worthless
(2026-12-22). office's login shell is fish, so send scripts with
`ssh office bash -s <<'EOF' ... EOF`.

```sh
docker ps | grep dj2                    # production must not be running; ask before stopping it
T=~/dj2-cleanroom-test; rm -rf $T; mkdir -p $T/logs
rsync -a --exclude libraries --exclude logs --exclude crash-reports --exclude 'world.*' \
  --exclude 'hs_err*' --exclude dumps --exclude .tmp --exclude '.rcon-cli.*' /var/lib/minecraft-dj2/ $T/
sed -i 's/^server-ip=.*/server-ip=/' $T/server.properties     # production listens on loopback only
```

Build the store paths from the new commit on office (`nix build` of the
`docker-dj2` preStart's inputs), or replay the steps by hand:

1. Run the installer: `java -jar <installer> server --version <v> --dir $T --java <jdk> --no-provision-java --no-gui -y`.
2. `python3 -I pkgs/dj2/launcher-jar.py libraries/com/cleanroommc/cleanroom/<v>/unix_args.txt cleanroom-launcher.jar` (from `$T`).
3. For a new pack: unpack the new server pack over `$T`.
4. Delete the `remove` files from `$T/mods` and copy the `add` files (side ≠ client) into it.

```sh
docker rm -f dj2-cr 2>/dev/null
docker run -d --name dj2-cr --network=host --stop-timeout=120 -v $T:/data \
  -e EULA=TRUE -e TYPE=CUSTOM -e CUSTOM_SERVER=/data/cleanroom-launcher.jar -e VERSION=1.12.2 \
  -e EXTRA_ARGS="--tweakClass net.minecraftforge.fml.common.launcher.FMLServerTweaker" \
  -e SERVER_PORT=25567 -e RCON_PORT=25576 -e CREATE_CONSOLE_IN_PIPE=true \
  -e MEMORY=8G -e USE_AIKAR_FLAGS=false -e JVM_XX_OPTS="-XX:+UseCompactObjectHeaders -Xlog:gc*:file=/data/logs/gc.log:time,uptime:filecount=5,filesize=20m" \
  -e MAX_TICK_TIME=-1 -e ENABLE_WHITELIST=true -e ENFORCE_WHITELIST=true -e WHITELIST=SaymoonAmogus -e OPS=SaymoonAmogus \
  itzg/minecraft-server:java25
```

Drive the loop yourself: crash, read the report, fix, restart, until it boots
or something needs the user's decision. Do not wait to be asked for the status.

- Booted: `grep "Done (" $T/logs/latest.log`. Read `latest.log`, not
  `docker logs --since`: the latter also catches older runs.
- A container still `running` after a crash report has hung. `docker kill` it;
  `docker start` does nothing on a running container.
- Crash: the newest file in `$T/crash-reports/`; the first `Caused by` names
  the mod.
- After boot:
  - `grep -c ERROR $T/crafttweaker.log` and `grep -ciE 'error|exception' $T/logs/groovy_server.log` must both be 0.
  - Compare normalized `/ERROR]` lines with production's last log. Known and harmless: `Unknown recipe` in recipe advancements of recipes the DJ2 scripts remove (aether_legacy, integrateddynamics); `UUID ... approach from Java N`; AstralSorcery Patreon thread.
- Console commands: `docker exec -u 1000 dj2-cr mc-send-to-console spark tps`, output in `latest.log`.
  `rcon-cli` fails in a copied directory (password mismatch); do not debug it.
- To check the client too, build the instance (step 5) and have the user
  join `office.<tailnet>:25567`. **Mention the port**: without it the client
  wakes production on 25565.

Afterwards: `docker stop -t 120 dj2-cr` (it holds 8 GB doing nothing), and
`docker rm dj2-cr` when the test is done.

## 4. Deploy the server

Commit `pkgs/dj2/cleanroom.json` and whatever else changed, and push over SSH
(see CLAUDE.md, "Pushing"). Ask the user to run on office:

```sh
cd ~/nixos-config && git pull && nrs
```

sudo on office needs a password you do not have. The next connection to
25565 starts the server: preStart installs Cleanroom if its version changed,
the image reapplies the pack if the zip changed, and the boot takes about 2 min.
Check `journalctl -u docker-dj2 -n 50` and `/var/lib/minecraft-dj2/logs/latest.log`
as in step 3.

A new pack must also be updated on every client at the same time: a client on
the old version gets kicked with a mod mismatch.

## 5. Update the clients

On each laptop, after the user has run `nrs` (or `nrsu`) with the new commit:

1. In Prism, update the CurseForge instance ("Divine Journey 2", "Divine
   Journey 2 (saymoon)", "Divine Journey 2 (server)", depending on the
   machine) to the new version: Edit → Modpack → Change version. This is the
   user's step in the GUI. `flame/manifest.json` must then show the version
   from `cleanroom.json`.
2. `dj2-cleanroom-instance "<that instance>"`. It creates or refreshes "Divine
   Journey 2 (cleanroom)", keeping its saves, options, servers.dat and
   JourneyMap data. It refuses to run while the game is open or the source is on a
   different pack version.
3. First launch takes ~4 min (255 s on fx505dd). A white Mojang screen that
   "hangs" at 7/7 is usually network: take a thread dump
   (`<jdk>/bin/jcmd <pid> Thread.print`, see the "Client thread"). HammerLib's
   splash download hung there with no timeout until the instance got
   `-Dsun.net.client.defaultConnectTimeout`. Screenshot on Hyprland:
   `nix shell nixpkgs#grim -c grim -s 0.5 /tmp/shot.png` with
   `WAYLAND_DISPLAY` from `/run/user/1000`.

## History

- 2026-12-22: moved to Cleanroom 0.7.21-alpha on Java 25 at pack 2.23.4.
  Production world before the move: `/var/lib/minecraft-dj2/world.forge-2026-12-22`.
  Delete it once the Cleanroom world has proved itself.
