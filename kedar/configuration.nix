{ config, lib, pkgs, inputs, unstable, secrets, ... }:

let
  minecraftSecrets = import secrets.minecraft;
  eacKernelPackages = inputs.nyx.unrestrictedPackages.x86_64-linux.linuxPackages_cachyos-eac-bin;
  inherit (eacKernelPackages) signedBootloader;
  eacService = "easyanticheat_eos";
  eacBinary = "/usr/local/bin/${eacService}";
  eacLibraries = [ pkgs.systemd pkgs.stdenv.cc.cc.lib ];
in {
  imports = [
    ./hardware-configuration.nix
    secrets.users
    ./vm
    ./vivado-drivers.nix
    ./ci.nix
    ./media.nix
    ./backups.nix
    ./monitoring.nix
    ./nginx.nix
    inputs.moonshine.nixosModules.default
  ];

  nix.registry.nixpkgs.flake = inputs.nixpkgs;
  nix.registry.nixpkgs-unstable.flake = inputs.nixpkgs-unstable;
  nix.registry.nixos-unstable.flake = inputs.nixpkgs-unstable;
  nix.nixPath = [
    "nixpkgs=${inputs.nixpkgs}"
    "nixpkgs-unstable=${inputs.nixpkgs-unstable}"
    "nixos-unstable=${inputs.nixpkgs-unstable}"
  ];

  hardware.cpu.amd.updateMicrocode = true;

  # Use the systemd-boot EFI boot loader.
  boot.loader.systemd-boot.enable = true;
  boot.loader.systemd-boot.memtest86.enable = true;
  boot.loader.efi.canTouchEfiVariables = true;
  boot.supportedFilesystems = [ "zfs" ];
  boot.loader.systemd-boot.consoleMode = "max";
  # Leave space for new kernels and initrds on the 512 MiB ESP.
  boot.loader.systemd-boot.configurationLimit = 6;

  # Use the existing systemd-boot entry with its CachyOS-signed EFI executable.
  boot.loader.systemd-boot.extraInstallCommands = ''
    esp=${lib.escapeShellArg config.boot.loader.efi.efiSysMountPoint}
    signedLoader=${signedBootloader}/systemd-bootx64.efi.signed
    for path in EFI/systemd/systemd-bootx64.efi EFI/BOOT/BOOTX64.EFI; do
      if ! ${pkgs.diffutils}/bin/cmp -s "$signedLoader" "$esp/$path"; then
        ${pkgs.coreutils}/bin/install -m644 "$signedLoader" "$esp/$path.new"
        ${pkgs.coreutils}/bin/mv -f "$esp/$path.new" "$esp/$path"
      fi
    done
  '';
  environment.etc."cachyos-eac-ca.crt".source = signedBootloader.certificate;

  # systemd.extraConfig = ''
  #   DefaultTimeoutStopSec=20s
  # '';

  services.zfs.autoScrub.enable = true;
  services.zfs.trim.enable = true;

  boot.kernelPackages = eacKernelPackages;
  boot.zfs.package = config.boot.kernelPackages.zfsUserspace;
  boot.zfs.forceImportRoot = false;

  zramSwap.enable = true;

  # enable a module for collecting sensors
  boot.kernelModules = [ "nct6775" ];
  boot.kernelParams = [
    "amd_pstate=guided"
    "acpi_enforce_resources=lax"
    "lockdown=integrity"
    "iommu.passthrough=0"
    "intel_iommu=on" # EAC expects this on the measured command line, even on AMD.
    "module.sig_enforce=1"
    "sysctl.kernel.kexec_load_disabled=1"
  ];
  security.lsm = lib.mkForce [ "landlock" "lockdown" "yama" "integrity" "bpf" ];

  boot.kernel.sysctl = {
    "net.ipv6.conf.all.forwarding" = true;
    "net.ipv4.ip_forward" = true;
  };

  boot.initrd.kernelModules = [ "igb" "tun" ];
  boot.initrd.secrets = {
    "/root/tailscale.state" = secrets.tailscale-state;
  };

  boot.initrd.systemd.contents."ca-bundle.crt" = {
    source = "${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt";
    target = "/etc/ssl/certs/ca-bundle.crt";
  };

  boot.initrd.systemd.contents."root-profile" = {
    text = "zpool import -a || true; ${config.boot.zfs.package}/bin/zfs load-key swamp || true; systemd-tty-ask-password-agent --query; exit";
    target = "/var/empty/.profile";
  };

  boot.initrd.systemd.storePaths = [
    config.boot.zfs.package
    pkgs.iproute2
    pkgs.iptables-legacy
    pkgs.psmisc
    pkgs.tailscale
  ];

  boot.initrd.network.enable = true;

  boot.initrd.network.ssh = {
    enable = true;
    port = 2222;
    hostKeys = [ "/boot/initrd_rsa_key" ];
    authorizedKeys = (import secrets.users { config = config; pkgs = pkgs; }).users.users.shadaj.openssh.authorizedKeys.keys;
  };

  boot.initrd.systemd.services.tailscaled = {
    description = "Start Tailscale in the initrd";
    wantedBy = [ "initrd.target" ];
    after = [ "systemd-networkd.service" ];
    path = [ pkgs.iproute2 pkgs.iptables-legacy ];
    serviceConfig = {
      Environment = [ "SSL_CERT_FILE=/etc/ssl/certs/ca-bundle.crt" ];
      Restart = "always";
      RestartSec = "5";
      Type = "simple";
    };
    script = ''
      exec ${pkgs.tailscale}/bin/.tailscaled-wrapped --state /root/tailscale.state
    '';
  };

  boot.binfmt.emulatedSystems = [ "aarch64-linux" ];

  powerManagement = {
    enable = true;
    cpuFreqGovernor = "schedutil";
  };

    nixpkgs = {
      overlays = [
        (final: prev: {
          # https://github.com/NixOS/nixpkgs/pull/545602
          umu-launcher-unwrapped = prev.umu-launcher-unwrapped.overrideAttrs (oldAttrs: rec {
            version = "1.4.4";

            src = final.fetchFromGitHub {
              owner = "Open-Wine-Components";
              repo = "umu-launcher";
              tag = version;
              hash = "sha256-0KJtJd0tY8ewoaUIJ+1cIDlr7eRTWLGTpkkNMn60JIY=";
            };

            cargoDeps = final.rustPlatform.fetchCargoVendor {
              inherit src;
              hash = "sha256-f9Me1dCS5GxXN4mADS6Z20M7YnX5ck3JXOXUFhM+h5o=";
            };
          });
        })
      ];

      config = {
        allowUnfree = true;

        packageOverrides = super: {
          tailscale = unstable.tailscale;
        };
      };
    };

  networking.hostName = "kedar"; # Define your hostname.
  networking.nameservers = [ "1.1.1.1" "1.0.0.1" ];
  # networking.wireless.enable = true;  # Enables wireless support via wpa_supplicant.

  # The global useDHCP flag is deprecated, therefore explicitly set to false here.
  # Per-interface useDHCP will be mandatory in the future, so this generated config
  # replicates the default behaviour.
  networking.useDHCP = false;
  networking.interfaces.enp6s0.useDHCP = true;
  networking.hostId = "d503793a";

  # Set your time zone.
  time.timeZone = "America/Los_Angeles";

  # Enable the OpenSSH daemon.
  services.openssh = {
    enable = true;
    settings.X11Forwarding = true;
    extraConfig = ''
      AllowAgentForwarding yes
      X11Forwarding yes
      X11UseLocalHost no
    '';
  };

  services.sshd.enable = true;
  # programs.ssh.startAgent = true;
  programs.mosh.enable = true;
  programs.nix-ld.enable = true;

  programs.fish.enable = true;
  programs.fish.shellInit = ''
    export NIX_LD=(cat ${pkgs.stdenv.cc}/nix-support/dynamic-linker);
  '';

  programs.zsh.enable = true;

  programs.nix-ld.libraries = [
    pkgs.stdenv.cc.cc
    pkgs.libGL
  ] ++ eacLibraries ++ (pkgs.steam-run.args.multiPkgs pkgs);

  security.polkit = {
    enable = true;
    enablePkexecWrapper = true;
  };

  # Epic's installer provides the binary. Start it on demand via the EAC socket.
  systemd.tmpfiles.rules = [
    "d /usr/local/bin 0755 root root -"
    "d /usr/lib/systemd/system/sockets.target.d 0755 root root -"
  ];
  systemd.sockets.${eacService} = {
    wantedBy = [ "sockets.target" ];
    socketConfig.ListenSequentialPacket = "@${eacService}";
  };
  systemd.services.${eacService} = {
    description = "Easy Anti-Cheat (Epic Online Services)";
    requires = [ "${eacService}.socket" ];
    startLimitIntervalSec = 10;
    startLimitBurst = 20;
    unitConfig.ConditionPathExists = eacBinary;
    environment = {
      EAC_MODE_SERVICE = "1";
      NIX_LD = pkgs.stdenv.cc.bintools.dynamicLinker;
      NIX_LD_LIBRARY_PATH = lib.makeLibraryPath eacLibraries;
    };
    serviceConfig = {
      ExecStart = eacBinary;
      Type = "notify";
      NonBlocking = true;
      TimeoutStartSec = 10;
    };
  };

  # virtualisation.virtualbox.host.enable = true;
  # virtualisation.virtualbox.host.enableExtensionPack = true;
  # users.extraGroups.vboxusers.members = [ "shadaj" ];

  environment.systemPackages = [
    config.services.samba.package
    pkgs.tailscale
    pkgs.xpra
    pkgs.heroic
  ];

  services.gvfs.enable = true;

  # Open ports in the firewall.
  networking.firewall.enable = true;
  networking.firewall.checkReversePath = "loose";
  networking.firewall.allowedTCPPorts = [ 9 8581 40381 51357 ]; # time machine, homebridge
  networking.firewall.trustedInterfaces = [ "tailscale0" ];
  networking.firewall.allowPing = true;
  networking.firewall.extraCommands = ''
    # Samba connectivity
    iptables -t raw -A OUTPUT -p udp -m udp --dport 137 -j CT --helper netbios-ns
  '';

  services.xserver.videoDrivers = [ "nvidia" ];
  hardware.nvidia.branch = "stable";
  hardware.nvidia.open = true;
  hardware.graphics.enable32Bit = true;

  # Enable the X11 windowing system.
  services.xserver.enable = true;
  services.xserver.xkb.layout = "us";

  # Enable the Gnome Desktop Environment.
  services.displayManager.gdm.enable = true;
  services.desktopManager.gnome.enable = true;
  services.displayManager.gdm.autoSuspend = false;

  # Enable Docker
  virtualisation.docker.enable = true;
  virtualisation.docker.daemon.settings = {
    mtu = 1280;
    dns = [
      "8.8.8.8"
      "8.8.4.4"
    ];
  };

  # currently causes udev loop (see https://github.com/NixOS/nixpkgs/issues/463645)
  # hardware.nvidia-container-toolkit.enable = true;

  services.tailscale.enable = true;

  services.minecraft-server = {
    package = unstable.papermc;
    enable = false;
    eula = true;
    declarative = true;
    dataDir = "/tank/minecraft";
    openFirewall = true;

    serverProperties = {
      server-port = 25565;
      gamemode = "survival";
      motd = "PKcraft";
      max-players = 32;
      level-seed = "12345678";
      enable-rcon = true;
      "rcon.password" = minecraftSecrets.rconPass;
    };
  };

  users.groups.moonshine = {};
  users.users.moonshine = {
    isNormalUser = true;
    uid = 2000;
    group = "moonshine";
    home = "/tank/games/moonshine";
    createHome = true;
    extraGroups = [ "audio" "uinput" "input" "render" "video" ];
  };

  services.postgresql = {
    enable = true;
    package = (inputs.postgresPackage pkgs);
    extensions = (inputs.postgresPlugins pkgs);
    authentication = pkgs.lib.mkForce ''
      # TYPE  DATABASE        USER            ADDRESS                 METHOD

      # "local" is for Unix domain socket connections only
      local   all             all                                     trust
      # IPv4 local connections:
      host    all             all             127.0.0.1/32            trust
      # IPv6 local connections:
      host    all             all             ::1/128                 trust
      # Allow replication connections from localhost, by a user with the
      # replication privilege.
      local   replication     all                                     trust
      host    replication     all             127.0.0.1/32            trust
      host    replication     all             ::1/128                 trust
    '';
  };

  virtualisation.oci-containers.containers.homebridge = {
    image = "homebridge/homebridge:latest";

    volumes = [
      "/home/shadaj/homebridge:/homebridge"
    ];

    extraOptions = [ "--network=host" ];
  };

  services.moonshine = {
    enable = true;
    user = "moonshine";

    # Everything from the Configuration section of the main README goes
    # here, written as nix instead of TOML.
    settings = {
      application = [
        {
          title = "Steam";
          command = [
            "/run/current-system/sw/bin/steam"
            "steam://open/bigpicture"
          ];
        }

        {
          title = "Heroic";
          command = [
            "/run/current-system/sw/bin/heroic"
            "--force-device-scale-factor=2"
            "--fullscreen"
          ];
        }

        {
          title = "Chrome";
          command = [
            "sh"
            "-c"
            ''
              exec ${pkgs.google-chrome}/bin/google-chrome \\
                --ozone-platform=wayland \\
                --disable-backgrounding-occluded-windows \\
                --disable-renderer-backgrounding \\
                --window-size="$MOONSHINE_CLIENT_WIDTH,$MOONSHINE_CLIENT_HEIGHT" \\
                --window-position=0,0 \\
                --start-fullscreen \\
                --no-first-run
            ''
          ];
        }
      ];
    };
  };

  programs.steam = {
    enable = true;
    package = unstable.steam;
  };

  # for home-manager
  nix.extraOptions = ''
    keep-outputs = true
    keep-derivations = true
  '';

  nix.settings.experimental-features = [ "nix-command" "flakes" ];

  # This value determines the NixOS release from which the default
  # settings for stateful data, like file locations and database versions
  # on your system were taken. It‘s perfectly fine and recommended to leave
  # this value at the release version of the first install of this system.
  # Before changing this value read the documentation for this option
  # (e.g. man configuration.nix or on https://nixos.org/nixos/options.html).
  system.stateVersion = "20.03"; # Did you read the comment?
}
