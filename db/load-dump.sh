#!/bin/bash

# Loads a restored dump of the keyper database before the server accepts connections. The dump is loaded into a
# separate database and swapped in only once it loaded completely, so a dump that fails keeps the current database.
# A dump this install wrote or already loaded is left alone (dump_is_own). The database from before a load is kept
# as keyper_before_restore until the next load, so that a load nobody wanted can be undone by hand.
#
# A new data directory holds no database to keep. If the load into it fails, this script exits with an error and the
# server does not start; the restored files stay where they are, and the next start tries the load again. The same
# happens when a load succeeded but its record could not be written: the server would otherwise serve a database that
# the next start replaces with the dump again.
#
# A backup made before the database was dumped holds a copy of the data directory instead. That copy is started on
# its own, dumped, and loaded the same way.

# The image's entrypoint only defines its functions when sourced. It turns on errexit; failures are handled here.
# shellcheck disable=SC1091
source /usr/local/bin/docker-entrypoint.sh
set +Ee
# shellcheck source=dump-common.sh
source /usr/local/bin/dump-common.sh

LEGACY_DATA="$STATE_DIR/legacy-data"
LEGACY_DUMP="$STATE_DIR/legacy.dump"
REJECTED_DIR="$STATE_DIR/rejected"
# An empty file in a data directory that this script made for a load that has not succeeded yet: no server has served
# that directory. It lives in the data directory itself, so a copy of the volume carries it and a new volume has none.
# PostgreSQL leaves files it does not know in the data directory alone.
NEW_DATA_DIR_MARK="$PGDATA/restore-load-pending"
NEW_DATA_DIR=0
KEPT_DB=keyper_before_restore
TEMP_SERVER_STARTED=0
KEPT=0

# Return codes of the load steps when there is a current database: a failure that may pass, such as a full disk,
# leaves the restored files where they are, so the load is tried again at the next start; restored files that cannot
# be loaded are set aside. A load into a new data directory is tried again after either.
RETRY=1
REJECTED=2

# The data directory is one this script made for a load that has not succeeded: no server has served it since.
data_dir_made_for_load() {

    [ -f "$NEW_DATA_DIR_MARK" ]
}

# Removes the mark before the server starts, and waits until the removal is on disk: a mark that came back after a
# crash would make a later load drop the database the server wrote to.
clear_new_data_dir_mark() {

    [ -e "$NEW_DATA_DIR_MARK" ] || return 0
    rm -f "$NEW_DATA_DIR_MARK" && sync "$PGDATA"
}

# The data directory has no PG_VERSION, and holds nothing but a mark left from a data directory that is gone: initdb
# makes a database only in an empty folder, so only this folder is a new one. Any other file may belong to a database
# that lost its PG_VERSION. A folder that cannot be listed counts as not empty.
data_dir_empty() {

    local others
    others=$(find "$PGDATA" -mindepth 1 -maxdepth 1 ! \( -type f -name "${NEW_DATA_DIR_MARK##*/}" \)) && [ -z "$others" ]
}

report_data_dir_not_new() {

    echo "[ERROR | db] ${PGDATA} has no PG_VERSION but is not empty, so it is not a new data directory: it may be a database that lost files. The server is not started. The data directory is left as it is: it is not set up as new, and no database in it is dropped or replaced by a restored dump. Inspect it; if it is the keyper's database, put back what it lost."
}

# Marks the data directory that initdb has just made, and waits until the mark is on disk.
mark_new_data_dir() {

    : > "$NEW_DATA_DIR_MARK" && sync "$NEW_DATA_DIR_MARK" "$PGDATA"
}

# Empties the data directory when its mark could not be written right after initdb. Without the mark, the next start
# would take the directory for a current database: it would serve it without the line in pg_hba.conf that lets the
# keyper connect over the network, which only the set-up of a new directory adds. Emptied, the next start sets the
# directory up again from the beginning. It runs only after main found the folder empty and initdb then made a database
# there (start_temp_server): everything in it is this start's own, and no server has run on it.
reset_new_data_dir() {

    # PG_VERSION goes first: without it the next start takes the folder for new, even if the rest stays.
    if rm -f "$PGDATA/PG_VERSION" && sync "$PGDATA" \
        && find "$PGDATA" -mindepth 1 -maxdepth 1 -exec rm -rf {} + && sync "$PGDATA"; then
        echo "[ERROR | db] ${NEW_DATA_DIR_MARK} could not be written into the data directory that initdb has just made. The server is not started. The data directory is emptied, so that the next start sets it up again from the beginning. If the disk is full, free space."
    else
        echo "[ERROR | db] ${NEW_DATA_DIR_MARK} could not be written into the data directory that initdb has just made, and the directory could not be emptied. The server is not started. It holds no data yet: empty it, or the next start may serve it without the line in pg_hba.conf that lets the keyper connect over the network."
    fi
}

report_mark_not_cleared() {

    echo "[ERROR | db] ${NEW_DATA_DIR_MARK} could not be removed. The server is not started: with the file left there, a later restore would take the database it serves for an empty one and drop it. The removal is tried again at the next start."
}

stop_temp_server() {

    if [ "$TEMP_SERVER_STARTED" = "1" ]; then
        docker_temp_server_stop
        TEMP_SERVER_STARTED=0
    fi
}

start_temp_server() {

    if [ -z "$DATABASE_ALREADY_EXISTS" ]; then
        # The data directory is new: set the database up as the image would, first.
        docker_verify_minimum_env
        # main found the folder empty but for a mark left from a data directory that is gone; initdb wants it empty.
        rm -f "$NEW_DATA_DIR_MARK"
        docker_init_database_dir
        # The function returns 0 even when initdb failed; initdb removes what it made when it fails. Without a database
        # here, the folder is not marked or set up, so the next start finds it as empty as this one did.
        if [ ! -s "$PGDATA/PG_VERSION" ]; then
            echo "[ERROR | db] initdb did not make a database in ${PGDATA}. The server is not started. The data directory is not marked or set up, and the next start runs initdb again."
            return 1
        fi
        if ! mark_new_data_dir; then
            reset_new_data_dir
            return 1
        fi
        pg_setup_hba_conf
        docker_temp_server_start || return 1
        TEMP_SERVER_STARTED=1
        docker_setup_db
        docker_process_init_files /docker-entrypoint-initdb.d/*
    else
        # Only the default socket and no TCP address: no other process can connect during the load.
        docker_temp_server_start || return 1
        TEMP_SERVER_STARTED=1
    fi
}

dump_legacy_data_dir() {

    rm -rf "$LEGACY_DATA" "$LEGACY_DUMP"
    cp -a "$BACKUP_DIR" "$LEGACY_DATA" || return $RETRY
    # The copy was taken from a running server: its lock file names a process that is not this one.
    rm -f "$LEGACY_DATA/postmaster.pid" "$LEGACY_DATA/postmaster.opts"
    chmod 700 "$LEGACY_DATA"

    if ! pg_ctl -D "$LEGACY_DATA" -l "$STATE_DIR/legacy.log" -w -t 600 \
        -o "-c listen_addresses='' -c unix_socket_directories=$STATE_DIR -p 5433" start; then
        cat "$STATE_DIR/legacy.log"
        rm -rf "$LEGACY_DATA"
        return $REJECTED
    fi
    local rc=0
    pg_dump -h "$STATE_DIR" -p 5433 -U postgres -d keyper -Fc -f "$LEGACY_DUMP" || rc=$REJECTED
    pg_ctl -D "$LEGACY_DATA" -m fast -w stop > /dev/null
    rm -rf "$LEGACY_DATA" "$STATE_DIR/legacy.log"
    return $rc
}

load_into_keyper() {

    local file=$1
    psql -v ON_ERROR_STOP=1 -U postgres -d postgres -q \
        -c 'DROP DATABASE IF EXISTS keyper_restore' \
        -c 'CREATE DATABASE keyper_restore TEMPLATE template0' || return $RETRY

    if ! pg_restore --exit-on-error --single-transaction -U postgres -d keyper_restore "$file"; then
        psql -U postgres -d postgres -q -c 'DROP DATABASE IF EXISTS keyper_restore'
        return $REJECTED
    fi

    # The database kept by the previous load is dropped only now that the new one loaded.
    psql -v ON_ERROR_STOP=1 -U postgres -d postgres -q -c "DROP DATABASE IF EXISTS $KEPT_DB" || return $RETRY
    if [ "$NEW_DATA_DIR" = 1 ]; then
        # A new data directory holds no database to keep. Its keyper database is the empty one its set-up made, or
        # one loaded from this same folder by a start that stopped before it finished; no server has served it.
        psql -v ON_ERROR_STOP=1 -U postgres -d postgres -q \
            -c 'DROP DATABASE IF EXISTS keyper' \
            -c 'ALTER DATABASE keyper_restore RENAME TO keyper' || return $RETRY
    elif [ -n "$(psql -U postgres -d postgres -tAc "SELECT 1 FROM pg_database WHERE datname = 'keyper'")" ]; then
        # Both renames commit together, so the keyper database is always either the old one or the restored one.
        psql -v ON_ERROR_STOP=1 -U postgres -d postgres -q -1 \
            -c "ALTER DATABASE keyper RENAME TO $KEPT_DB" \
            -c 'ALTER DATABASE keyper_restore RENAME TO keyper' || return $RETRY
        KEPT=1
    else
        psql -v ON_ERROR_STOP=1 -U postgres -d postgres -q -c 'ALTER DATABASE keyper_restore RENAME TO keyper' || return $RETRY
    fi
}

# Puts the databases back as they were before this load, so that the next start loads the dump again from there.
undo_load() {

    if [ "$KEPT" = 1 ]; then
        psql -v ON_ERROR_STOP=1 -U postgres -d postgres -q -1 \
            -c 'ALTER DATABASE keyper RENAME TO keyper_restore' \
            -c "ALTER DATABASE $KEPT_DB RENAME TO keyper"
    elif [ "$NEW_DATA_DIR" = 0 ]; then
        psql -v ON_ERROR_STOP=1 -U postgres -d postgres -q -c 'ALTER DATABASE keyper RENAME TO keyper_restore'
    fi
}

# Restored files that cannot be loaded are moved out of backup/, so that the folder holds dumps of the current
# database again and a later backup does not copy the files that failed. Only the last set is kept.
set_aside_rejected() {

    rm -rf "$REJECTED_DIR"
    mv "$BACKUP_DIR" "$REJECTED_DIR" && mkdir "$BACKUP_DIR"
}

# Returns 1 when the server must not start.
report_failure() {

    local kind=$1 rc=$2
    if [ "$NEW_DATA_DIR" = 1 ]; then
        echo "[ERROR | db] The database ${kind} in ${BACKUP_DIR} could not be loaded into the new data directory. The server is not started, so that the keyper does not run on an empty database. The files stay where they are, and the load is tried again at the next start. If the disk is full, free space; if the files are damaged, restore a good backup."
        return 1
    fi
    if [ "$rc" = "$REJECTED" ] && set_aside_rejected; then
        echo "[ERROR | db] The restored database ${kind} could not be loaded. The current database is kept. The restored files were moved to ${REJECTED_DIR}, and new dumps of the current database are written again. Restore a good backup to replace the database."
    else
        echo "[ERROR | db] The restored database ${kind} could not be loaded. The current database is kept. The restored files stay in ${BACKUP_DIR} and the load is tried again at the next start; until then no new dump is written."
    fi
    return 0
}

main() {

    local kind file rc
    docker_setup_env
    if [ -z "$DATABASE_ALREADY_EXISTS" ]; then
        # Taken for new, a folder that holds a database would get the mark, and the start after PG_VERSION is put back
        # would drop that database for the dump. initdb would refuse the folder anyway.
        if ! data_dir_empty; then
            report_data_dir_not_new
            return 1
        fi
        NEW_DATA_DIR=1
    elif data_dir_made_for_load; then
        NEW_DATA_DIR=1
    fi
    if [ -s "$BACKUP_DIR/PG_VERSION" ]; then
        kind="data directory"
    elif [ -f "$DUMP_FILE" ] && [ "$NEW_DATA_DIR" = 1 ]; then
        # The data directory is new while the dump volume holds a dump, even this install's own: the database
        # was lost, only the dump volume was copied, or a backup was restored before the first start. The dump is
        # all there is of the database. Its record is removed, so that it counts as restored until it has loaded: it
        # is not replaced, and the next start loads it again if this load does not finish.
        kind="dump"
        rm -f "$OWN_DUMPS"
    elif [ -f "$DUMP_FILE" ] && ! dump_is_own; then
        kind="dump"
    else
        if ! clear_new_data_dir_mark; then
            report_mark_not_cleared
            return 1
        fi
        if volume_copied; then
            # The copied dump is recorded with its new inode and ctime before the sentinel, so that a stop between
            # the two leaves the volume still seen as copied.
            if [ -f "$DUMP_FILE" ]; then
                record_own_dump || return 0
                echo "[INFO | db] The dump volume was copied file by file, for example when Docker's data was moved. The dump in ${BACKUP_DIR} is this install's own, so it is not loaded and the current database is kept."
            fi
        fi
        record_volume
        return 0
    fi

    if [ "$NEW_DATA_DIR" = 1 ]; then
        echo "[WARN | db] Restored database ${kind} found in ${BACKUP_DIR}, and the server's data directory is new, so there is no current database. Loading it before the server starts."
    else
        echo "[WARN | db] Restored database ${kind} found in ${BACKUP_DIR}. Loading it before the server starts; it replaces the current database, which is kept as ${KEPT_DB}."
    fi
    trap stop_temp_server EXIT
    if ! start_temp_server; then
        report_failure "$kind" "$RETRY"
        return
    fi

    file="$DUMP_FILE"
    if [ "$kind" = "data directory" ]; then
        dump_legacy_data_dir
        rc=$?
        if [ "$rc" != 0 ]; then
            report_failure "$kind" "$rc"
            return
        fi
        file="$LEGACY_DUMP"
    fi

    load_into_keyper "$file"
    rc=$?
    if [ "$rc" != 0 ]; then
        report_failure "$kind" "$rc"
        return
    fi

    if [ "$kind" = "data directory" ]; then
        # The loaded dump becomes the folder's backup, so a backup taken now holds the restored database.
        mv "$LEGACY_DUMP" "$DUMP_FILE"
        rm -f "$BACKUP_DIR/PG_VERSION"
        find "$BACKUP_DIR" -mindepth 1 -maxdepth 1 ! -name keyper.dump -exec rm -rf {} +
    fi
    # Without the record the next start takes the dump for a restore that has not loaded, and loads it again.
    if ! record_own_dump; then
        local retry="The databases are put back as they were before the load, and the load is tried again at the next start."
        [ "$NEW_DATA_DIR" = 1 ] && retry="The data directory stays marked as new, and the load is tried again at the next start."
        echo "[ERROR | db] The restored database ${kind} was loaded, but its record in ${OWN_DUMPS} could not be written. The server is not started: without the record, the next start would load the dump again and replace what the keyper wrote after this load. ${retry} If the disk is full, free space."
        if [ "$NEW_DATA_DIR" = 0 ] && ! undo_load; then
            echo "[ERROR | db] The load could not be undone. The next load keeps the database loaded now as ${KEPT_DB}, in place of the database from before this load."
        fi
        return 1
    fi
    # The sentinel is recorded again at every start that loads nothing, so a failure here is not fatal.
    record_volume
    if ! clear_new_data_dir_mark; then
        report_mark_not_cleared
        return 1
    fi
    local kept="There was no database before the load."
    if [ "$NEW_DATA_DIR" = 1 ]; then
        kept="There was no database before the load: the data directory was new."
    elif [ "$KEPT" = 1 ]; then
        kept="The database from before the load is kept as ${KEPT_DB} until the next restore is loaded."
    fi
    echo "[WARN | db] Restored database loaded: $(psql -U postgres -d keyper -tAc 'SELECT count(*) FROM dkg_result' 2>/dev/null || echo unknown) DKG results. ${kept}"
}

main
rc=$?
stop_temp_server
exit "$rc"
