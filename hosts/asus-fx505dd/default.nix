{
  config,
  lib,
  inputs,
  self,
  username,
  ...
}:

{
  imports = [
    ./hardware-configuration.nix
    ../../modules/nixos
    ../../modules/nixos/amd.nix
  ];

  networking.hostName = "fx505dd";
  time.timeZone = "Europe/Minsk";

  # ---------------------------------------------------------------------------
  # Storage
  # ---------------------------------------------------------------------------
  # Root lives in the unallocated half of the 1 TB SSD; the Windows data
  # partition takes the other half and is left alone.
  fileSystems."/".options = [
    "noatime"
    "ssd"
    "space_cache=v2"
    "discard=async"
    "compress=zstd"
  ];

  services.btrfs.autoScrub = {
    enable = true;
    interval = "monthly";
    fileSystems = [ "/" ];
  };

  # Size to taste once the installed RAM is known — this chassis shipped with
  # 8 and 16 GiB configurations.
  swapDevices = [
    {
      device = "/var/lib/swapfile";
      size = 8 * 1024;
    }
  ];

  nix.settings.max-jobs = 4;

  # ---------------------------------------------------------------------------
  # Dual boot with Windows
  # ---------------------------------------------------------------------------
  # NixOS has its own ESP on its own disk (see ./hardware-configuration.nix),
  # so efiSysMountPoint stays at the default /boot and the Windows disk is
  # never written to.

  # Picks up the Windows bootloader on the other disk and adds an entry for it.
  # os-prober runs at nixos-rebuild time, not at boot, so if the entry is
  # missing just rebuild again.
  boot.loader.grub.useOSProber = true;

  # A kernel + initrd per generation is roughly 100 MiB, so bound what the
  # 2 GiB ESP has to hold. Older generations stay in the store and in
  # `nixos-rebuild --rollback`; they just drop off the boot menu.
  boot.loader.grub.configurationLimit = 10;

  # Windows keeps the RTC in local time and rewrites it on every boot, which
  # otherwise shifts the clock in NixOS by the UTC offset each time the machine
  # is handed over. The alternative is to teach Windows to use UTC
  # (RealTimeIsUniversal in the registry); do one or the other, not both.
  time.hardwareClockInLocalTime = true;

  # So the Windows partition can be mounted from NixOS. Note that it stays
  # locked read-only unless Fast Startup and hibernation are turned off in
  # Windows — it leaves the NTFS volume in a dirty state otherwise.
  boot.supportedFilesystems.ntfs = true;

  # ---------------------------------------------------------------------------
  # Panel
  # ---------------------------------------------------------------------------
  # 15.6" 1080p, driven by the Vega iGPU (this is a muxless Optimus machine).
  # The 120 Hz variant of this model should set refreshRate.ac = 120.
  host.display.internal = {
    output = "eDP-1";
    mode = "1920x1080";
    scale = "1";
    refreshRate = {
      ac = 60;
      battery = 60;
    };
    # ASUS firmware names the mains adapter AC0 rather than the ACAD that the
    # Lenovo uses (confirmed via `ls /sys/class/power_supply`).
    acDevice = "AC0";
  };

  # ---------------------------------------------------------------------------
  # Wi-Fi — Realtek RTL8821CE, switched off
  # ---------------------------------------------------------------------------
  # The built-in adapter is not loaded at all; this machine uses Ethernet. The
  # in-tree rtw88_8821ce driver kept failing on it: first "connected but no
  # throughput" (ASPM L1 plus masked IRQs), then, with disable_aspm and
  # disable_lps_deep already set, the chip fell off the PCIe bus
  # ("pci bus timeout, check dma status", "failed to leave ips state") and the
  # whole machine froze hard an hour later, 2026-11-29, with nothing in the
  # journal. Those two module options and the NetworkManager/TLP power-saving
  # overrides that went with them are gone, since there is nothing left for
  # them to configure.
  #
  # Blacklisting the PCI leaf is enough: rtw88_core and rtw88_pci are only
  # pulled in as its dependencies. To get Wi-Fi back, remove this line, and
  # expect to need disable_aspm, disable_lps_deep and probably disable_msi.
  boot.blacklistedKernelModules = [ "rtw88_8821ce" ];

  # ---------------------------------------------------------------------------
  # Graphics — Vega 8 iGPU + GeForce GTX 1050 (PRIME offload)
  # ---------------------------------------------------------------------------
  # The internal panel hangs off the iGPU; the dGPU is used on demand via
  # `nvidia-offload <cmd>` (the wrapper comes from nixos-hardware's prime
  # module). modules/nixos/amd.nix already puts "amdgpu" in videoDrivers; this
  # appends the NVIDIA one.
  services.xserver.videoDrivers = [ "nvidia" ];

  hardware.nvidia = {
    # Pascal predates the open kernel modules, and 580 is the last branch that
    # supports it.
    open = false;
    package = config.boot.kernelPackages.nvidiaPackages.legacy_580;
    modesetting.enable = true;

    # Confirmed on this machine via `lspci -Dnn | grep '\[03'`: the Vega 8
    # iGPU is 0000:05:00.0 and the GTX 1050 is 0000:01:00.0.
    prime = {
      amdgpuBusId = "PCI:5:0:0";
      nvidiaBusId = "PCI:1:0:0";
    };
  };

  # Adds a "battery-saver" boot entry with the dGPU fully disabled.
  hardware.nvidia.primeBatterySaverSpecialisation = true;

  # Deliberately no `programs.gamemode.settings.gpu` here: the card index is
  # ambiguous on a hybrid machine, and pinning the DPM level of the wrong one
  # is worse than leaving it alone. Set it once `ls /sys/class/drm` is known.

  # ---------------------------------------------------------------------------
  # CPU frequency
  # ---------------------------------------------------------------------------
  # Picasso has no CPPC, so amd-pstate never loads (the amd_pstate=active from
  # modules/nixos/amd.nix is ignored) and the kernel falls back to acpi-cpufreq.
  # There "powersave" is not the EPP-steered mode power.nix assumes but a pin to
  # the lowest P-state: every core sat at 1.4 GHz of 2.1 (3.7 boost) on AC,
  # which tripled Minecraft's load time. schedutil scales with load and reaches
  # the boost states. On battery the pin is kept; boost is off there anyway.
  services.tlp.settings.CPU_SCALING_GOVERNOR_ON_AC = lib.mkForce "schedutil";

  # ---------------------------------------------------------------------------
  # ASUS platform
  # ---------------------------------------------------------------------------
  # Keyboard backlight, fan curves and power profiles via asusd. It also owns
  # the ACPI platform profile, so TLP's PLATFORM_PROFILE_* is intentionally not
  # set on this host — the two would fight.
  services.asusd.enable = true;

  # Charge limit via the kernel's charge_control_end_threshold (nixos-hardware's
  # asus-battery module). asusctl can also set this; keep it in one place.
  hardware.asus.battery.chargeUpto = 80;

  home-manager = {
    useGlobalPkgs = true;
    useUserPackages = true;
    backupFileExtension = "backup";
    extraSpecialArgs = { inherit inputs self username; };
    users.${username}.imports = [
      ../../home
      ./home.nix
    ];
  };

  system.stateVersion = "26.05";
}
