# phone-sftp-backup

Incremental backup of an Android phone to an SFTP server, from Termux.

## Install

```bash
pkg install git openssh iproute2
termux-setup-storage
git clone <your-repo-url> ~/phone-sftp-backup
cd ~/phone-sftp-backup
cp config/sources.conf.example config/sources.conf
cp config/sftp.conf.example config/sftp.conf
```

Edit both `.conf` files. Remove the sources whose folder does not exist.

Create a key and copy it to the server (this also records the server's host key):

```bash
ssh-keygen -t ed25519 -N "" -f ~/.ssh/backup
ssh-copy-id -i ~/.ssh/backup -p 22 user@server
```

## Run

```bash
bash backup.sh
```

Cron (`crontab -e`), checks every hour:

```
0 * * * * /data/data/com.termux/files/usr/bin/bash $HOME/phone-sftp-backup/backup.sh >> $HOME/backup.log 2>&1
```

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
- **Do not delete old snapshots**: newer ones refer to files stored in them.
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
