{
  description = "mbt-xtool — cross-platform MoonBit native build, pack, sign, and deploy CLI";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/ef34387ddd751e1ab8857adf4676492d32eb24ec";
    moonbit-overlay.url = "github:moonbit-community/moonbit-overlay/dd4b15dc1801c954b571322598a943c577b5bca1";
  };

  outputs =
    { nixpkgs, moonbit-overlay, ... }:
    let
      systems = [
        "aarch64-darwin"
        "x86_64-darwin"
        "aarch64-linux"
        "x86_64-linux"
      ];
      forEachSystem = nixpkgs.lib.genAttrs systems;
    in
    {
      devShells = forEachSystem (
        system:
        let
          pkgs = import nixpkgs {
            inherit system;
            config.allowUnfree = true;
          };
          moonbitVersion = "v0.10.22+124d61d05+738607b";
          moonbitToolchain = moonbit-overlay.packages.${system}.${moonbitVersion} or null;
        in
        {
          default = pkgs.mkShell {
            packages = [
              pkgs.git
              pkgs.python3
              pkgs.nodejs
              pkgs.curl
              pkgs.cargo
              pkgs.rustc
              pkgs.clang
              pkgs.llvm
              pkgs.lld
              pkgs.zig
              pkgs.pkg-config
            ]
            ++ pkgs.lib.optionals (moonbitToolchain != null) [
              moonbitToolchain
            ];
            shellHook = ''
              echo "mbt-xtool: moon=$(command -v moon || echo missing) cargo=$(command -v cargo || echo missing) zig=$(command -v zig || echo missing) node=$(command -v node || echo missing)"
            '';
          };
        }
      );
    };
}