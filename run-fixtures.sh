#!/usr/bin/env bash
set -euo pipefail

reference=dbda4e328967970708cd64b334b1f95b2aea24eb
candidate=85cd6438101c7d006de7c57a92beec7e8342577e
original=f7f105acc993a71f7592f236a26c730675e5b460
service=backend/src/services/social_token_exchange_service.rs
fixture=backend/src/services/social_token_exchange_service/tests/provider_paths.rs
suite=services::social_token_exchange_service::tests::provider_paths::provider_paths_through_oauth_token

if [[ $# != 4 ]]; then
    echo 'Usage: bash run-fixtures.sh --preflight|--run REFERENCE CANDIDATE LOGS' >&2
    exit 2
fi
mode="$1"
old="$(cd "$2" && pwd -P)"
new="$(cd "$3" && pwd -P)"
logs="$4"
[[ "$(git -C "$old" rev-parse HEAD)" == "$reference" ]]
[[ "$(git -C "$new" rev-parse HEAD)" == "$candidate" ]]
git -C "$new" cat-file -e "$original^{commit}"
[[ "$(git -C "$new" rev-parse "$original:$fixture")" == "$(git -C "$new" rev-parse "$candidate:$fixture")" ]]
git -C "$new" merge-base --is-ancestor "$original" "$candidate"
git -C "$old" show "$reference:$service" | python3 -c 'import sys; assert sys.stdin.read().count("#[cfg(test)]\nmod tests {\n") == 1'
git -C "$new" show "$candidate:$service" | python3 -c 'import sys; assert "#[cfg(test)]\nmod tests {\n    mod provider_paths;" in sys.stdin.read()'
printf 'Reference %s\nCandidate %s\nOriginal fixture %s:%s\n' "$reference" "$candidate" "$original" "$fixture"
if [[ "$mode" == --preflight ]]; then
    exit 0
fi
[[ "$mode" == --run ]]

export NYXID_TEST_DATABASE_URL
python3 - <<'PY'
import os
from urllib.parse import parse_qs, urlsplit

uri = urlsplit(os.environ["NYXID_TEST_DATABASE_URL"])
options = parse_qs(uri.query)
if not (uri.scheme == "mongodb" and uri.netloc == f"127.0.0.1:{uri.port}"
        and uri.port and uri.path in ("", "/") and not uri.fragment
        and set(options) == {"replicaSet", "directConnection"}
        and len(options["replicaSet"]) == 1 and options["directConnection"] == ["true"]):
    raise SystemExit("Use a credential-free disposable MongoDB replica set at 127.0.0.1")
PY
mkdir -p "$logs"
logs="$(cd "$logs" && pwd -P)"
export CARGO_TARGET_DIR="${CARGO_TARGET_DIR:-$logs/target}"
export CARGO_INCREMENTAL=0 CARGO_PROFILE_TEST_DEBUG=0 RUST_MIN_STACK=8388608

run() {
    local source="$1" name="$2" filter="$3"; shift 3
    (
        cd "$source"
        set -x
        cargo test --locked -p nyxid --bin nyxid-server -j "${NYXID_CARGO_JOBS:-2}" "$filter" -- --test-threads=1 "$@"
    ) 2>&1 | tee "$logs/$name.log" || return
    grep -Eq 'test result: ok\. [1-9][0-9]* passed; 0 failed;' "$logs/$name.log"
}

# The reference checkout is disposable. Restore it on an ordinary exit or failure.
[[ ! -e "$old/$fixture" ]]
git -C "$old" diff --quiet HEAD -- "$service"
trap 'git -C "$old" show "$reference:$service" > "$old/$service"; rm -f "$old/$fixture"' EXIT
mkdir -p "$old/$(dirname "$fixture")"
git -C "$new" show "$original:$fixture" > "$old/$fixture"
python3 - "$old/$service" <<'PY'
import sys
from pathlib import Path

service = Path(sys.argv[1])
anchor = "#[cfg(test)]\nmod tests {\n"
source = service.read_text()
assert source.count(anchor) == 1
service.write_text(source.replace(anchor, anchor + "    mod provider_paths;\n", 1))
PY

# Continue through independent suite groups, preserving a failing exit status.
failed=0
for side in candidate reference; do
    if [[ "$side" == reference ]]; then source="$old"; else source="$new"; fi
    run "$source" "$side-provider" "$suite" --exact || failed=1
    run "$source" "$side-social-handler" handlers::social_auth:: || failed=1
    run "$source" "$side-account-bind" services::social_auth_service:: || failed=1
    run "$source" "$side-mfa-http" recovery_redemption_over_http_has_exactly_one_winner_across_app_states || failed=1
done
exit "$failed"
