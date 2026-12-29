#!/usr/bin/bash
# Run only in the disposable guest created by zipline-vm.sh --pitcher.
# No host .env, credentials or working tree. Never modify the project's Dockerfiles.
set -euo pipefail
[[ -f source.tar && -x /usr/bin/dockerd ]]
compose() { docker compose -p pitcher "$@"; }
health() {
    curl -fsS --retry 8 --retry-all-errors --retry-max-time 60 \
        http://127.0.0.1:3000/api/trpc/meta.health | grep '"status":"ok"' >/dev/null
}
if [[ $1 == reopen ]]; then
    cd pitcher
    compose up --no-deps --pull never --no-build --wait db mock-base-api nextjs
    [[ $(compose exec -T db psql -U postgres -d probable-pitcher -Atc 'select count(*) from pitcher') == "$(<../rows)" ]]
    health
    exit
fi
mkdir pitcher
tar xf source.tar -C pitcher
cd pitcher
cat >.env <<'ENV'
AUTH_GOOGLE_ID=fake
AUTH_GOOGLE_SECRET=fake
AUTH_APPLE_BUNDLE_ID=org.example.test
AUTH_APPLE_SERVICE_ID=org.example.test
AUTH_APPLE_SECRET=fake
BETTER_AUTH_SECRET=not-a-real-secret-fixture-for-tests-only-123456
BETTER_AUTH_URL=http://localhost:3000
BETTER_AUTH_PRODUCTION_URL=http://localhost:3000
NEXT_PUBLIC_IOS_APP_STORE_ID=123456
NEXT_PUBLIC_ANDROID_PACKAGE_NAME=org.example.test
NEXT_PUBLIC_POSTHOG_API_KEY=fake
ENV
# Exercise the unmodified Dockerfiles through Compose. Serialize the heavy
# build stages on the bounded guest, and reuse the Next builder for hot reload.
compose pull db mock-base-api
for service in migrate ingest integration nextjs; do compose build "$service"; done
docker build --target builder -t pitcher-dev -f apps/nextjs/Dockerfile .
compose up -d --no-build --pull never integration
compose wait integration || { compose logs --tail=50 integration; exit 1; }
compose logs --tail=12 integration
health
compose exec -T db psql -U postgres -d probable-pitcher -Atc 'select count(*) from pitcher' >../rows
[[ $(<../rows) -gt 0 ]]
# Prove a guest edit invalidates a running Next development server, not just
# that the production image answers a health request.
route=apps/nextjs/src/app/api/zipline
mkdir -p "$route"
echo 'export function GET(){return Response.json({value:1})}' >"$route/route.ts"
docker run -d --name hot -p 127.0.0.1:3012:3000 --network pitcher_probablenet \
    -v "$PWD/apps/nextjs/src:/probable-pitcher/apps/nextjs/src" --env-file .env \
    -e NEXT_TELEMETRY_DISABLED=1 \
    -e DATABASE_URL=postgres://postgres:password@db:5432/probable-pitcher \
    -w /probable-pitcher/apps/nextjs pitcher-dev /probable-pitcher/node_modules/.bin/next dev -H 0.0.0.0
for value in 1 2; do
    echo "export function GET(){return Response.json({value:$value})}" >"$route/route.ts"
    for _ in {1..30}; do
        result=$(curl -fs --max-time 10 http://127.0.0.1:3012/api/zipline || :)
        [[ $result == "{\"value\":$value}" ]] && break
        sleep 1
    done
    [[ $result == "{\"value\":$value}" ]] || { docker logs --tail=30 hot; exit 1; }
done
docker rm -f hot
df -h /
