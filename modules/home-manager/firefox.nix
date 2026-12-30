{
  config,
  lib,
  pkgs,
  inputs,
  ...
}:

let
  addons = inputs.firefox-addons.packages.${pkgs.stdenv.hostPlatform.system};

  flavor = config.catppuccin.flavor;
  accent = config.catppuccin.accent;
  palette =
    (builtins.fromJSON (builtins.readFile "${inputs.catppuccin-palette}/palette.json"))
    .${flavor};
  colors = palette.colors;
  isDark = palette.dark;

  # Catppuccin userstyles (via Stylus) for the sites they cover, Dark Reader in
  # the same palette for all others.
  websiteTheming =
    pkgs.runCommand "firefox-website-theming"
      {
        nativeBuildInputs = [ pkgs.python3 ];
        settings = builtins.toJSON {
          # Same flavor for light and dark, so sites never fall back to Latte.
          vars = {
            lightFlavor = flavor;
            darkFlavor = flavor;
            accentColor = accent;
          };
          # These only recolor what other extensions add to a page, so the sites
          # they list still need Dark Reader.
          overlayStyles = [
            "indie-wiki-buddy"
            "shinigami-eyes"
          ];
          # Syncthing's userstyle computes its URLs, so they can't be extracted.
          extraSites = [
            "127.0.0.1:8384"
            "localhost:8384"
          ];
          darkreader = {
            schemeVersion = 2;
            syncSettings = false; # read these settings instead of the synced ones
            fetchNews = false;
            enabled = true;
            enabledByDefault = true;
            detectDarkTheme = false; # override websites' own dark themes too
            enabledFor = [ ];
            theme = {
              mode = if isDark then 1 else 0; # follow Catppuccin flavor (1=dark, 0=light for Latte)
              brightness = 100;
              contrast = 100;
              grayscale = 0;
              sepia = 0;
              engine = "dynamicTheme";
              darkSchemeBackgroundColor = colors.base.hex;
              darkSchemeTextColor = colors.text.hex;
              lightSchemeBackgroundColor = colors.base.hex;
              lightSchemeTextColor = colors.text.hex;
              scrollbarColor = colors.surface1.hex;
              selectionColor = colors.${accent}.hex;
            };
          };
        };
        passAsFile = [ "settings" ];
      }
      ''
        python3 ${./firefox-userstyles.py} ${inputs.catppuccin-userstyles} "$settingsPath" "$out"
      '';

  extensionData = "${config.programs.firefox.configPath}/taranarmo/browser-extension-data";

  nvimBin = "${config.programs.nixvim.build.package}/bin/nvim";
  mpvBin = "${config.programs.mpv.finalPackage}/bin/mpv";
in
{
  # Written as files rather than through `extensions.settings`, which would need
  # to read the generated JSON back during evaluation. Changes made in either
  # extension's UI are overwritten on the next switch.
  home.file."${extensionData}/${addons.stylus.addonId}/storage.js" = {
    source = "${websiteTheming}/stylus.json";
    force = true;
  };
  home.file."${extensionData}/${addons.darkreader.addonId}/storage.js" = {
    source = "${websiteTheming}/darkreader.json";
    force = true;
  };

  # Expose the tridactyl native messenger binary at tridactyl's conventional
  # install location (matching what `:installnative` creates), so anything
  # path-based (e.g. the extension's own checks / update scripts) finds it.
  home.file.".local/share/tridactyl/bin/native_main".source =
    "${pkgs.tridactyl-native}/bin/native_main";

  xdg.configFile."tridactyl/tridactylrc".text = ''
    " Launch a floating kitty + nixvim window on <C-i> in text fields
    set editorcmd ${pkgs.kitty}/bin/kitty --class=tridactyl-editor -e ${nvimBin} %f

    " Open videos in mpv (`;v` hints any link via mpvsafe, `gv` plays the current tab)
    alias mpvsafe js -p tri.excmds.shellescape(JS_ARG).then(url => tri.excmds.exclaim_quiet('${mpvBin} --no-terminal -- ' + url))
    bind gv js tri.excmds.shellescape(window.location.href).then(url => tri.excmds.exclaim_quiet('${mpvBin} --no-terminal -- ' + url))
  '';

  # Config for ff2mpv-rust (unofficial Rust native host; the official client is
  # Python: https://github.com/woodruffw/ff2mpv, packaged as `pkgs.ff2mpv`).
  xdg.configFile."ff2mpv-rust.json".text = builtins.toJSON {
    player_command = mpvBin;
    player_args = [
      "--no-terminal"
      "--"
    ];
  };

  programs.firefox = {
    enable = true;
    configPath = ".mozilla/firefox";
    package = pkgs.firefox.override {
      cfg = {
        enableTridactylNative = true;
      };
    };

    nativeMessagingHosts = [
      pkgs.tridactyl-native
      # Unofficial Rust client; official client is Python (https://github.com/woodruffw/ff2mpv, pkgs.ff2mpv)
      pkgs.ff2mpv-rust
    ];

    profiles."taranarmo" = {
      id = 0;
      isDefault = true;

      extensions.force = true;
      extensions.packages = with addons; [
        firefox-color # applies the catppuccin theme (see catppuccin.firefox settings below; Firefox strips its stored settings when not installed)
        tridactyl
        ff2mpv
        stylus # catppuccin userstyles, see websiteTheming above
        darkreader # fallback for sites without a userstyle
        translate-web-pages
        cookie-editor
        export-cookies-txt
      ];

      # Custom Search Engines
      search = {
        force = true;
        default = "ddg";
        privateDefault = "ddg";
        engines = {
          "Nix Packages" = {
            urls = [
              {
                template = "https://search.nixos.org/packages";
                params = [
                  {
                    name = "type";
                    value = "packages";
                  }
                  {
                    name = "query";
                    value = "{searchTerms}";
                  }
                ];
              }
            ];
            icon = "${pkgs.nixos-icons}/share/icons/hicolor/scalable/apps/nix-snowflake.svg";
            definedAliases = [ "@np" ];
          };
          "NixOS Options" = {
            urls = [
              {
                template = "https://search.nixos.org/options";
                params = [
                  {
                    name = "type";
                    value = "packages";
                  }
                  {
                    name = "query";
                    value = "{searchTerms}";
                  }
                ];
              }
            ];
            icon = "${pkgs.nixos-icons}/share/icons/hicolor/scalable/apps/nix-snowflake.svg";
            definedAliases = [ "@no" ];
          };
          "Home Manager Options" = {
            urls = [
              {
                template = "https://home-manager-options.extranix.com/";
                params = [
                  {
                    name = "query";
                    value = "{searchTerms}";
                  }
                ];
              }
            ];
            definedAliases = [ "@hm" ];
          };
          "GitHub" = {
            urls = [
              {
                template = "https://github.com/search";
                params = [
                  {
                    name = "q";
                    value = "{searchTerms}";
                  }
                ];
              }
            ];
            definedAliases = [ "@gh" ];
          };
        };
      };

      settings = {
        # Automatically enable extensions without prompting
        "extensions.autoDisableScopes" = 0;

        # Keep extension storage in the storage.js files Home Manager writes
        "extensions.webextensions.ExtensionStorageIDB.enabled" = false;

        # Follow system appearance (0 = dark, 1 = light, 2 = system, 3 = browser theme)
        # so Firefox Settings and startup windows match the dark system theme without
        # a white flash. Dark Reader still runs on native dark sites via detectDarkTheme = false.
        "layout.css.prefers-color-scheme.content-override" = 2;

        # Performance settings
        "gfx.webrender.all" = true; # Force enable GPU acceleration
        "media.ffmpeg.vaapi.enabled" = true;
        "widget.dmabuf.force-enabled" = true; # Required in recent Firefoxes

        # Use standard Ctrl (17) accelerators so Ctrl-c/v/x/a/f work natively and do
        # not collide with Hyprland's Super+* bindings. Explicitly set (rather than
        # omitted) so user.js overwrites any prior accelKey=91 in prefs.js.
        "ui.key.accelKey" = 17;

        # Keep reader button enabled at all times
        "reader.parse-on-load.force-enabled" = true;

        # Hide sharing indicator on wayland tiling WMs
        "privacy.webrtc.legacyGlobalIndicator" = false;

        # Restore previous windows and tabs on startup
        "browser.startup.page" = 3;

        # Privacy and hardening
        "app.shield.optoutstudies.enabled" = false;
        "app.update.auto" = false;
        "browser.bookmarks.restore_default_bookmarks" = false;
        "browser.contentblocking.category" = "strict";
        "browser.ctrlTab.recentlyUsedOrder" = false;
        "browser.discovery.enabled" = false;
        "browser.laterrun.enabled" = false;
        "browser.newtabpage.activity-stream.asrouter.userprefs.cfr.addons" = false;
        "browser.newtabpage.activity-stream.asrouter.userprefs.cfr.features" = false;
        "browser.newtabpage.activity-stream.feeds.snippets" = false;
        "browser.newtabpage.activity-stream.improvesearch.topSiteSearchShortcuts.havePinned" = "";
        "browser.newtabpage.activity-stream.improvesearch.topSiteSearchShortcuts.searchEngines" = "";
        "browser.newtabpage.activity-stream.section.highlights.includePocket" = false;
        "browser.newtabpage.activity-stream.showSponsored" = false;
        "browser.newtabpage.activity-stream.showSponsoredTopSites" = false;
        "browser.newtabpage.pinned" = false;
        "browser.protections_panel.infoMessage.seen" = true;
        "browser.quitShortcut.disabled" = true;
        "browser.shell.checkDefaultBrowser" = false;
        "browser.ssb.enabled" = true;
        "browser.toolbars.bookmarks.visibility" = "never";
        "browser.urlbar.placeholderName" = "DuckDuckGo";
        "browser.urlbar.suggest.openpage" = false;
        "datareporting.policy.dataSubmissionEnable" = false;
        "datareporting.policy.dataSubmissionPolicyAcceptedVersion" = 2;
        "dom.security.https_only_mode" = true;
        "dom.security.https_only_mode_ever_enabled" = true;
        "extensions.getAddons.showPane" = false;
        "extensions.htmlaboutaddons.recommendations.enabled" = false;
        "extensions.pocket.enabled" = false;
        "identity.fxaccounts.enabled" = false;
        "privacy.trackingprotection.enabled" = true;
        "privacy.trackingprotection.socialtracking.enabled" = true;

        # Desktop portal integration for file picker & mime handler
        "widget.use-xdg-desktop-portal.file-picker" = 1;
        "widget.use-xdg-desktop-portal.mime-handler" = 1;
      };
    };
  };
}
