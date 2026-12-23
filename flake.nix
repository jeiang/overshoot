{
  description = "overshoot";

  inputs.nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";

  outputs =
    { self, nixpkgs }:
    let
      forAllSystems = nixpkgs.lib.genAttrs [
        "aarch64-darwin"
        "x86_64-darwin"
        "aarch64-linux"
        "x86_64-linux"
      ];
    in
    {
      devShells = forAllSystems (
        system:
        let
          pkgs = nixpkgs.legacyPackages.${system};
          # The nixpkgs xcodegen is in no Darwin binary cache and takes minutes to compile.
          xcodegen = pkgs.stdenvNoCC.mkDerivation {
            pname = "xcodegen";
            version = "2.44.1";
            src = pkgs.fetchzip {
              url = "https://github.com/yonaskolb/XcodeGen/releases/download/2.44.1/xcodegen.zip";
              hash = "sha256-NUc7/fmnGhoJxaMKiaTiGhv2aQtpInXFeyB2SWLXd2s=";
            };
            installPhase = "mkdir $out && cp -r bin share $out";
            # Stripping would break the code signature.
            dontFixup = true;
          };
        in
        {
          # mkShellNoCC: mkShell exports SDKROOT/DEVELOPER_DIR for the nixpkgs Apple SDK,
          # which breaks xcodebuild and Zig's SDK detection.
          default = pkgs.mkShellNoCC {
            packages = [
              pkgs.zig_0_17
              xcodegen
            ];
            # Zig treats a set NIX_CFLAGS_COMPILE as a Nix build and skips macOS SDK
            # detection, so framework links (ImageIO for overshoot-cli) fail.
            shellHook = "unset NIX_CFLAGS_COMPILE";
          };
        }
      );
    };
}
