#!/usr/bin/env -S just --justfile

set shell := ['bash', '-euo', 'pipefail', '-c']

# Talos Recipes
[group: 'Kubernetes']
mod k8s "kubernetes"

# Talos Recipes
[group: 'Talos']
mod talos "talos"

[private]
default:
    just -l

[script]
netshoot pod namespace="default":
    kubectl debug -n "{{ namespace }}" -it "{{ pod }}" --image nicolaka/netshoot --custom=net-admin.json -- zsh

[script]
address namespace="default":
    echo "Deploying netshoot pods..." 2>&1
    kubectl apply --namespace "{{ namespace }}" -f netshoot.yaml > /dev/null 2>&1
    kubectl wait --namespace "{{ namespace }}" --for=condition=Ready pod/netshoot > /dev/null 2>&1
    kubectl wait --namespace "{{ namespace }}" --for=condition=Ready pod/netshoot-gateway > /dev/null 2>&1
    echo "Checking network addresses of the cluster..." 2>&1
    cat <<EOF | jq
        {
            "local": "$(kubectl exec -n {{ namespace }} netshoot -c netshoot -- curl -s ifconfig.io)",
            "gateway": "$(kubectl exec -n {{ namespace }} netshoot-gateway -c netshoot -- curl -s ifconfig.io)"
        }
    EOF
    echo "Removing netshoot pods..." 2>&1
    kubectl delete --namespace "{{ namespace }}" -f netshoot.yaml > /dev/null 2>&1 &

[script]
workspace-init:
    just workspace-init-install-routes
    just workspace-init-kopia

[script]
workspace-init-kopia:
    mkdir -p kopia
    sudo mount.nfs4 apollon.zynthovian.xyz:/srv/media/Archives/Kopia ./kopia -o vers=4.2
    export KOPIA_PASSWORD=$(kubectl get secret jellyfin-volsync-secret -n media -o jsonpath='{.data.KOPIA_PASSWORD}' | base64 -d)
    kopia repository connect filesystem --path=$(pwd)/kopia

[script]
workspace-init-install-routes:
    # Install routes for the vm testing environment
    sudo ip route add 10.250.0.0/16 via 192.168.122.2

[private]
log lvl msg *args:
    gum log -t rfc3339 -s -l "{{ lvl }}" "{{ msg }}" {{ args }}

[private]
template file *args:
    minijinja-cli "{{ file }}" {{ args }} | vals eval -f -