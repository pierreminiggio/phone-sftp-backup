# AGENTS.md

## Project
phone-sftp-backup: incremental backup of an Android phone (Termux) to an SFTP server.
Bash only, plus OpenSSH and iproute2. Do not add runtimes or libraries.

## Development: TDD, mandatory
Every feature and every bugfix:

1. Write a test in `tests/run.sh` that describes the behaviour (for a bug, reproduce it).
2. Run `bash tests/run.sh` and see the new test fail.
3. Write the minimum code to make it pass.
4. Refactor with all tests passing.

No production code change without a test that required it.

## Delivery
For every change, provide:

1. A zip containing **all created or edited files** (even if only one), with their paths
   relative to the project root, so it can be extracted or dragged onto the project.
2. The list of `rm` commands for files to delete (say "none" if there are none).

Do not commit: the maintainer commits.

## Constraints
- Never commit real config (`config/*.conf`), keys or passwords.
- A missing or unreadable source must abort, never count as deleted files.
- `manifest.tsv` in a remote snapshot is the state the next run compares against.
  Changing its format requires handling old snapshots.
