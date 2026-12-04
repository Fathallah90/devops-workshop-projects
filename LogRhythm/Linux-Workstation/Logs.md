## Production audit rules

`sudo nano /etc/audit/rules.d/50-logrhythm-security.rules`

```bash
## User and group modifications
-w /etc/passwd -p wa -k identity
-w /etc/shadow -p wa -k identity
-w /etc/group -p wa -k identity
-w /etc/gshadow -p wa -k identity

## Sudo configuration
-w /etc/sudoers -p wa -k sudo_changes
-w /etc/sudoers.d/ -p wa -k sudo_changes

## SSH server configuration
-w /etc/ssh/sshd_config -p wa -k ssh_changes
-w /etc/ssh/sshd_config.d/ -p wa -k ssh_changes

## Scheduled task configuration
-w /etc/crontab -p wa -k cron_changes
-w /etc/cron.d/ -p wa -k cron_changes
-w /var/spool/cron/crontabs/ -p wa -k cron_changes

## Audit configuration
-w /etc/audit/ -p wa -k audit_changes
```
## Before loading, check that the watched directories exist:

```bash for p in \
  /etc/sudoers.d \
  /etc/ssh/sshd_config.d \
  /etc/cron.d \
  /var/spool/cron/crontabs
do
  [ -d "$p" ] && echo "OK: $p" || echo "MISSING: $p"
done
```

## Load the rules

```bash
sudo augenrules --check
sudo augenrules --load

sudo auditctl -l
```

## Test

```bash
sudo useradd lr-test-user
sudo ausearch -k identity -i
```
### Clean UP

`sudo userdel lr-test-user`

## Step 5.2 — Additional rules for critical servers

```bash
## Monitor system-wide authentication configuration
-w /etc/pam.d/ -p wa -k pam_changes

## Monitor system service configuration
-w /etc/systemd/system/ -p wa -k systemd_changes

## Monitor APT repository configuration
-w /etc/apt/sources.list.d/ -p wa -k apt_repo_changes
```

## 7. Configure log rotation and retention

This is particularly important when using LogRhythm to monitor Ubuntu files.

LogRhythm System Monitor maintains .pos files to track the collection position in each monitored file. It can follow log rotation, but it cannot reliably finish reading a compressed log file.

Setting	Recommendation
- Authentication logs	Retain 14–30 days locally
- System logs	Retain 14–30 days locally
- Audit logs	Retain according to security requirements
- Compression	Disable for actively monitored files
- Rotation	Preserve the original file rotation behavior
- Position files	Never delete during normal maintenance

### 1. What is Logrotate?
Logrotate is a Linux utility responsible for managing log files over time.

Without log rotation, files such as /var/log/syslog and /var/log/auth.log can grow indefinitely and consume disk space.

Logrotate performs four main operations:
1. Rotates old log files.
2. Creates new empty log files.
3. Deletes old logs according to retention settings.
4. Optionally compresses old logs.

## 2. Explanation of each parameter

### 1. rotate 4

Defines how many old rotated log files to retain.

```bash
auth.log       Current log
auth.log.1     First rotated log
auth.log.2     Second rotated log
auth.log.3     Third rotated log
auth.log.4     Fourth rotated log
```
When another rotation occurs, the oldest file is deleted.

Purpose: Controls local log retention.

### 2. weekly

Defines the rotation frequency.

Supported values include:

Parameter	Meaning

- daily	Rotate daily
- weekly	Rotate weekly
- monthly	Rotate monthly
- yearly	Rotate yearly

You can also use:
```bash
daily
size 100M
```

This means rotate when the file reaches the configured size, subject to how logrotate evaluates its conditions.

### 3. missingok

Tells Logrotate:

"If this log file does not exist, don't generate an error or stop processing."

For example, if:

`/var/log/mail.log`


doesn't exist because the server doesn't use a mail service, logrotate simply skips it.

Without missingok, a missing log file can produce an error.

### 4. notifempty

Tells Logrotate not to rotate an empty file.

Example:

- auth.log	50 MB	Rotate
- syslog	200 MB	Rotate
- mail.log	0 bytes	Skip

This avoids creating unnecessary empty rotated files.

### 5. compress
Compresses rotated log files to save disk space.

Before:
```bash
auth.log
auth.log.1
auth.log.2
```

After
```bash
auth.log
auth.log.1.gz
auth.log.2.gz
``` 

Warning

LogRhythm consideration
 If your System Monitor is still reading a rotated file, compression may prevent it from completing collection.

### 6. delaycompress

Works together with compress.

It delays compression of the most recently rotated file until the next rotation cycle.

Example:

#### Rotation 1

```bash
auth.log
auth.log.1
```
The old log is not compressed yet.

#### Rotation 2
Second weekly rotation
```bash
auth.log
auth.log.1
auth.log.2.gz
```
The previously rotated file is compressed.

**Why is this useful?**

Some applications continue writing to their old log file after rotation. Delayed compression gives them time to finish using that file.

For rsyslog, the postrotate script signals the service to reopen its log files.

Important: delaycompress is not a guarantee that LogRhythm has finished reading the rotated file. It only delays compression until the next rotation.

### 7. sharedscripts

This controls how the prerotate and postrotate scripts execute.

Without sharedscripts, a script can execute once for every matching log file.

With sharedscripts, the script executes once for the entire group of matching files.

In your configuration, there are multiple files:

```bash
/var/log/syslog
/var/log/auth.log
/var/log/kern.log
/var/log/daemon.log
```
Instead of running the postrotate script separately for every file, it runs once after the group has been processed.

This is more efficient.

### 8. postrotate

```bash
postrotate
        /usr/lib/rsyslog/rsyslog-rotate
endscript
```

This executes a command after log rotation.

The command:
`/usr/lib/rsyslog/rsyslog-rotate`

notifies rsyslog to reopen its log files.

Why?

Imagine rsyslog has an open file descriptor to:

`/var/log/auth.log`

Logrotate renames the old file to:

`/var/log/auth.log.1`

Then it creates a new:

`/var/log/auth.log`

Rsyslog needs to reopen its file handles so it starts writing to the new file rather than continuing to write to the renamed one.

endscript marks the end of the script block.


### Inspect the existing rsyslog rotation configuration:




`sudo cat /etc/logrotate.d/rsyslog`

### Test The Configuration
`sudo logrotate -d /etc/logrotate.conf`



## For auditd, configure its own rotation policy in:
`sudo nano /etc/audit/auditd.conf`

### Review
```bash
max_log_file = 50
num_logs = 10
max_log_file_action = ROTATE
```

