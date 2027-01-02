# phone-sftp-backup

Incremental backup of an Android phone to an SFTP server, from Termux.

## Offloading the server

The companion project [phone-sftp-backup-offloader-and-manager](https://github.com/pierreminiggio/phone-sftp-backup-offloader-and-manager) moves the backups to a
computer and frees the server. A change in one project can affect the other: see
[AGENTS.md](AGENTS.md).

## Install

See [INSTALL.md](INSTALL.md) for the phone and server setup.

## Run

```bash
bash backup.sh
```

Cron (`crontab -e`), checks every hour:

```
0 * * * * /data/data/com.termux/files/usr/bin/bash $HOME/phone-sftp-backup/backup.sh >> $HOME/backup.log 2>&1
```

While uploading, it prints one `[sent/total] file` line per file.

When a backup completes, an Android notification shows the counts, size sent and duration
A failed backup also notifies, with the reason; the next success replaces it
(needs the Termux:API app and `pkg install termux-api`; skipped otherwise).

It exits silently without Wi-Fi, if already done today, or if already running.

## On the server

```
phone-backups/
  2026-12-29_15-00-00/
    internal-camera/...   only new or edited files
    files.json            unchanged files, with the snapshot holding each one
    deleted.json          files gone since the previous backup
    manifest.tsv          full state, used by the next run
```

- A file is unchanged if it has the same folder name, relative path, size and modification date.
  A renamed or moved file is uploaded again.
- **Do not delete old snapshots by hand**: newer ones refer to files stored in them. The
  offloader removes them safely, after archiving them, and keeps the newest
  `manifest.tsv`.
- Hidden files and folders, and names with control characters, are skipped.
- Removing a source from the config lists its files as deleted.
- A `.partial` folder is an interrupted upload. The next run resumes it: complete files are
  skipped, cut files are continued, and edited files are sent again. Deleting it only loses
  that progress. A file sent before the interruption, then removed from the phone, may stay
  in the snapshot without being listed.

## Tests

```bash
bash tests/run.sh
```
