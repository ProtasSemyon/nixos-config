{ lib, pkgs, ... }:

# Divine Journey 2 on Cleanroom, client side. dj2-cleanroom-instance turns the
# Prism instance from CurseForge into a Cleanroom one, following
# pkgs/dj2/cleanroom.json like the office server does.
let
  dj2 = lib.importJSON ../pkgs/dj2/cleanroom.json;
  jdk = pkgs."jdk${toString dj2.cleanroom.java}";
  # The instance points here rather than into the store: this link follows
  # every switch, a store path would be collected after the next update.
  javaLink = ".local/share/dj2/jdk";
in
{
  home.file.${javaLink}.source = jdk;

  home.packages = [
    (pkgs.callPackage ../pkgs/dj2/instance.nix {
      inherit jdk;
      javaPath = "$HOME/${javaLink}/bin/java";
    })
  ];
}
