#!/bin/bash

# Runs before the image's own entrypoint: loads a database dump that a DAppNode restore put in the backup folder,
# then starts the server as the image always did. The image has nothing at the dump volume's path on purpose: Docker
# copies an image's folders into a new volume, and when two containers of the package on that volume were created
# together, that copy now and then failed with "file exists". The folders are made here instead.

# shellcheck source=dump-common.sh
source /usr/local/bin/dump-common.sh

if [ "$1" = "postgres" ] && [ "$(id -u)" = "0" ]; then
    # The image's entrypoint only defines its functions when sourced; it also turns on errexit.
    # shellcheck disable=SC1091
    source /usr/local/bin/docker-entrypoint.sh
    set +Ee
    # Owner and mode of the data directory, as the image's entrypoint sets them before it starts the server.
    docker_setup_env
    docker_create_db_directories
    prepare_dump_volume
    # A dump that cannot be loaded is reported there and the current database is kept, so the server starts anyway.
    # A new data directory has no database to keep: then the server does not start, and Docker's restart policy runs
    # the load again.
    gosu postgres load-dump.sh || exit 1
fi

exec docker-entrypoint.sh "$@"
