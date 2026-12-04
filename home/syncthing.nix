{
  lib,
  osConfig,
  username,
  ...
}:

let
  # Derived from the NixOS module so the path cannot drift between the two.
  # home.file keys are relative to $HOME.
  relative =
    name:
    lib.removePrefix "/home/${username}/" osConfig.services.syncthing.settings.folders.${name}.path;
in
{
  # Nothing to exclude yet; the file exists so that Home Manager creates
  # ~/Passwords before Syncthing looks for it on a fresh machine.
  home.file."${relative "passwords"}/.stignore".text = ''
    // KeePassXC databases (*.kdbx) and their key files are synced as-is.
  '';
}
