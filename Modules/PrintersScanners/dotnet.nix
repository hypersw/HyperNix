{ pkgs }:
let
  # The ARM64 source bootstrap in nixos-unstable 23bf328 omits the
  # stage0 SDK files. Use Nixpkgs' packaged upstream releases on ARM64.
  useBinary = pkgs.stdenv.hostPlatform.isAarch64 && pkgs.stdenv.hostPlatform.isLinux;
  dotnet = pkgs.dotnetCorePackages;
in
{
  sdk = if useBinary then dotnet.sdk_10_0-bin else pkgs.dotnet-sdk_10;
  runtime = if useBinary then dotnet.runtime_10_0-bin else pkgs.dotnet-runtime_10;
  aspnetcore = if useBinary then dotnet.aspnetcore_10_0-bin else pkgs.dotnet-aspnetcore_10;
}
