{
  description = "NixOS configuration (inputs managed by tack)";

  outputs =
    { self, ... }@args:
    import ./default.nix {
      overrides = args.tackOverrides or { };
    };
}
