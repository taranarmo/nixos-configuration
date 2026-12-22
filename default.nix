{
  overrides ? { },
}:
let
  inputs = (import ./.tack) { inherit overrides; };
  inherit (inputs)
    nixpkgs
    nixpkgs-small
    llm-agents
    nix-index-database
    home-manager
    catppuccin
    nixvim
    stylix
    ;

  ciPkgs = import nixpkgs { system = "x86_64-linux"; };
  ciPkgsSmall = import nixpkgs-small { system = "x86_64-linux"; };

  mkHost =
    hostName: extraModules:
    nixpkgs.lib.nixosSystem {
      system = "x86_64-linux";
      specialArgs = {
        flake-inputs = inputs;
        inherit inputs;
        llm-pkgs = llm-agents.packages.x86_64-linux;
      };
      modules = [
        ./configuration.nix
        (./hosts + "/${hostName}.nix")
        catppuccin.nixosModules.catppuccin
        home-manager.nixosModules.home-manager
        stylix.nixosModules.stylix
        {
          home-manager.useGlobalPkgs = true;
          home-manager.useUserPackages = true;
          home-manager.backupFileExtension = "hmbackup";
          home-manager.extraSpecialArgs = {
            inherit inputs;
            pkgs-small = import nixpkgs-small {
              system = "x86_64-linux";
              config.allowUnfree = true;
            };
            llm-pkgs = llm-agents.packages.x86_64-linux;
          };
          home-manager.users.taranarmo = {
            imports = [
              ./home/home.nix
              catppuccin.homeModules.catppuccin
              nixvim.homeModules.nixvim
              stylix.homeModules.stylix
              nix-index-database.homeModules.nix-index
            ];
          };
        }
        ./caches.nix
        ./hardware/keyboard.nix
        { networking.hostName = hostName; }
      ]
      ++ extraModules;
    };
in
{
  nixosConfigurations = {
    hp-omnibook = mkHost "hp-omnibook" [ ./modules/nixos/gaming.nix ];
    nixos-ideapad = mkHost "nixos-ideapad" [ ];
    hp-gaming = mkHost "hp-gaming" [ ./modules/nixos/gaming.nix ];
  };

  ci = {
    inherit (ciPkgsSmall) nix-eval-jobs;
    inherit (ciPkgs) dix tack;
  };
}
