{
  description = "homelab-k8sflux development environment";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixpkgs-unstable";
    flake-utils.url = "github:numtide/flake-utils";
    dotfiles.url = "github:lunapageofspace/NixOS";
  };

  outputs = { self, nixpkgs, flake-utils, dotfiles }:
    (flake-utils.lib.eachDefaultSystem (system:
      let
        pkgs = import nixpkgs {
          inherit system;
        };
        # Nix's glibc can't reach the host's SSSD NSS, so cgo user lookups fail
        # for AD users. Pure-Go os/user falls back to $USER/$HOME instead.
        k9s = pkgs.k9s.overrideAttrs (old: {
          tags = (old.tags or [ ]) ++ [ "osusergo" ];
        });
      in {
        devShells.default = pkgs.mkShell {
          name = "kubernetes-shell";

          packages = with pkgs; [
            minijinja
            helmfile
            talosctl
            cilium-cli
            just
            just-lsp
            fluxcd
            sops
            openbao
            vals
            gum
            jq
            yq-go
            k9s
            hubble
            krew
            kubectl
            helm-ls
            kubescape
            kustomize
            kubectl-cnpg
            kubectl-graph
            kubelogin-oidc
            kubernetes-helm
          ];

          shellHook = ''
            export TZ="America/Detroit"
            export TZDIR="${pkgs.tzdata}/share/zoneinfo"
            export PATH="$HOME/.krew/bin:$PATH"
            echo "Ready!"
          '';
        };

      }
    )) // {
      # Built and activated inside the devcontainer image (see
      # .devcontainer/Dockerfile) for hosts with no Nix installed. On a
      # NixOS host, don't use this — that system's own home-manager module
      # already applies; just `nix develop`/direnv into this repo's devShell
      # atop it instead.
      homeConfigurations.container = dotfiles.homeConfigurations.elliana-shell;
    };
}