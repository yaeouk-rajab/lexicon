#!/usr/bin/env bash
# Runs the built backend and frontend images together against a real Postgres
# (pgvector) and Redis: registers a user, uploads a document, asks a question
# about it through the frontend, then checks both shut down cleanly.
#
# usage: smoke-test.sh <backend-image> <frontend-image>
#
# Needs only Docker, with port 3000 free. No ANTHROPIC_API_KEY is set, so the
# backend answers with its stub model client: this proves ingestion, retrieval
# and the citation pipeline, not the quality of any answer. The containers are
# removed on exit, after their logs are printed.
set -euo pipefail

backend="${1:?backend image}"
frontend="${2:?frontend image}"
network=lexicon-smoke
url=http://localhost:3000
password=smoke-test-password-not-for-production
jwt_key="$(head -c 48 /dev/urandom | base64)" # throwaway, new on every run
work="$(mktemp -d)"
containers=(lexicon-smoke-backend lexicon-smoke-frontend)

cleanup() {
  for c in lexicon-smoke-db lexicon-smoke-redis "${containers[@]}"; do
    echo "--- $c logs"
    docker logs "$c" 2>&1 || true
  done
  docker rm -fv "${containers[@]}" lexicon-smoke-db lexicon-smoke-redis >/dev/null 2>&1 || true
  docker network rm "$network" >/dev/null 2>&1 || true
  rm -rf "$work"
}
trap cleanup EXIT

fail() {
  echo "::error::$1"
  exit 1
}

# wait_for <command...>: retries for up to two minutes.
wait_for() {
  for _ in $(seq 1 60); do
    if "$@" >/dev/null 2>&1; then return 0; fi
    sleep 2
  done
  return 1
}

docker network create "$network" >/dev/null
docker run -d --name lexicon-smoke-db --network "$network" --network-alias postgres \
  -e POSTGRES_USER=lexicon -e POSTGRES_PASSWORD=lexicon -e POSTGRES_DB=lexicon \
  mirror.gcr.io/pgvector/pgvector:pg16 >/dev/null
docker run -d --name lexicon-smoke-redis --network "$network" --network-alias redis \
  mirror.gcr.io/library/redis:7-alpine >/dev/null
# -h forces TCP: the image's temporary init server listens on a socket only.
wait_for docker exec lexicon-smoke-db pg_isready -q -h 127.0.0.1 -U lexicon ||
  fail "PostgreSQL never became ready"

# The backend applies its migrations when it starts.
docker run -d --name lexicon-smoke-backend --network "$network" --network-alias backend \
  -e DATABASE_ADMIN_URL=postgresql+psycopg://lexicon:lexicon@postgres:5432/lexicon \
  -e DATABASE_URL=postgresql+psycopg://lexicon_app:lexicon_app_smoke@postgres:5432/lexicon \
  -e APP_DB_ROLE=lexicon_app -e APP_DB_PASSWORD=lexicon_app_smoke \
  -e REDIS_URL=redis://redis:6379/0 -e "JWT_SECRET_KEY=$jwt_key" -e WEB_CONCURRENCY=2 \
  "$backend" >/dev/null
wait_for docker exec lexicon-smoke-backend python -c \
  "import urllib.request; urllib.request.urlopen('http://localhost:8000/ready')" ||
  fail "the backend never became ready"

# The backend address is set at run time, as a deployment would.
docker run -d --name lexicon-smoke-frontend --network "$network" -p 3000:3000 \
  -e BACKEND_URL=http://backend:8000 "$frontend" >/dev/null
wait_for curl -fsS "$url/api/health" || fail "the frontend never became ready"

# call <curl arguments...>: prints the body, then the status code on its own line.
call() {
  curl -sS -b "$work/cookies" -c "$work/cookies" -w '\n%{http_code}' "$@"
}
# expect <status> <response>: fails on another status, else prints the body.
expect() {
  [ "${2##*$'\n'}" = "$1" ] || fail "expected $1, got: $2" >&2
  printf '%s' "${2%$'\n'*}"
}
json=(-H 'Content-Type: application/json')

credentials="{\"username\":\"smoke\",\"password\":\"$password\"}"
expect 401 "$(call "$url/api/corpora")" >/dev/null
expect 201 "$(call "${json[@]}" --data "$credentials" "$url/api/auth/register")" >/dev/null
expect 401 "$(call "${json[@]}" --data '{"username":"smoke","password":"wrong-password"}' \
  "$url/api/auth/login")" >/dev/null
expect 200 "$(call "${json[@]}" --data "$credentials" "$url/api/auth/login")" >/dev/null

body="$(expect 201 "$(call "${json[@]}" --data '{"name":"Smoke test"}' "$url/api/corpora")")"
corpus="$(jq -r .id <<<"$body")"

# The backend skips sections shorter than 20 words.
cat >"$work/leave-policy.md" <<'DOC'
# Leave policy

Employees receive twenty five days of annual leave each year. Unused days may
be carried into the next year when a line manager approves it in writing.
DOC
expect 201 "$(call -F "file=@$work/leave-policy.md" "$url/api/corpora/$corpus/documents")" >/dev/null

body="$(expect 200 "$(call "${json[@]}" \
  --data '{"question":"Do employees receive twenty five days of annual leave?"}' \
  "$url/api/corpora/$corpus/query")")"
[ "$(jq -r .answered <<<"$body")" = true ] || fail "the question was not answered: $body"
[ "$(jq -r '.citations[0].source_filename' <<<"$body")" = leave-policy.md ] ||
  fail "the answer did not cite the uploaded document: $body"
echo "uploaded a document and got a cited answer through the frontend"

# expect_exit <container> <code>: stops it with SIGTERM and checks the exit code.
# A container that ignores the signal is killed and exits with 137 instead.
expect_exit() {
  docker stop --time 40 "$1" >/dev/null
  exit_code=$(docker inspect -f '{{.State.ExitCode}}' "$1")
  [ "$exit_code" = "$2" ] || fail "$1 exited with code $exit_code on SIGTERM"
}
# Next.js exits with 143 (128 + SIGTERM) on purpose after closing its server.
expect_exit lexicon-smoke-frontend 143
expect_exit lexicon-smoke-backend 0
