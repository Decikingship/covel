#!/usr/bin/env bash
set -Eeuo pipefail
umask 077

readonly repo=Decikingship/covel
readonly repo_url="https://github.com/$repo"
readonly api="https://api.github.com/repos/$repo/actions"
readonly branch_ref=refs/heads/production
readonly schema_10_tree=8c777f3b2dcb8ad0e9c3554bf9ee7d1af9ccaa5a
readonly deploy_dir="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
readonly source_dir="$deploy_dir/../source"
readonly env_file="$deploy_dir/.env"
readonly pending="$deploy_dir/.rollout-pending"
readonly failed_file="$deploy_dir/.rollout-attempt"
readonly trial_name=covel-production-rollout
readonly health_url=http://127.0.0.1:3001

git_cmd=(git -c credential.helper= -C "$source_dir")
compose_cmd=(docker compose --project-directory "$deploy_dir" --project-name covel-production
  --file "$deploy_dir/compose.yaml")
export GIT_TERMINAL_PROMPT=0
unset COVEL_IMAGE COVEL_DATA_VOLUME COVEL_SOURCE_REPOSITORY COVEL_SOURCE_COMMIT COVEL_MEDIA_TOKEN_SECRET

fail() { printf '%s\n' "$*" >&2; exit 1; }
compose() { local env=$1; shift; "${compose_cmd[@]}" --env-file "$env" "$@"; }
up() { compose "$1" up --detach --pull never --wait --wait-timeout 180 app; }

setting() {
  awk -v key="$2" 'index($0, key "=") == 1 { value = substr($0, length(key) + 2); count++ }
    END { if (count != 1 || value == "") exit 1; print value }' "$1"
}

github_json() {
  curl --fail --silent --show-error --proto '=https' --max-time 25 \
    --header 'Accept: application/vnd.github+json' \
    --header 'X-GitHub-Api-Version: 2022-11-28' "$1"
}

branch_tip() {
  local reply sha ref
  reply=$(timeout 25s "${git_cmd[@]}" ls-remote --refs "$repo_url.git" "$branch_ref") || return 1
  [[ -n $reply ]] || return 0
  read -r sha ref <<<"$reply"
  [[ $sha =~ ^[a-f0-9]{40}$ && $ref == "$branch_ref" ]] || return 1
  printf '%s\n' "$sha"
}

ci_run() {
  local sha=$1
  github_json "$api/workflows/covel-deploy.yml/runs?branch=production&status=success&head_sha=$sha&per_page=25" \
    | python3 -c '
import json, sys
repo, sha = sys.argv[1:]
for run in json.load(sys.stdin)["workflow_runs"]:
    if (run.get("head_branch") == "production" and run.get("head_sha") == sha
        and run.get("head_repository", {}).get("full_name", "").casefold() == repo.casefold()
        and run.get("status") == "completed" and run.get("conclusion") == "success"
        and run.get("event") in {"push", "workflow_dispatch"}
        and run.get("path") == ".github/workflows/covel-deploy.yml"
        and type(run.get("id")) is int and type(run.get("run_attempt")) is int):
        print(run["id"], run["run_attempt"])
        break
' "$repo" "$sha"
}

ci_smoke_passed() {
  github_json "$api/runs/$1/attempts/$2/jobs?per_page=100" | python3 -c '
import json, sys
sha = sys.argv[1]
for job in json.load(sys.stdin)["jobs"]:
    if (job.get("name") == "Build and smoke-test production commit" and job.get("head_sha") == sha
        and job.get("status") == "completed" and job.get("conclusion") == "success"
        and any(step.get("name") == "Verify SQLite health and the web page" and step.get("conclusion") == "success"
                for step in job.get("steps", []))):
        print("yes")
        break
' "$3"
}

check_health() {
  python3 -c '
import json, sys
repo, commit, version = sys.argv[1:]
health = json.load(sys.stdin)
deployment = health.get("deployment", {})
source = deployment.get("source", {})
data = health.get("storage", {}).get("data", {})
if not (health.get("status") == "ok" and deployment.get("form") == "personal"
        and source.get("repository") == repo and source.get("commit") == commit
        and health.get("version") and (not version or health["version"] == version)
        and data.get("backend") == "sqlite" and data.get("durable") is True):
    sys.exit("Covel health did not match the expected source, version and durable SQLite configuration.")
' "$repo_url" "$1" "${2-}"
}

check_live() {
  curl --noproxy '*' --max-time 15 --fail --silent --show-error "$health_url/api/health" \
    | check_health "$1" "${2-}" || return 1
  curl --noproxy '*' --max-time 15 --fail --silent --show-error --output /dev/null "$health_url/"
}

remove_trial() {
  local project
  if project=$(docker inspect --format '{{index .Config.Labels "com.docker.compose.project"}}' "$trial_name" 2>/dev/null); then
    [[ $project == covel-production ]] || return 1
    docker rm --force "$trial_name" >/dev/null || return 1
  fi
}

clear_pending() {
  local completed
  completed=$(mktemp -d "$deploy_dir/.rollout-complete-XXXXXXXX") || return 1
  mv -T -- "$pending" "$completed" || return 1
  rm -f -- "$completed/previous.env" "$completed/candidate.env" "$completed/restore.env" || return 1
  rmdir -- "$completed"
}

recover() {
  local previous_commit
  previous_commit=$(setting "$pending/previous.env" COVEL_SOURCE_COMMIT) || return 1
  remove_trial || return 1
  install -m 0600 -- "$pending/previous.env" "$pending/restore.env" || return 1
  mv -T -- "$pending/restore.env" "$env_file" || return 1
  up "$env_file" || return 1
  check_live "$previous_commit" || return 1
  clear_pending || return 1
  printf 'Previous Covel deployment verified at %s.\n' "$previous_commit"
}

build_dir=''
staging=''
finish() {
  local status=$?
  trap - EXIT
  if (( status != 0 )) && [[ -f $pending/previous.env ]]; then
    recover || printf 'Rollout recovery requires attention. Prior configuration is in %s/previous.env.\n' "$pending" >&2
  fi
  if [[ -n $build_dir ]]; then
    if [[ -e $build_dir/source/.git ]]; then "${git_cmd[@]}" worktree remove --force "$build_dir/source" || true; fi
    rm -f -- "$build_dir/Dockerfile.aliyun"
    rmdir -- "$build_dir" || true
  fi
  if [[ -n $staging ]]; then
    rm -f -- "$staging/previous.env" "$staging/candidate.env"
    rmdir -- "$staging" || true
  fi
  exit "$status"
}

[[ $# == 0 ]] || fail 'Run this script without arguments.'
exec 9>"$deploy_dir/.maintenance.lock"
if ! flock -n 9; then printf 'Covel maintenance already in progress.\n'; exit 0; fi
export COVEL_MAINTENANCE_FD=9
if [[ -d $pending ]]; then recover || fail 'Could not recover the previous deployment.'; exit 0; fi
trap finish EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

active=$(setting "$env_file" COVEL_SOURCE_COMMIT)
[[ $active =~ ^[a-f0-9]{40}$ ]] || fail 'The active source commit is invalid.'
[[ $(setting "$env_file" COVEL_SOURCE_REPOSITORY) == "$repo_url" ]] || fail 'Unexpected production repository.'
[[ $(setting "$env_file" COVEL_IMAGE) == "covel-production:$active" ]] || fail 'Unexpected production image.'
setting "$env_file" COVEL_DATA_VOLUME >/dev/null
target=$(branch_tip) || fail 'Could not resolve the production branch.'
if [[ -z $target || $target == "$active" ]]; then exit 0; fi
if [[ -f $failed_file && $(<"$failed_file") == "$target" ]]; then
  printf 'Rollout of %s requires review before retry.\n' "$target"
  exit 0
fi

run=$(ci_run "$target") || fail 'Could not verify the production CI run.'
if [[ -z $run ]]; then printf 'Waiting for production CI for %s.\n' "$target"; exit 0; fi
read -r run_id attempt <<<"$run"
smoke_passed=$(ci_smoke_passed "$run_id" "$attempt" "$target") || fail 'Could not verify the production smoke test.'
if [[ $smoke_passed != yes ]]; then printf 'Waiting for the required smoke test for %s.\n' "$target"; exit 0; fi

timeout 180s "${git_cmd[@]}" fetch --no-tags --depth=64 "$repo_url.git" "$branch_ref"
[[ $("${git_cmd[@]}" rev-parse FETCH_HEAD) == "$target" ]] || fail 'Production moved during fetch. Retry after CI completes for the new tip.'
"${git_cmd[@]}" merge-base --is-ancestor "$active" "$target" || fail 'Production history requires review. The active commit must be an ancestor of the candidate.'

# A reviewed store fingerprint is required on both releases before reusing a SQLite snapshot.
approved_tree=$schema_10_tree
if [[ -f $deploy_dir/reviewed-store-tree ]]; then approved_tree=$(<"$deploy_dir/reviewed-store-tree"); fi
[[ $approved_tree =~ ^[a-f0-9]{40}$ ]] || fail 'The reviewed store tree is invalid.'
for commit in "$active" "$target"; do
  [[ $("${git_cmd[@]}" rev-parse "$commit:packages/store/src") == "$approved_tree" ]] \
    || fail 'Covel storage code changed. Review schema compatibility and deploy this transition manually.'
done

build_dir=$(mktemp -d "$deploy_dir/../.build-XXXXXXXX")
checkout="$build_dir/source"
"${git_cmd[@]}" worktree add --quiet --detach "$checkout" "$target"
version=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["version"])' "$checkout/apps/server/package.json")
[[ $version =~ ^[0-9]+\.[0-9]+\.[0-9]+([-+][a-zA-Z0-9.+-]+)?$ ]] || fail 'The candidate app version is invalid.'
image="covel-production:$target"
if ! docker image inspect "$image" >/dev/null 2>&1; then
  dockerfile="$checkout/docker/Dockerfile"
  build_network=${COVEL_BUILD_NETWORK:-default}
  [[ $build_network == default || $build_network == host ]] || fail 'Unknown Docker build network.'
  if [[ ${COVEL_APK_MIRROR:-} == aliyun ]]; then
    grep -Fqx 'RUN apk add --no-cache libc6-compat libstdc++' "$dockerfile" || fail 'Review the updated Dockerfile before applying the Alpine mirror.'
    awk '$0 == "RUN apk add --no-cache libc6-compat libstdc++" {
      print "RUN sed -i s/dl-cdn.alpinelinux.org/mirrors.aliyun.com/g /etc/apk/repositories" }
      { print }' "$dockerfile" >"$build_dir/Dockerfile.aliyun"
    dockerfile="$build_dir/Dockerfile.aliyun"
  fi
  docker build --network "$build_network" --file "$dockerfile" --tag "$image" \
    --label "org.opencontainers.image.source=$repo_url" \
    --label "org.opencontainers.image.revision=$target" \
    --label "org.opencontainers.image.version=$version" "$checkout"
fi
[[ $(docker image inspect --format '{{index .Config.Labels "org.opencontainers.image.revision"}}' "$image") == "$target" ]] \
  || fail 'The candidate image label does not match its source commit.'
[[ $(branch_tip) == "$target" ]] || fail 'Production moved while the candidate was building.'
check_live "$active" || fail 'The existing production service must be healthy before rollout.'

stamp=$(date -u +%Y%m%dT%H%M%SZ)
new_volume="covel-production-sqlite-${target:0:12}-$stamp"
staging=$(mktemp -d "$deploy_dir/.rollout-XXXXXXXX")
install -m 0600 -- "$env_file" "$staging/previous.env"
awk -v image="$image" -v sha="$target" -v volume="$new_volume" '
  /^COVEL_IMAGE=/ { print "COVEL_IMAGE=" image; next }
  /^COVEL_SOURCE_COMMIT=/ { print "COVEL_SOURCE_COMMIT=" sha; next }
  /^COVEL_DATA_VOLUME=/ { print "COVEL_DATA_VOLUME=" volume; next }
  { print }' "$env_file" >"$staging/candidate.env"
printf '%s\n' "$target" >"$failed_file"
mv -T -- "$staging" "$pending"
staging=''
sync -f "$deploy_dir"

# Keep production stopped from the snapshot until promotion, so writes cannot diverge.
archive=$(bash "$deploy_dir/backup.sh" backup --keep-stopped)
bash "$deploy_dir/backup.sh" restore "$archive" "$new_volume"
candidate="$pending/candidate.env"
compose "$candidate" run --detach --no-deps --pull never --name "$trial_name" app >/dev/null
deadline=$((SECONDS + 180))
while [[ $(docker inspect --format '{{.State.Health.Status}}' "$trial_name") != healthy ]]; do
  (( SECONDS < deadline )) || fail 'The trial container did not become healthy.'
  sleep 3
done
docker exec "$trial_name" wget -qO- "$health_url/api/health" | check_health "$target" "$version"
docker exec "$trial_name" wget -qO /dev/null "$health_url/"
[[ $(branch_tip) == "$target" ]] || fail 'Production moved during the trial.'
docker stop --time 30 "$trial_name" >/dev/null
remove_trial || fail 'Could not remove the trial container.'

mv -T -- "$candidate" "$env_file"
up "$env_file"
check_live "$target" "$version"
install -m 0600 -- "$pending/previous.env" "$deploy_dir/.previous.env"
clear_pending
rm -f -- "$failed_file"
printf 'Deployed %s from successful CI run %s on volume %s.\n' "$target" "$run_id" "$new_volume"
