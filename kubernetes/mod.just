[group: 'kubernetes']
mod bootstrap "bootstrap"

[private]
default:
    just -l k8s

# reconcile flux resources with repository
[group: 'Flux']
[script]
reconcile:
    just log info "Annotating flux git repositories" "stage" "$(basename "$0")"
    kubectl get gitrepositories --all-namespaces --no-headers | awk '{print $1, $2}' \
        | xargs --max-procs=4 -l bash -c \
            'flux reconcile source git $1 -n $0'
    kubectl get kustomization --all-namespaces --no-headers | awk '{print $1, $2}' \
        | xargs --max-procs=4 -l bash -c \
            'kubectl -n $0 annotate kustomization/$1 reconcile.fluxcd.io/requestedAt="$(date +%s)" --field-manager=flux-client-side-apply --overwrite'

# archive the full contents of a persistent volume claim to a local tar.gz
[group: 'Storage']
[no-cd]
[script]
pvc-backup namespace pvc out=(namespace + "-" + pvc + "-" + datetime("%Y%m%d-%H%M%S") + ".tar.gz"):
    # RWO volumes can only attach where they're already mounted, so follow any running consumer
    node=$(kubectl -n {{ namespace }} get pods --field-selector=status.phase=Running -o json \
        | jq -r --arg pvc {{ pvc }} '[.items[] | select(any(.spec.volumes[]?; .persistentVolumeClaim.claimName == $pvc)) | .spec.nodeName][0] // ""')
    just log info "Archiving persistent volume" "pvc" "{{ namespace }}/{{ pvc }}" "node" "${node:-any}" "out" "{{ out }}"

    # `read` holds tar until kubectl has attached, so no output is lost before the stream opens
    echo | kubectl run "pvc-backup-$RANDOM" -n {{ namespace }} --rm -i --quiet --restart=Never --image busybox \
        --overrides="$(jq -n --arg node "$node" --arg pvc {{ pvc }} '{spec: {
            nodeName: $node,
            tolerations: [{operator: "Exists"}],
            containers: [{
                name: "oneshot",
                image: "busybox",
                command: ["sh", "-c", "read _; exec tar -C /data -czf - ."],
                stdin: true,
                stdinOnce: true,
                securityContext: {
                    runAsUser: 0,
                    runAsNonRoot: false,
                    allowPrivilegeEscalation: false,
                    capabilities: {drop: ["ALL"], add: ["DAC_READ_SEARCH"]},
                    seccompProfile: {type: "RuntimeDefault"}
                },
                volumeMounts: [{name: "data", mountPath: "/data", readOnly: true}]
            }],
            volumes: [{name: "data", persistentVolumeClaim: {claimName: $pvc, readOnly: true}}]
        }}')" > "{{ out }}" || { rm -f "{{ out }}"; exit 1; }

    gzip -t "{{ out }}"
    just log info "Archive complete" "out" "{{ out }}" "size" "$(du -h "{{ out }}" | cut -f1)"

# replace the full contents of a persistent volume claim with a local tar.gz
[group: 'Storage']
[no-cd]
[script]
pvc-overwrite namespace pvc archive:
    [[ -f "{{ archive }}" ]] || { just log error "Archive not found" "archive" "{{ archive }}"; exit 1; }
    gzip -t "{{ archive }}"

    # wiping a volume under a live app is never what you want, so require it to be idle
    users=$(kubectl -n {{ namespace }} get pods -o json \
        | jq -r --arg pvc {{ pvc }} '.items[] | select(.status.phase != "Succeeded" and .status.phase != "Failed")
            | select(any(.spec.volumes[]?; .persistentVolumeClaim.claimName == $pvc)) | .metadata.name')
    if [[ -n "$users" ]]; then
        just log error "PVC is in use; scale these down first" "pvc" "{{ namespace }}/{{ pvc }}" "pods" "$(echo $users)"
        exit 1
    fi

    gum confirm "Erase everything in {{ namespace }}/{{ pvc }} and replace it with {{ archive }}?" || exit 1
    just log info "Overwriting persistent volume" "pvc" "{{ namespace }}/{{ pvc }}" "archive" "{{ archive }}"

    kubectl run "pvc-overwrite-$RANDOM" -n {{ namespace }} --rm -i --quiet --restart=Never --image busybox \
        --overrides="$(jq -n --arg pvc {{ pvc }} '{spec: {
            tolerations: [{operator: "Exists"}],
            containers: [{
                name: "oneshot",
                image: "busybox",
                command: ["sh", "-ec", "find /data -mindepth 1 -maxdepth 1 -exec rm -rf {} +; tar -C /data -xzpf -; du -sh /data"],
                stdin: true,
                stdinOnce: true,
                securityContext: {
                    runAsUser: 0,
                    runAsNonRoot: false,
                    allowPrivilegeEscalation: false,
                    capabilities: {drop: ["ALL"], add: ["CHOWN", "DAC_OVERRIDE", "FOWNER", "FSETID"]},
                    seccompProfile: {type: "RuntimeDefault"}
                },
                volumeMounts: [{name: "data", mountPath: "/data"}]
            }],
            volumes: [{name: "data", persistentVolumeClaim: {claimName: $pvc}}]
        }}')" < "{{ archive }}"

    just log info "Overwrite complete" "pvc" "{{ namespace }}/{{ pvc }}"

# dump one database from a cloudnative-pg cluster to a local pg_dump custom-format archive
[group: 'Storage']
[no-cd]
[script]
cnpg-backup namespace cluster database out=(namespace + "-" + cluster + "-" + database + "-" + datetime("%Y%m%d-%H%M%S") + ".dump"):
    # exec into the primary as the postgres superuser over the local socket, so no credentials are needed
    primary=$(kubectl -n {{ namespace }} get clusters.postgresql.cnpg.io {{ cluster }} -o jsonpath='{.status.currentPrimary}')
    [[ -n "$primary" ]] || { just log error "Cluster has no primary" "cluster" "{{ namespace }}/{{ cluster }}"; exit 1; }

    # kubectl exec -i hangs if the remote command exits with stdin unread (pg_restore --list stops after the
    # table of contents), so drain whatever is left before exiting
    pod() { kubectl -n {{ namespace }} exec -i "$primary" -c postgres -- \
        sh -c '"$@"; rc=$?; cat > /dev/null; exit $rc' sh "$@"; }

    just log info "Dumping database" "cluster" "{{ namespace }}/{{ cluster }}" "pod" "$primary" "database" "{{ database }}" "out" "{{ out }}"

    kubectl -n {{ namespace }} exec "$primary" -c postgres -- \
        pg_dump --verbose --format=custom --dbname={{ quote(database) }} > "{{ out }}" || { rm -f "{{ out }}"; exit 1; }

    # pg_restore reads the table of contents, which fails on a truncated archive
    just log info "Verifying archive" "out" "{{ out }}" "size" "$(du -h "{{ out }}" | cut -f1)"
    pod pg_restore --list < "{{ out }}" > /dev/null
    just log info "Dump complete" "out" "{{ out }}" "size" "$(du -h "{{ out }}" | cut -f1)"

# drop one database in a cloudnative-pg cluster and recreate it from a pg_dump custom-format archive
[group: 'Storage']
[no-cd]
[script]
cnpg-overwrite namespace cluster database archive:
    [[ -f "{{ archive }}" ]] || { just log error "Archive not found" "archive" "{{ archive }}"; exit 1; }

    primary=$(kubectl -n {{ namespace }} get clusters.postgresql.cnpg.io {{ cluster }} -o jsonpath='{.status.currentPrimary}')
    [[ -n "$primary" ]] || { just log error "Cluster has no primary" "cluster" "{{ namespace }}/{{ cluster }}"; exit 1; }

    # kubectl exec -i hangs if the remote command exits with stdin unread (pg_restore --list stops after the
    # table of contents), so drain whatever is left before exiting
    pod() { kubectl -n {{ namespace }} exec -i "$primary" -c postgres -- \
        sh -c '"$@"; rc=$?; cat > /dev/null; exit $rc' sh "$@"; }

    just log info "Verifying archive" "archive" "{{ archive }}" "size" "$(du -h "{{ archive }}" | cut -f1)"
    pod pg_restore --list < "{{ archive }}" > /dev/null

    psql() { pod psql --dbname=postgres --no-psqlrc --quiet --tuples-only --no-align -v ON_ERROR_STOP=1 -v db={{ quote(database) }} "$@"; }

    # recreate with the current owner so the role cnpg manages keeps its database
    owner=$(psql <<< "SELECT pg_get_userbyid(datdba) FROM pg_database WHERE datname = :'db';")
    [[ -n "$owner" ]] || { just log error "Database does not exist" "cluster" "{{ namespace }}/{{ cluster }}" "database" "{{ database }}"; exit 1; }

    # dropping a database under a live app is never what you want, so require it to be idle
    clients=$(psql <<< "SELECT DISTINCT coalesce(nullif(application_name, ''), usename) FROM pg_stat_activity WHERE datname = :'db';")
    if [[ -n "$clients" ]]; then
        just log error "Database is in use; scale these down first" "database" "{{ database }}" "clients" "$(echo $clients)"
        exit 1
    fi

    gum confirm "Drop {{ database }} in {{ namespace }}/{{ cluster }} and replace it with {{ archive }}?" || exit 1
    just log info "Overwriting database" "cluster" "{{ namespace }}/{{ cluster }}" "pod" "$primary" "database" "{{ database }}" "owner" "$owner" "archive" "{{ archive }}"

    # DROP and CREATE DATABASE cannot run in a transaction, so psql autocommits each one
    psql -v owner="$owner" <<'SQL'
    DROP DATABASE :"db" WITH (FORCE);
    CREATE DATABASE :"db" OWNER :"owner";
    SQL

    pod pg_restore --verbose --dbname={{ quote(database) }} --single-transaction --exit-on-error < "{{ archive }}"
    just log info "Overwrite complete" "cluster" "{{ namespace }}/{{ cluster }}" "database" "{{ database }}"

# write a kubeconfig for ansible that can only read the ansible namespace
[group: 'Ansible']
[no-cd]
[script]
ansible-kubeconfig out="ansible.kubeconfig":
    server=$(kubectl config view --minify -o jsonpath='{.clusters[0].cluster.server}')
    if ! kubectl -n ansible get secret ansible-token &>/dev/null; then
        just log fatal "secret/ansible-token not found in namespace ansible; has flux reconciled kubernetes/apps/ansible?"
    fi
    until token=$(kubectl -n ansible get secret ansible-token -o jsonpath='{.data.token}' 2>/dev/null) && [[ -n "$token" ]]; do
        just log info "Waiting for ansible-token to be populated. Retrying in 5 seconds..."
        sleep 5
    done
    ca=$(kubectl -n ansible get secret ansible-token -o jsonpath='{.data.ca\.crt}')

    umask 077
    cat > "{{ out }}" <<KUBECONFIG
    apiVersion: v1
    kind: Config
    clusters:
      - name: internal
        cluster:
          server: ${server}
          certificate-authority-data: ${ca}
    users:
      - name: ansible
        user:
          token: $(echo "$token" | base64 -d)
    contexts:
      - name: ansible@internal
        context:
          cluster: internal
          user: ansible
          namespace: ansible
    current-context: ansible@internal
    KUBECONFIG
    just log info "Wrote kubeconfig" "out" "{{ out }}" "server" "$server"