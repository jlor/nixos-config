{ config, lib, pkgs, unstableNixpkgs, protonPkgs, ... }:

let
  username = "jlor";
in
{
  ############################################################
  # Boot & kernel
  ############################################################
  boot.loader.systemd-boot.enable = true;
  boot.loader.systemd-boot.configurationLimit = 10;
  boot.loader.efi.canTouchEfiVariables = true;

  # 26.05's default kernel is 6.18, which predates the onboard MediaTek MT7927
  # Wi-Fi 7 + BT 5.4 card: BT support merged in 7.1, Wi-Fi in 7.2. With no
  # driver for the PCIe side, the chip never configures the MT6639 BT
  # controller, so without this there is no Wi-Fi interface and no Bluetooth
  # adapter at all. Pin the 7.2 series from the pinned nixpkgs-unstable flake
  # input: only the kernel and its module tree (incl. the Nvidia modules
  # below, which come from the same kernel set) move; everything else stays on
  # 26.05. Drop this pin (and the flake input) when moving to 26.11, whose
  # default kernel is >= 7.2.
  boot.kernelPackages = unstableNixpkgs.linuxKernel.packages.linux_7_2;

  boot.kernelParams = [
    "amd_pstate=active"   # modern AMD CPU frequency driver
    # Silent boot: splash screen instead of scrolling text
    "quiet"
    "splash"
    "boot.shell_on_fail"
    "udev.log_priority=3"
    "rd.systemd.show_status=auto"
  ];

  ############################################################
  # Boot splash (Plymouth, Catppuccin Mocha)
  ############################################################
  boot.plymouth = {
    enable = true;
    theme = "catppuccin-mocha";
    themePackages = [ (pkgs.catppuccin-plymouth.override { variant = "mocha"; }) ];
  };
  boot.consoleLogLevel = 3;
  boot.initrd.verbose = false;
  # Load the Nvidia driver early so the splash shows in full resolution
  boot.initrd.kernelModules = [ "nvidia" "nvidia_modeset" "nvidia_uvm" "nvidia_drm" ];
  # Show the boot menu long enough to actually see it. This was 0 ("hold Space
  # to show it"), which is a rollback path in theory only — Space never caught
  # it. Then 5, which was written to the ESP correctly and still showed
  # nothing: the monitors do not finish waking over DisplayPort until after
  # the menu has already timed out, which is the same reason the LUKS
  # passphrase prompt is sometimes invisible. 15 outlasts the sync.
  # configurationLimit above keeps 10 generations; this is what makes them
  # selectable without needing another machine.
  #
  # Not the only way in, and not the most reliable one: from a running system
  # `systemctl reboot --boot-loader-menu=30` forces the menu on the next boot,
  # and `--boot-loader-entry=<name>` boots a chosen generation without needing
  # to see anything at all (`bootctl list` for the names). See docs/deploying.md.
  boot.loader.timeout = 15;

  hardware.cpu.amd.updateMicrocode = true;
  hardware.enableRedistributableFirmware = true;

  ############################################################
  # NVIDIA RTX 5090 (Blackwell -> open kernel modules required)
  ############################################################
  hardware.graphics = {
    enable = true;
    enable32Bit = true;           # needed by Steam / Proton / Wine
  };

  services.xserver.videoDrivers = [ "nvidia" ];

  hardware.nvidia = {
    open = true;                  # mandatory for RTX 50-series
    modesetting.enable = true;    # required for Wayland
    powerManagement.enable = true; # saves VRAM across suspend/resume
    nvidiaSettings = true;
    package = config.boot.kernelPackages.nvidiaPackages.stable;
    # If you hit a driver bug, try: nvidiaPackages.beta
  };

  ############################################################
  # Desktop: Hyprland (tiling Wayland compositor)
  ############################################################
  programs.hyprland = {
    enable = true;
    withUWSM = true;        # proper systemd session management
    xwayland.enable = true; # for Battle.net, Steam and other X11 apps
  };

  # Graphical login screen (ReGreet on greetd), themed to match.
  #
  # The login screen's compositor (cage) knows nothing about the monitor layout, so
  # it spans both screens and centres the login box across the join. This used to be
  # corrected by switching the portrait screen off first:
  #
  #   wlr-randr --output HDMI-A-1 --off || true
  #   exec regreet
  #
  # That is gone, because switching an output off forces a DRM connector *detach* at
  # the exact moment the greeter starts, and that is the code path the login screen
  # hangs in (#101: notifyDetachBegin -> dpPreModeset -> nvEvoDetachConnector, with
  # nvidia-modeset stuck holding a semaphore against cage). The hang predates the
  # 7.3 kernel — it is the long-standing "black screen, no login, just reboot"
  # behaviour on this machine; 7.3.4 only made it frequent enough to catch in a log.
  #
  # So the box is centred across both screens for now. Cosmetics are not worth a
  # boot that needs three attempts. Fixing the layout without a runtime modeset is
  # the open question — see docs/desktop.md.
  services.greetd.settings.default_session.command =
    "${pkgs.dbus}/bin/dbus-run-session ${lib.getExe pkgs.cage} -s -- ${lib.getExe config.programs.regreet.package}";

  # Point the login screen's compositor at the RTX 5090. The 9800X3D's iGPU is
  # also a DRM device and in fact enumerates first (card0 is amdgpu, card1 is
  # nvidia), with no monitors attached to it — the kernel says as much:
  # "amdgpu: Cannot find any crtc or sizes". Nothing otherwise stops wlroots
  # choosing it. by-path rather than card1 because the numbering, while stable
  # on this board so far, is not guaranteed across kernels.
  systemd.services.greetd.environment.WLR_DRM_DEVICES =
    "/dev/dri/by-path/pci-0000:01:00.0-card";

  programs.regreet = {
    enable = true;
    settings = {
      background = {
        path = ./wallpapers/wallpaper-landscape.jpg;
        fit = "Cover";
      };
      GTK.application_prefer_dark_theme = true;
    };
    theme = {
      name = "adw-gtk3-dark";
      package = pkgs.adw-gtk3;
    };
    iconTheme = {
      name = "Papirus-Dark";
      package = pkgs.papirus-icon-theme.override { color = "violet"; };
    };
    cursorTheme = {
      name = "catppuccin-mocha-dark-cursors";
      package = pkgs.catppuccin-cursors.mochaDark;
    };
    font = {
      name = "JetBrainsMono Nerd Font";
      size = 14;
      package = pkgs.nerd-fonts.jetbrains-mono;
    };
  };

  programs.dconf.enable = true;   # lets home-manager set dark-mode preferences

  # Keyring so VS Code, gh and Discord can store logins
  services.gnome.gnome-keyring.enable = true;
  security.pam.services.greetd.enableGnomeKeyring = true;
  security.polkit.enable = true;

  # ...but not its SSH agent. The module also brings gcr-ssh-agent, which is a
  # second SSH agent: 1Password owns that job here, and home.nix points
  # SSH_AUTH_SOCK at its socket. So gcr-ssh-agent ran with a socket nothing
  # reads (/run/user/1000/gcr/ssh), and it is worse than merely redundant --
  # anything that misses home.sessionVariables, the same env-import race
  # home.nix documents for elephant and walker, falls back to the gcr socket,
  # finds no keys, and fails while 1Password is holding them. Mask the agent
  # and its socket; the Secret Service above is untouched.
  systemd.user.services.gcr-ssh-agent.enable = false;
  systemd.user.sockets.gcr-ssh-agent.enable = false;

  # gnome-keyring's two XDG autostart entries (gnome-keyring-pkcs11.desktop,
  # gnome-keyring-secrets.desktop) are deliberately NOT shadowed the way
  # blueman's and nm-applet's are in home.nix. They look like the same
  # duplicate-start pattern but are not: both run `gnome-keyring-daemon
  # --start`, which attaches to the daemon pam_gnome_keyring already started
  # rather than forking a second one. Checked on the running system -- one
  # daemon (--daemonize --login) owning org.freedesktop.secrets, and both
  # autostart units having exited 0 at login having started nothing. They are
  # also a useful fallback if the PAM path ever stops firing, so removing them
  # would cost resilience to buy symmetry.

  # Hyprland's portal is added automatically; GTK one handles file pickers
  xdg.portal.extraPortals = [ pkgs.xdg-desktop-portal-gtk ];

  environment.sessionVariables = {
    NIXOS_OZONE_WL = "1";                   # Electron apps native on Wayland
    LIBVA_DRIVER_NAME = "nvidia";           # hardware video decoding
    __GLX_VENDOR_LIBRARY_NAME = "nvidia";
    NVD_BACKEND = "direct";
  };

  fonts.packages = with pkgs; [
    noto-fonts
    noto-fonts-color-emoji
    nerd-fonts.jetbrains-mono
  ];

  services.gvfs.enable = true;     # trash, USB drives in file manager
  services.udisks2.enable = true;

  ############################################################
  # Locale (Denmark)
  ############################################################
  time.timeZone = "Europe/Copenhagen";
  i18n.defaultLocale = "en_US.UTF-8";      # English UI…
  i18n.extraLocaleSettings = {
    LC_TIME = "da_DK.UTF-8";               # …Danish dates, numbers, currency
    LC_NUMERIC = "da_DK.UTF-8";
    LC_MONETARY = "da_DK.UTF-8";
    LC_MEASUREMENT = "da_DK.UTF-8";
    LC_PAPER = "da_DK.UTF-8";
  };
  services.xserver.xkb = {
    layout = "dk";
    options = "ctrl:nocaps";   # Caps Lock acts as Ctrl
  };
  console.useXkbConfig = true; # same layout + Caps->Ctrl on the login screen/TTY
  # Catppuccin Mocha colours for the text console too
  console.colors = [
    "1e1e2e" "f38ba8" "a6e3a1" "f9e2af" "89b4fa" "f5c2e7" "94e2d5" "bac2de"
    "585b70" "f38ba8" "a6e3a1" "f9e2af" "89b4fa" "f5c2e7" "94e2d5" "a6adc8"
  ];

  ############################################################
  # Networking, audio, bluetooth
  ############################################################
  networking.hostName = "desktop";
  networking.networkmanager.enable = true;

  security.rtkit.enable = true;
  services.pulseaudio.enable = false;
  services.pipewire = {
    enable = true;
    alsa.enable = true;
    alsa.support32Bit = true;
    pulse.enable = true;
  };
  # The MT7927's BT firmware is not in upstream linux-firmware yet; it only
  # ships inside MediaTek's Windows driver, so it is extracted from the
  # pinned vendor zip (see pkgs/mt7927bt-firmware.nix). The Wi-Fi firmware
  # (mediatek/mt7927/WIFI_*) already comes from linux-firmware via
  # enableRedistributableFirmware above.
  hardware.firmware = [ (pkgs.callPackage ./pkgs/mt7927bt-firmware.nix { }) ];

  hardware.bluetooth.enable = true;
  hardware.bluetooth.powerOnBoot = true;
  # Bluetooth manager (Waybar's Bluetooth icon opens it). Enabled as a service, not
  # just a package: its system helper is what applies pairings and settings. The
  # applet that ships with it would duplicate Waybar's icon in the tray, so its
  # autostart entry is suppressed in home.nix.
  services.blueman.enable = true;

  services.fstrim.enable = true;           # SSD trim for the T700
  zramSwap.enable = true;

  ############################################################
  # Headset lighting (Solaar)
  ############################################################
  # Keeps the G733's LEDs switched off, which saves battery on a device whose
  # lighting you cannot see while wearing it. The headset forgets any LED setting
  # when it powers off — and it powers itself off after 30 idle minutes
  # (adc_power_management) — while the Lightspeed receiver stays enumerated
  # throughout, so there is no udev event to reapply anything on. Solaar listens
  # for HID++ device-connection notifications instead, and reapplies its saved LED
  # settings each time the headset wakes.
  #
  # Nothing else here needs RGB control: the board shows no visible lighting and
  # the 5090's default is fine. OpenRGB was enabled for the headset and dropped
  # again when it turned out it could set the LEDs but not keep them set; see
  # docs/hardware.md if it is ever wanted back.
  #
  # enable      -> logitech-udev-rules. Without it the receiver's /dev/hidraw* is
  #                root-only, and Solaar just shows no LED controls at all.
  # enableGraphical -> the solaar package (the module also pulls in ltunify).
  # The daemon doing the reapplying is a user service, in home.nix.
  hardware.logitech.wireless = {
    enable = true;
    enableGraphical = true;
  };

  ############################################################
  # Gaming
  ############################################################
  programs.steam = {
    enable = true;
    remotePlay.openFirewall = true;
    localNetworkGameTransfers.openFirewall = true;
    gamescopeSession.enable = true;
    # From nixpkgs-proton, not pkgs: 26.05 is stuck on GE-Proton11-1, which
    # carries a VKD3D-Proton too old to translate D3D12 correctly on this GPU
    # (see the flake input). home.nix links the same package to a stable path
    # for Lutris, which pins an absolute Wine binary rather than a version.
    extraCompatPackages = [ protonPkgs.proton-ge-bin ];
  };
  programs.gamemode.enable = true;         # launch option: gamemoderun %command%
  programs.gamescope.enable = true;

  ############################################################
  # Apps
  ############################################################
  nixpkgs.config.allowUnfree = true;       # Nvidia, Steam, VS Code, Discord

  programs.firefox.enable = true;
  # Firefox is autostarted at login (config/hypr/hyprland.lua), so it needs to come
  # back with the previous session's windows and tabs rather than a blank start page.
  # This sets browser.startup.page as a default, not a locked value, so the setting
  # in Settings -> General -> Startup still works if you want to change it.
  programs.firefox.policies.Homepage.StartPage = "previous-session";
  # Extensions, installed and kept up to date by Firefox itself from the policy
  # below rather than clicked in from addons.mozilla.org, so a reinstall gets them
  # back. The attribute name is the add-on's ID; 1Password adds its own in
  # security.nix. force_installed means they can't be removed from about:addons —
  # the point is that they're part of the config — but they can still be disabled
  # per-site from their toolbar button.
  programs.firefox.policies.ExtensionSettings = {
    "uBlock0@raymondhill.net" = {                 # uBlock Origin: ad and tracker blocking
      installation_mode = "force_installed";
      install_url = "https://addons.mozilla.org/firefox/downloads/latest/ublock-origin/latest.xpi";
    };
    "sponsorBlocker@ajay.app" = {                 # SponsorBlock: skip YouTube sponsor segments
      installation_mode = "force_installed";
      install_url = "https://addons.mozilla.org/firefox/downloads/latest/sponsorblock/latest.xpi";
    };
  };
  programs.git.enable = true;              # system-wide git (your settings: home.nix)

  # zsh is the login shell (configured per user in home.nix)
  programs.zsh.enable = true;

  # vim as the system editor too (root, sudoedit)
  programs.vim = {
    enable = true;
    defaultEditor = true;
  };

  # Lets prebuilt Linux binaries run on NixOS: VS Code extensions, npm packages
  # with native parts, tools downloaded outside Nix. Project tools themselves
  # come from Nix dev shells (see home.nix / templates/).
  programs.nix-ld.enable = true;

  # Local AI (NInfer on the RTX 5090) lives in ai.nix.

  environment.systemPackages = with pkgs; [
    # Gaming
    lutris          # install Battle.net through this
    mangohud        # FPS overlay: mangohud %command%
    protonup-qt
    # The two things the SimHub installer wants from the system (see
    # docs/gaming.md). It checks for winetricks up front and stops without it,
    # then reaches for unzip part way through, to unpack SimHub itself.
    #
    # Deliberately not paired with pkgs.wine: that installer builds and manages
    # its own Wine under ~/linux-simracing-utils/bin, newer than the one in
    # nixpkgs, and a second wine on PATH is only a chance to use the wrong one.
    # nixpkgs' winetricks doesn't bundle Wine either, so it picks up whichever
    # is on PATH. Everything else it needs it fetches itself: patchelf and the
    # loader come from its own pinned nixpkgs, and the desktop-menu tools it
    # touches at the end are all behind `command -v` guards.
    winetricks
    unzip

    # Development (git, gh, vim, direnv, fzf, Claude Code etc. are set up per user in home.nix)
    vscode
    nixd            # Nix language server for VS Code
    nixfmt

    # Communication
    discord
    # WhatsApp desktop client. Replaces karere (which replaced wasistlos):
    # karere's WebKitGTK backend aborted its whole web process on any <audio>
    # element because nixpkgs ships it without GStreamer plugins, so every
    # notification sound was a crash loop. zapzap is QtWebEngine, which bundles
    # its own audio stack and can't hit that class of bug.
    zapzap

    # Hyprland essentials
    kitty                 # terminal
    waybar                # status bar      (started by hyprland.lua; unit masked below)
    mako                  # notifications   (started by hyprland.lua; unit masked below)
    swaybg                # wallpaper (per monitor)
    hypridle              # idle -> lock    (started by its own unit, see hyprland.lua)
    hyprpolkitagent       # password prompts for GUI apps
    wl-clipboard          # wl-copy/wl-paste (Walker keeps the history)
    hyprshot               # screenshot by region / window / monitor; brings its own grim+slurp
    satty                  # annotate a screenshot before sharing it
    libnotify             # notify-send, for ad-hoc use
    brightnessctl playerctl
    pavucontrol           # audio settings
    networkmanagerapplet  # nm-connection-editor (its tray applet is suppressed, see home.nix)
    nautilus              # file manager
    nvidia-vaapi-driver
    xrandr                # sets primary monitor for XWayland games

    # Utilities
    curl
    btop
    nvtopPackages.nvidia
    pciutils
    usbutils
  ];

  ############################################################
  # User
  ############################################################
  users.users.${username} = {
    isNormalUser = true;
    description = username;
    shell = pkgs.zsh;
    # uinput: lets Boxflat publish the Moza base's stalk switches as a virtual
    # joystick (see simracing.nix). Boxflat's own udev rule does tag /dev/uinput
    # with uaccess and logind does honour that, so this group is a backstop for
    # the case where there is no seat to get an ACL from.
    extraGroups = [ "wheel" "networkmanager" "gamemode" "uinput" ];
  };

  # Close the second start path for the two daemons Hyprland execs directly.
  #
  # Installing a package also installs any systemd user units it ships, and
  # that is how two hypridle daemons ended up racing one config (#107): the
  # packaged unit was enabled and hyprland.lua exec'd a copy anyway. waybar and
  # mako ship units too. Neither is enabled, but both are linked and visible to
  # systemd, so the duplicate is one `systemctl --user start waybar` or one
  # future `Wants=` away -- with nothing in this repo changing to cause it.
  #
  # Masking leaves today's behaviour exactly as it is (hyprland.lua still runs
  # the binaries) and makes the second path unavailable rather than merely
  # unused. hypridle is the opposite case on purpose: its unit is the only
  # starter, because a supervised unit with ConditionEnvironment beats an exec.
  systemd.user.services.waybar.enable = false;
  systemd.user.services.mako.enable = false;

  ############################################################
  # Nix itself
  ############################################################
  nix.settings = {
    experimental-features = [ "nix-command" "flakes" ];
    auto-optimise-store = true;
    # Prebuilt CUDA packages (the toolkit NInfer builds against). The default
    # cache doesn't carry CUDA, so without this it compiles from source for
    # hours. NInfer itself has no cache and is always built locally; see
    # docs/ai.md.
    substituters = [ "https://cache.nixos-cuda.org" ];
    trusted-public-keys = [ "cache.nixos-cuda.org:74DUi4Ye579gUqzH4ziL9IyiJBlDpMRn9MBN8oNan9M=" ];
  };
  nix.gc = {
    automatic = true;
    dates = "weekly";
    options = "--delete-older-than 14d";
  };

  # Leave this at the release you first installed. Don't bump it on upgrades.
  system.stateVersion = "26.05";
}
