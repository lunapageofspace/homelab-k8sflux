set script-interpreter := ['bash', '-euo', 'pipefail']
set shell := ['bash', '-euo', 'pipefail', '-c']

set export
controller := `talosctl config info -o yaml | yq -e '.endpoints[0]'`
nodes := `talosctl config info -o yaml | yq -e '.nodes | join (" ")'`
# Bootstrap runs with the cert-based admin kubeconfig (OIDC RBAC isn't applied yet).
# Kept out of the personal ./kubeconfig and gitignored so admin creds never get committed.
KUBECONFIG := justfile_dir() / "kubeconfig.admin"

[private]
default:
    just -l k8s bootstrap

[confirm('Bootstrap cluster? [y|N]')]
[doc('Bootstrap a Talos & Kubernetes cluster end-to-end')]
cluster: nodes k8s (kubeconfig "node") base apps kubeconfig

[private]
[script]
nodes:
    just log info "Running stage..." "stage" "$(basename "$0")"
    for n in {{ nodes }}; do
        if ! op=$(just --yes talos apply-node "$n" --insecure 2>&1); then
            if [[ "$op" == *"certificate required"* ]]; then
                just log info "Talos already configured, skipping apply of config" "stage" "$(basename "$0")" "node" "$n"
                continue
            fi
            just log fatal "Failed to apply Talos configuration" "stage" "$(basename "$0")" "node" "$n" "output" "$op"
        fi
    done

[private]
[script]
k8s:
    just log info "Running stage..." "stage" "$(basename "$0")"
    until op=$(talosctl -n "{{ controller }}" bootstrap 2>&1 || true) && [[ "$op" == *"AlreadyExists"* ]]; do
        just log info "Kubernetes bootstrap in progress. Retrying in 5 seconds..." "stage" "$(basename "$0")"
        sleep 5
    done

[private]
[script]
kubeconfig lb="cilium":
    just log info "Running stage..." "stage" "$(basename "$0")"
    if ! talosctl kubeconfig --nodes "{{ controller }}" --merge=false --force --force-context-name admin@internal "${KUBECONFIG}"; then
        just log fatal "Failed to fetch kubeconfig" "stage" "$(basename "$0")"
    fi
    if [[ "{{ lb }}" != "cilium" ]]; then
        if ! kubectl config set-cluster internal --server "https://{{ controller }}:6443"; then
            just log fatal "Failed to set kubectl cluster server address" "stage" "$(basename "$0")"
        fi
    fi

[private]
[script]
base: ready
    just log info "Running stage..." "stage" "$(basename "$0")"
    if ! kustomize build {{ source_directory() }}/kustomize/apps | just template - | kubectl apply --server-side --force-conflicts -f -; then
        just log fatal "Failed to apply base manifests" "stage" "$(basename "$0")" "file" "$f"
    fi
    if ! find {{ source_directory() }}/secrets/ -type f -exec sops -d {} \; | kubectl apply --server-side --force-conflicts -f -; then
        just log fatal "Failed to apply secrets manifests" "stage" "$(basename "$0")" "file" "$f"
    fi
    if ! helmfile -f "{{ source_directory() }}/helmfile/crds.yaml" --state-values-set clusterRoot="{{ source_directory() }}/.." template -q | yq -e 'select(.kind == "CustomResourceDefinition")' | kubectl apply --server-side --force-conflicts -f -; then
        just log fatal "Failed to apply base crds" "stage" "$(basename "$0")"
    fi

[private]
[script]
apps:
    just log info "Running stage..." "stage" "$(basename "$0")"
    if ! helmfile -f "{{ source_directory() }}/helmfile/apps.yaml" --state-values-set clusterRoot="{{ source_directory() }}/.." sync --hide-notes; then
        just log fatal "Failed to sync helmfile" "stage" "$(basename "$0")"
    fi

# Wait until nodes register as Ready=False. They only become Ready=True once the CNI is healthy.
[private]
[script]
ready:
    just log info "Running stage..." "stage" "$(basename "$0")"
    if ! kubectl wait nodes --for=condition=Ready=True --all --timeout=10s &>/dev/null; then
        until kubectl wait nodes --for=condition=Ready=False --all --timeout=10s &>/dev/null; do
            just log info "Nodes not available, waiting for nodes to be available. Retrying in 5 seconds..." "stage" "$(basename "$0")"
            sleep 5
        done
    fi

[doc('Configure OpenBAO for Kubernetes authentication')]
[script]
openbao:
    just log info "Running stage..." "stage" "$(basename "$0")"

    TOKEN="$(kubectl create token openbao-reviewer -n external-secrets --duration=87600h)"
    CA_CERT="$(talosctl cat /etc/kubernetes/pki/ca.crt)"

    # Set up token-reviewer jwt auth between the cluseter and bao
    bao auth enable kubernetes || true
    if ! bao write auth/kubernetes/config \
        kubernetes_host="https://k8s.zynthovian.xyz:6443" \
        kubernetes_ca_cert=@<(echo "$CA_CERT") \
        token_reviewer_jwt=@<(echo "$TOKEN"); then
            just log fatal "Failed to write OpenBAO Kubernetes auth config" "stage" "$(basename "$0")"
    fi

    # Add the role that eso uses to the auth config
    ESO_ROLE="$(kubectl -n external-secrets get deploy external-secrets -o jsonpath='{.spec.template.spec.serviceAccountName}')"
    if ! bao write auth/kubernetes/role/$ESO_ROLE \
        bound_service_account_names=$ESO_ROLE \
        bound_service_account_namespaces=$ESO_ROLE \
        policies=$ESO_ROLE-reader \
        ttl=1h; then
            just log fatal "Failed to write OpenBAO Kubernetes role" "stage" "$(basename "$0")"
    fi

    echo 'path "kubernetes/data/*" { capabilities = ["read"] }' \
        | bao policy write external-secrets-reader -