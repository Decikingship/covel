#!/usr/bin/env bash
set -Eeuo pipefail
umask 077

usage() {
  printf 'Usage: bash %s backup | restore BACKUP.tar.gz NEW_VOLUME\n' "${0##*/}" >&2
  exit 2
}

fail() {
  printf '%s\n' "$*" >&2
  exit 1
}

keep_stopped=false
case ${1-} in
  backup)
    if [[ $# == 2 && $2 == --keep-stopped && ${COVEL_MAINTENANCE_FD:-} == 9 ]]; then
      keep_stopped=true
    else
      [[ $# == 1 ]] || usage
    fi
    ;;
  restore) [[ $# == 3 ]] || usage ;;
  *) usage ;;
esac

deployment_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
compose=(docker compose --project-directory "$deployment_dir" --project-name covel-production
  --env-file "$deployment_dir/.env" --file "$deployment_dir/compose.yaml")

lock_file="$deployment_dir/.maintenance.lock"
if [[ ${COVEL_MAINTENANCE_FD:-} == 9 ]]; then
  [[ /proc/$$/fd/9 -ef $lock_file ]] || fail 'The inherited maintenance lock is invalid.'
else
  exec 9>"$lock_file"
fi
flock -n 9 || fail 'Another Covel maintenance operation holds the lock.'

restart_container=''
staging=''
cleanup() {
  local status=$?
  if [[ -n $restart_container ]]; then
    if ! docker start "$restart_container" >&2; then
      printf 'Covel restart failed. Start container %s after resolving the Docker error.\n' "$restart_container" >&2
    fi
  fi
  if [[ -n $staging ]]; then
    rm -f -- "$staging/appdata.tar.gz" "$staging/appdata.tar.gz.sha256" "$staging/image.txt"
    rmdir -- "$staging"
  fi
  return "$status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

if [[ $1 == backup ]]; then
  container=$("${compose[@]}" ps --all --quiet app)
  [[ -n $container && $container != *$'\n'* ]] || fail 'Exactly one Covel app container is required.'
  container=$(docker inspect --format '{{.Id}}' "$container")
  image=$(docker inspect --format '{{.Image}}' "$container")
  image_tag=$(docker inspect --format '{{.Config.Image}}' "$container")
  volume=$(docker inspect --format '{{range .Mounts}}{{if and (eq .Type "volume") (eq .Destination "/home/node/.covel")}}{{.Name}}{{end}}{{end}}' "$container")
  [[ -n $volume ]] || fail 'The Covel container has no named appdata volume.'
  docker volume inspect "$volume" >/dev/null

  backup_dir="$deployment_dir/backups"
  [[ ! -L $backup_dir ]] || fail 'The backups directory must be a real local directory.'
  mkdir -p -- "$backup_dir"
  chmod 700 -- "$backup_dir"
  stamp=$(date -u +%Y%m%dT%H%M%SZ)
  staging=$(mktemp -d "$backup_dir/.${stamp}-XXXXXXXX")
  archive="$staging/appdata.tar.gz"

  # Stop the only writer so SQLite, its WAL, and media are captured together.
  writers=$(docker ps --no-trunc --quiet --filter "volume=$volume")
  [[ -z $writers || $writers == "$container" ]] || fail 'Another running container mounts the Covel data volume.'
  if [[ $(docker inspect --format '{{.State.Running}}' "$container") == true ]]; then
    restart_container=$container
    docker stop --time 30 "$container" >&2
    [[ $(docker inspect --format '{{.State.ExitCode}}' "$container") != 137 ]] || fail 'Covel did not shut down gracefully. Retry after active jobs finish.'
  fi

  docker run --rm --pull never --network none --read-only --user 0:0 \
    --mount "type=volume,src=$volume,dst=/covel,readonly,volume-nocopy" \
    --entrypoint /bin/tar "$image" -czf - -C /covel . >"$archive"

  # Restart before checking or hashing the archive to keep downtime brief.
  if ! $keep_stopped && [[ -n $restart_container ]] && docker start "$restart_container" >&2; then
    restart_container=''
  fi

  tar -tzf "$archive" >/dev/null
  (cd -- "$staging" && sha256sum appdata.tar.gz >appdata.tar.gz.sha256)
  printf 'created_utc=%s\ncontainer_image=%s\nimage_id=%s\ndata_volume=%s\n' \
    "$stamp" "$image_tag" "$image" "$volume" >"$staging/image.txt"
  completed="$backup_dir/${staging##*/.}"
  mv -T -- "$staging" "$completed"
  staging=''
  if $keep_stopped; then
    restart_container=''
  fi
  printf '%s\n' "$completed/appdata.tar.gz"
  [[ -z $restart_container ]] || fail 'Backup saved. Covel restart failed and will be retried.'
  exit 0
fi

archive=$2
new_volume=$3
[[ $new_volume =~ ^[a-zA-Z0-9][a-zA-Z0-9_.-]+$ ]] || fail 'Provide a valid Docker volume name.'
[[ -f $archive && -f $archive.sha256 ]] || fail 'Both the archive and its .sha256 file are required.'
read -r expected_hash _ <"$archive.sha256"
[[ $expected_hash =~ ^[0-9a-f]{64}$ ]] || fail 'Invalid backup checksum file.'
archive_hash=$(sha256sum <"$archive")
[[ ${archive_hash%% *} == "$expected_hash" ]] || fail 'Backup checksum mismatch.'
tar -tzf "$archive" >/dev/null

if docker volume inspect "$new_volume" >/dev/null 2>&1; then
  fail 'The requested restore volume already exists. Choose a new volume name.'
fi
image=$("${compose[@]}" config --images)
[[ -n $image && $image != *$'\n'* ]] || fail 'Exactly one configured Covel image is required.'
image=$(docker image inspect --format '{{.Id}}' "$image")

# Verify ownership of the newly created volume even if another process raced to create it.
read -r restore_id </proc/sys/kernel/random/uuid
docker volume create --label "io.covel.restore-id=$restore_id" "$new_volume" >/dev/null
[[ $(docker volume inspect --format '{{index .Labels "io.covel.restore-id"}}' "$new_volume") == "$restore_id" ]] \
  || fail 'The requested volume was created by another process. Choose a new name.'

if ! docker run --rm --pull never --interactive --network none --read-only --user 0:0 \
  --mount "type=volume,src=$new_volume,dst=/covel,volume-nocopy" \
  --entrypoint /bin/sh "$image" -ec 'test -z "$(ls -A /covel)"; exec /bin/tar -xzpf - -C /covel' <"$archive"; then
  fail "Restore failed. Volume $new_volume may contain partial data. Choose a new name to retry."
fi
printf 'Restored into volume %s.\n' "$new_volume"
