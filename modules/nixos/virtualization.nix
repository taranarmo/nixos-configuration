{
  config,
  lib,
  pkgs,
  ...
}:

{
  # Rootless Docker does not preload these modules like rootful docker.nix does;
  # preload them to prevent unprivileged autoload failures on a cold boot.
  boot.kernelModules = [
    "bridge"
    "veth"
    "br_netfilter"
    "xt_nat"
  ];

  virtualisation = {
    docker = {
      enable = false;
      rootless = {
        enable = true;
        setSocketVariable = true;
      };
    };
    podman = {
      enable = true;
      # Create a `docker` alias for podman, to use it as a drop-in replacement
      #dockerCompat = true;
      # Required for containers under podman-compose to be able to talk to each other.
      defaultNetwork.settings.dns_enabled = true;
      extraPackages = with pkgs; [
        podman-compose
      ];
    };
    oci-containers = {
      backend = "podman";
    };
  };
}
