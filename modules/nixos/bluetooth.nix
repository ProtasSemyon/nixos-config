{ ... }:

{
  hardware.bluetooth = {
    enable = true;
    powerOnBoot = true;
    settings = {
      General = {
        Experimental = true;
        FastConnectable = true;
        # Xbox Wireless Controllers (BLE firmware) loop connect/disconnect
        # without these: they want a private host address and re-pair with
        # "just works" when the stored bond does not match.
        Privacy = "device";
        JustWorksRepairing = "always";
      };
      Policy = {
        AutoEnable = true;
      };
    };
  };

  services.blueman.enable = true;
}
