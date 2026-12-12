# Backup and Restore Guide

This guide explains how to backup and restore your Shutter API DAppNode package data.

## Backup Creation

DAppNode provides a built-in backup functionality through the DAppNode UI. Users can create backup archives directly from the interface, which generates a compressed tar file that should be downloaded for safekeeping.

### What Gets Backed Up

The package automatically backs up the following critical data:

- **Keyper Configuration** (`/keyper/config`): Contains your Shutter Keyper settings and configuration files
- **Chain Configuration** (`/chain/config`): Contains your Shutter Chain node configuration
- **Database** (`/var/lib/postgresql/dump/backup`): Contains a dump of the PostgreSQL database with your Keyper's state, including its DKG results
- **Metrics Configuration** (`/config/user`): Contains your metrics service configuration

### How the Database Is Backed Up

The `db-dump` service writes a dump of the Keyper database with `pg_dump` when it starts and then every hour (`DB_DUMP_INTERVAL`, in seconds). The dump is consistent even while the Keyper writes, and it replaces the previous one in one step, so a backup holds a whole dump. A backup holds the database as it was at the last dump.

To back up the latest state, for example right after a new eon's key generation, restart the `db-dump` service and wait for the line `[INFO | db-dump] Database dump written` in its logs before you create the backup.

### Creating a Backup

1. Navigate to your DAppNode UI
2. Go to the Shutter API package
3. Click on the "Backup" option
4. Wait for the backup process to complete
5. Download the generated backup file to a secure location

## Restore Process

The restore process requires a two-step approach:

### Step 1: Package Installation
The DAppNode package must be installed first through the DAppNode UI. This creates a fresh installation with default configuration.

### Step 2: Backup Restoration
Once installation is complete, the previously downloaded backup file can be restored to the newly installed package. This will restore all your previous data.

When the `db` service starts again after the restore, it loads the restored database before it accepts connections and logs `[WARN | db] Restored database loaded: <n> DKG results.` The database the package had before the load is kept as `keyper_before_restore` until the next restore is loaded. This also holds for a backup of the same installation, for example to undo a change made after the backup. Backups made with earlier versions of this package, which hold a copy of the database directory instead of a dump, are loaded the same way.

If the `db` service's data directory is new, for example when the backup is restored before the package's first start or when the database volume was lost while the dump volume was kept, there is no database to keep. The dump in the backup folder is then all there is of the database: `db` loads it, and logs `There was no database before the load: the data directory was new.`

The `db` service tells a restored dump from the dumps of its own installation by the file's change time, which every restore sets anew. A copy of the whole dump volume, for example when Docker's data is moved to another disk while the package is stopped, is recognised and the database is kept; `db` logs `[INFO | db] The dump volume was copied file by file`. Do not change the files in the dump volume's `backup` folder by other means, for example with `chmod` or by copying a file into it: `db` would take the dump for a restored one and load it at its next start, which returns the database to the time of that dump.

### Undoing a Load

If a restored database was loaded by mistake, the database from before it is still there as `keyper_before_restore`, until the next restore is loaded:

1. Stop the `shutter` service.
2. In the `db` service, run `psql -U postgres -c 'ALTER DATABASE keyper RENAME TO keyper_unwanted' -c 'ALTER DATABASE keyper_before_restore RENAME TO keyper'`.
3. Start the `shutter` service, and restart the `db-dump` service so that the next backup holds this database.
4. Once you no longer need it, run `psql -U postgres -c 'DROP DATABASE keyper_unwanted'` in the `db` service.

The kept database takes as much disk space as the database did. To free it once the restored database is the one you want, run `psql -U postgres -c 'DROP DATABASE keyper_before_restore'` in the `db` service.

## Environment Variables

After restoration, the environment variables in the restored deployment will match those configured during the package installation of restore process. This includes:

- `KEYPER_NAME`: Your unique keyper identifier
- `SHUTTER_API_NODE_PRIVATEKEY`: Your Ethereum private key
- `ETHEREUM_WS`: Your Ethereum WebSocket RPC endpoint
- `SHUTTER_PUSH_METRICS_ENABLED`: Metrics push configuration
- `PUSHGATEWAY_URL`: Metrics push gateway URL
- `PUSHGATEWAY_USERNAME`: Push gateway authentication
- `PUSHGATEWAY_PASSWORD`: Push gateway authentication

## ⚠️ Manual Configuration Restoration Required

**Warning**: In order to add the values of the backed up installation, these should be added manually and can be found in two separate locations:

- **`/metrics-config/settings.env`** will contain:
  - `KEYPER_NAME`
  - `PUSHGATEWAY_URL`
  - `PUSHGATEWAY_USERNAME`
  - `PUSHGATEWAY_PASSWORD` (if any)

- **`/keyper-config/keyper.toml`** will contain:
  - `SHUTTER_API_NODE_PRIVATEKEY`
  - `ETHEREUM_WS`
  - `SHUTTER_PUSH_METRICS_ENABLED`
  - `HTTPEnabled`

**Note**: At the moment, whether logs were enabled is not backed up.

## Security Considerations

⚠️ **Important Security Notes:**

- The backup archive contains previous configuration files that will include sensitive data
- Your private keys and configuration are stored in the backup
- Store backup files in a secure, encrypted location
- Never share backup files with untrusted parties

## Troubleshooting

If you encounter issues during backup or restore:

1. Ensure you have sufficient disk space for backup creation
2. Verify that all services are running before creating a backup
3. Check that the backup file was downloaded completely
4. Ensure the package is fully installed before attempting restore
5. Contact DAppNode support if restore fails
6. If the `db` logs show `[ERROR | db] The database ... could not be loaded into the new data directory`, the data directory was new, so there was no database to keep. The `db` service does not start its server, so that the Keyper does not run on an empty database, and Docker starts it again and again to retry the load, with a growing pause between tries. The dump stays in the backup folder. If the disk is full, free space; if the dump is damaged, restore a good backup. The next try then loads it. Moving Docker's data to another disk in the meantime does not change this: the copy is still known as new. Only if there is no good backup and you want to start with an empty database, move `keyper.dump` out of `/var/lib/postgresql/dump/backup` and keep it.
7. If the `db` logs show `[ERROR | db] The restored database ... could not be loaded` after a restore, the database from before the restore was kept:
   - If the line says the restored files were moved to `/var/lib/postgresql/dump/state/rejected`, the backup's database itself could not be loaded, for example because the backup file is incomplete. New dumps of the kept database are written again. Restore a good backup; if the cause was something else, such as a full disk, fix it and restore the same backup again.
   - Otherwise the load failed for a reason that may pass, such as a full disk. The restored files stay in place and the load is tried again each time the `db` service starts; until it succeeds, no new dump is written. Fix the cause and restart the `db` service.
8. If the `db` logs show `[ERROR | db] The restored database ... was loaded, but its record ... could not be written`, the load worked but the `db` service could not note that it did, usually because the disk is full. Without that note it would load the same backup again at its next start, over what the Keyper wrote in between, so it does not start its server: it puts the databases back as they were before the load, and Docker starts it again to retry. Free space; the next try loads the restore again and starts.
9. If the `db` logs show `[ERROR | db] ... has no PG_VERSION but is not empty`, the data directory may still hold the Keyper's database, so do not empty the `db_data` volume: put its `PG_VERSION` file back (it holds the line `16`), and the next start serves the database as it was.
