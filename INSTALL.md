# Installation

Do the steps in order. Replace `SERVER` with your server's address.

Each phone has its **own user on the server**, named `backup-<phone>`. This guide uses
`backup-redmi10c`. For another phone, pick another name (for example `backup-pixel8`),
use it everywhere `backup-redmi10c` appears, and redo all the steps with that phone's key.

## 1. Phone: apps and Android settings

Install from GitHub (all from the same source): Termux, Termux:Boot and Termux:API
(github.com/termux/termux-app/releases, github.com/termux/termux-boot/releases,
github.com/termux/termux-api/releases).

For all three apps (Xiaomi): enable **Autostart**, set battery saver to **No restrictions**.
Open Termux:Boot once.

## 2. Phone: packages, storage, key

```bash
pkg update && pkg upgrade
pkg install git openssh iproute2 cronie termux-services termux-api
termux-setup-storage
ls ~/.ssh/backup.pub || ssh-keygen -t ed25519 -N "" -f ~/.ssh/backup
cat ~/.ssh/backup.pub
```

Keep the last line of output: it is the public key, needed on the server.

## 3. Server (CentOS), as root

```bash
PHONE_USER=backup-redmi10c   # one user per phone: change this for another phone
useradd -m "$PHONE_USER"
install -d -m 700 -o "$PHONE_USER" -g "$PHONE_USER" "/home/$PHONE_USER/.ssh"
vi "/home/$PHONE_USER/.ssh/authorized_keys"
```

Add one line: the options below, a space, then the public key.

```
restrict,command="internal-sftp" ssh-ed25519 AAAA... 
```

This key can only transfer files, not open a shell. Then:

```bash
chown "$PHONE_USER:$PHONE_USER" "/home/$PHONE_USER/.ssh/authorized_keys"
chmod 600 "/home/$PHONE_USER/.ssh/authorized_keys"
restorecon -R "/home/$PHONE_USER/.ssh"   # SELinux
grep -Ei '^(AllowUsers|AllowGroups)' /etc/ssh/sshd_config
df -h /home
```

If `grep` prints a line, add the new user (or its group) to it and run `systemctl reload sshd`.
Check that `df` shows enough free space for your photos and videos.

Backups land in `/home/backup-redmi10c/phone-backups/`, so phones never mix.

## 4. Phone: test the connection

```bash
sftp -i ~/.ssh/backup -P 22 backup-redmi10c@SERVER
```

Answer `yes` to trust the server (required once), then type `exit`.

## 5. Phone: get the project and configure it

```bash
git clone <your-repo-url> ~/phone-sftp-backup
cd ~/phone-sftp-backup
cp config/sources.conf.example config/sources.conf
cp config/sftp.conf.example config/sftp.conf
nano config/sftp.conf      # set host=SERVER, user=backup-redmi10c
nano config/sources.conf   # keep only folders that exist
```

For a private repository, `git clone` needs credentials: an access token over HTTPS,
or an SSH key registered with your Git host.

First backup, on Wi-Fi and plugged in:

```bash
termux-wake-lock
bash backup.sh
```

## 6. Phone: run it automatically

```bash
mkdir -p ~/.termux/boot
cat > ~/.termux/boot/start-cron <<'EOF'
#!/data/data/com.termux/files/usr/bin/sh
termux-wake-lock
. /data/data/com.termux/files/usr/etc/profile
EOF
chmod +x ~/.termux/boot/start-cron
```

Close Termux completely (**Exit** in its notification), reopen it, then:

```bash
sv-enable crond
crontab -e
```

Add:

```
0 * * * * /data/data/com.termux/files/usr/bin/bash $HOME/phone-sftp-backup/backup.sh >> $HOME/backup.log 2>&1
```

Reboot and unlock the phone. Check later with `cat ~/backup.log`.

## 7. Optional: free the server

To move the backups to a computer, install [phone-sftp-backup-offloader-and-manager](https://github.com/pierreminiggio/phone-sftp-backup-offloader-and-manager)
and follow [its INSTALL.md](https://github.com/pierreminiggio/phone-sftp-backup-offloader-and-manager/blob/HEAD/INSTALL.md). It adds a second key to this phone's server user.

## Update

```bash
cd ~/phone-sftp-backup && git pull
```
