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
        # Override the default kubernetes-helm to use version 4.2.0
        k8shelm = pkgs.buildGoModule rec {
          pname = "kubernetes-helm";
          version = "4.2.0";
          src = pkgs.fetchFromGitHub {
            owner = "helm";
            repo = "helm";
            rev = "v${version}";
            #sha256 = pkgs.lib.fakeHash;
            sha256 = "sha256-Wyihzf7KpnVuIdp5lmjhB7uLAGgtmI0TXYl29uaVC5Y=";
          };
          doCheck = false;
          #vendorHash = pkgs.lib.fakeHash;
          vendorHash = "sha256-QTDC0v0BPE3FoK9AAq1n2jWxOE9gB9OsoY2wnpcCDUQ=";
          subPackages = [ "cmd/helm" ];
          meta = with pkgs.lib; {
            description = "The Kubernetes Package Manager";
            homepage = "https://helm.sh/";
            license = licenses.asl20;
            maintainers = with maintainers; [ ];  # optional
          };
        };
        kubectl-netshoot = pkgs.buildGoModule rec {
          pname = "kubectl-netshoot";
          version = "0.2.0";
          src = pkgs.fetchFromGitHub {
            owner = "nilic";
            repo = "kubectl-netshoot";
            rev = "v${version}";
            sha256 = "sha256-4D3cW1g9JWVLuw2xw8kv3ceS9Kg+p4Fu/fz3DCIZHMc=";
          };
          doCheck = false;
          #vendorHash = pkgs.lib.fakeHash;
          vendorHash = "sha256-x8Jvi+RX63wpyICI2GHqDTteV877evzfCxZDOnkBDWA=";
          subPackages = [ "." ];
          meta = with pkgs.lib; {
            description = "A kubectl plugin for network troubleshooting in Kubernetes clusters.";
            homepage = "https://github.com/nilic/kubectl-netshoot";
          };
        };
      in {
        devShells.default = pkgs.mkShell {
          name = "kubernetes-shell";

          buildInputs = with pkgs; [
            bitwarden-cli
            cilium-cli
            nfs-utils
            minijinja
            kustomize
            helmfile
            talosctl
            just-lsp
            k8shelm
            openbao
            helm-ls
            fluxcd
            yq-go
            kopia
            just
            sops
            vals
            k9s
            gum
            jq
          ] ++ [
            kubectl
            kubescape
            kubectl-cnpg
            kubectl-graph
            kubectl-images
            kubectl-explore
            kubectl-netshoot
            kubelogin-oidc
          ];

          shellHook = ''
            source <(talosctl completion zsh)
            source <(cilium completion zsh)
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