{ pkgs }:

let
  dotnet = import ../dotnet.nix { inherit pkgs; };
in
pkgs.buildDotnetModule {
  pname = "printscan-shared";
  version = "0.1.0";
  src = ./src;
  projectFile = "PrintScan.Shared.csproj";
  dotnet-sdk = dotnet.sdk;
  dotnet-runtime = dotnet.runtime;
  nugetDeps = ./deps.json;

  # Class library — no executable, just the DLL
  packNupkg = false;
  executables = [];
}
