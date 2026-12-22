{
  description = "Current Av1an toolchain with current FFmpeg and AV1 encoders";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixos-unstable";
    av1an-src = {
      url = "github:rust-av/Av1an/v0.6.0";
      flake = false;
    };
  };

  outputs = { nixpkgs, av1an-src, ... }:
    let
      systems = [ "x86_64-linux" "aarch64-linux" ];
      forAllSystems = nixpkgs.lib.genAttrs systems;
    in {
      packages = forAllSystems (system:
        let
          pkgs = import nixpkgs { inherit system; };
          inherit (pkgs) lib;
          svt-av1 = pkgs.svt-av1.overrideAttrs {
            version = "4.3.1";
            src = pkgs.fetchFromGitHub {
              owner = "AOMediaCodec";
              repo = "SVT-AV1";
              rev = "462771f87694e959cc1d3f9addde23d7015662e3";
              hash = "sha256-3Z23LtZNgyimaYGgXQVDrNVNPNSWgZ8fWEsBZuoCSgs=";
            };
          };
          ffmpeg = (pkgs.ffmpeg-full.override {
            version = "9.0.3";
            source = pkgs.fetchurl {
              url = "https://ffmpeg.org/releases/ffmpeg-9.0.3.tar.xz";
              hash = "sha256-ypZIs63ZH1mK6P7N3cGNjlitwhDv/yL9FKPtOWZKp9o=";
            };
            inherit svt-av1;
          }).overrideAttrs (old: {
            patches = builtins.filter
              (patch: !(lib.hasSuffix "openapv-1.1-compat.patch" (toString patch)))
              old.patches;
          });
          av1an-unwrapped = pkgs.rustPlatform.buildRustPackage {
            pname = "av1an";
            version = "0.6.0";
            src = av1an-src;
            cargoHash = "sha256-YMLkoG8RFUpUPqmZKOCWymUxmejEzU+3hslclOYMfes=";

            nativeBuildInputs = [
              pkgs.nasm
              pkgs.pkg-config
              pkgs.rustPlatform.bindgenHook
            ];
            buildInputs = [
              ffmpeg
              pkgs.libgit2
              pkgs.vapoursynth
            ];
            doCheck = false;
          };
          av1an = pkgs.symlinkJoin {
            pname = "av1an-current";
            version = av1an-unwrapped.version;
            paths = [ av1an-unwrapped ];
            nativeBuildInputs = [ pkgs.makeBinaryWrapper ];
            postBuild = ''
              mkdir -p $out/etc/vapoursynth
              printf '%s\n' \
                'SystemPluginDir=${pkgs.vapoursynth-bestsource}/lib/vapoursynth' \
                > $out/etc/vapoursynth/vapoursynth.conf
              wrapProgram $out/bin/av1an \
                --prefix LD_LIBRARY_PATH : ${pkgs.vapoursynth}/lib \
                --prefix PATH : ${lib.makeBinPath [
                  ffmpeg
                  pkgs.libaom
                  svt-av1
                  pkgs.libvmaf
                  pkgs.mkvtoolnix-cli
                  pkgs.vapoursynth
                  pkgs.vapoursynth-bestsource
                ]} \
                --prefix PYTHONPATH : ${pkgs.vapoursynth}/${pkgs.vapoursynth.python3.sitePackages} \
                --set XDG_CONFIG_HOME $out/etc
            '';
          };
        in {
          default = av1an;
          av1an = av1an;
        });
    };
}
