{ pkgs }:

pkgs.remmina.overrideAttrs {
  version = "1.4.43";
  src = pkgs.fetchFromGitLab {
    owner = "Remmina";
    repo = "Remmina";
    rev = "v1.4.43";
    hash = "sha256-7nY2NhlWp+4FTTmeam1B+sotqis0lSwhozSC8I14aMI=";
  };

  # nixpkgs patches target its own source release. In particular, its
  # Darwin Wayland guard patches a macro introduced in 1.4.44.
  patches = [];
}
