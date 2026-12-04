#!/usr/bin/env bash
set -euo pipefail

reference='ghcr.io/chronoaiproject/nyxid/backend@sha256:7a46e884d2e45361f4fe6649b6587b07dba24f5227b445932cb62a6d3c8507df'
candidate='ghcr.io/chronoaiproject/nyxid/backend@sha256:5538d842046f85df2414c35a9a68e99e545221f845f82e6cdfd6c752b21c51d5'
mongo_image='mongo:8.0@sha256:4968f22d0c6c10ef29952f3e807f62872ba22b3312f25803564fbfc08255efc2'
mongo=issue-2839-mongo
old=issue-2839-reference
new=issue-2839-dev
fixture_dir="$(cd "$(dirname "$0")" && pwd -P)"
[[ "$(uname -m)" == x86_64 ]]
docker version --format '{{.Server.Os}}/{{.Server.Arch}}'
available_kib="$(df -Pk "${RUNNER_TEMP:?}" | awk 'END {print $4}')"
[[ "$available_kib" =~ ^[0-9]+$ && "$available_kib" -ge $((8 * 1024 * 1024)) ]]
scratch="$(mktemp -d "$RUNNER_TEMP/issue-2839.XXXXXX")"
cleanup() {
    docker rm --force --volumes "$new" "$old" "$mongo" >/dev/null 2>&1 || true
    rm -rf -- "$scratch"
}
trap cleanup EXIT

docker pull --platform linux/amd64 "$mongo_image"
for image in "$reference" "$candidate"; do
    docker pull --platform linux/amd64 "$image"
    docker image inspect --format '{{.Os}}/{{.Architecture}} {{index .RepoDigests 0}}' "$image"
done
python3 -m venv "$scratch/venv"
"$scratch/venv/bin/pip" install --disable-pip-version-check 'pymongo==4.15.5'
openssl genpkey -algorithm RSA -pkeyopt rsa_keygen_bits:3072 -out "$scratch/private.pem" 2>/dev/null
openssl pkey -in "$scratch/private.pem" -pubout -out "$scratch/public.pem"
openssl genpkey -algorithm EC -pkeyopt ec_paramgen_curve:P-256 -out "$scratch/apple.p8"
chmod 0444 "$scratch/private.pem" "$scratch/public.pem" "$scratch/apple.p8"

docker run --detach --name "$mongo" --network none --memory 1g \
    --tmpfs /data/db:rw,nosuid,nodev,size=512m \
    --env GLIBC_TUNABLES=glibc.pthread.rseq=1 "$mongo_image" \
    --replSet issue2839 --bind_ip 127.0.0.1 --wiredTigerCacheSizeGB 0.25 \
    --setParameter minSnapshotHistoryWindowInSeconds=0 >/dev/null

wait_for() {
    local description="$1"
    shift
    for attempt in {1..60}; do
        if "$@" >/dev/null 2>&1; then return 0; fi
        sleep 1
    done
    printf 'Timed out waiting for %s\n' "$description" >&2
    return 1
}
mongo_ready() {
    docker exec "$mongo" mongosh --quiet --eval 'quit(db.hello().isWritablePrimary ? 0 : 1)'
}
wait_for 'MongoDB ping' docker exec "$mongo" mongosh --quiet --eval 'db.adminCommand({ping:1})'
docker exec "$mongo" mongosh --quiet --eval \
    'rs.initiate({_id:"issue2839",members:[{_id:0,host:"127.0.0.1:27017"}]})'
wait_for 'MongoDB primary' mongo_ready

mongo_uri='mongodb://127.0.0.1:27017/acceptance_mixed?replicaSet=issue2839&directConnection=true'
printf 'ENCRYPTION_KEY=%s\n' "$(openssl rand -hex 32)" > "$scratch/backend.env"
chmod 0600 "$scratch/backend.env"
start_backend() {
    local name="$1" image="$2" port="$3" internal_port="$4"
    docker run --detach --name "$name" --network "container:$mongo" --memory 2g \
        --env-file "$scratch/backend.env" \
        --env ENVIRONMENT=development --env AUTO_VERIFY_EMAIL=true --env EMAIL_AUTH_ENABLED=true \
        --env CHAIN_VERIFY_INTERVAL_SECS=0 \
        --env BASE_URL=https://api.synthetic.test \
        --env FRONTEND_URL=https://frontend.synthetic.test \
        --env 'GOOGLE_CLIENT_ID=qa-client' --env 'GOOGLE_CLIENT_SECRET=synthetic' \
        --env 'GITHUB_CLIENT_ID=qa-client' --env 'GITHUB_CLIENT_SECRET=synthetic' \
        --env 'APPLE_CLIENT_ID=qa-client' --env 'APPLE_TEAM_ID=FIXTURE123' \
        --env 'APPLE_KEY_ID=FIXTURE123' --env 'APPLE_PRIVATE_KEY_PATH=/fixture/apple.p8' \
        --env JWT_PRIVATE_KEY_PATH=/fixture/private.pem --env JWT_PUBLIC_KEY_PATH=/fixture/public.pem \
        --env "DATABASE_URL=$mongo_uri" --env "PORT=$port" \
        --env "INTERNAL_BIND_ADDR=127.0.0.1:$internal_port" \
        --mount "type=bind,source=$scratch/private.pem,target=/fixture/private.pem,readonly" \
        --mount "type=bind,source=$scratch/public.pem,target=/fixture/public.pem,readonly" \
        --mount "type=bind,source=$scratch/apple.p8,target=/fixture/apple.p8,readonly" \
        "$image" >/dev/null
    if ! wait_for "$name readiness" docker exec "$name" curl -fsS "http://127.0.0.1:$port/ready"; then
        docker inspect --format '{{.State.Status}} {{.State.ExitCode}} {{.State.OOMKilled}}' "$name"
        return 1
    fi
    docker exec "$name" sh -c 'printf "Serving source %s\n" "$NYXID_GIT_HASH"'
}
start_backend "$old" "$reference" 29142 29152
start_backend "$new" "$candidate" 29141 29151

mongo_pid="$(docker inspect --format '{{.State.Pid}}' "$mongo")"
[[ "$mongo_pid" -gt 1 ]]
run_fixture() {
    local script="$1"
    shift
    sudo --non-interactive nsenter --target "$mongo_pid" --net \
        --setgid "$(id -g)" --setuid "$(id -u)" -- \
        "$scratch/venv/bin/python" "$fixture_dir/$script" "$@"
}
result=0
run_fixture mixed-sessions.py 29142 29141 "$mongo_uri" || result=1
run_fixture social-cancellation.py --mobile-pkce 29142 29141 || result=1
exit "$result"
