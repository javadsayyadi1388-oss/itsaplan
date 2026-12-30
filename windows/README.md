# Itsaplan — all-in-one Windows Setup

One installer with everything inside: web, api, worker, bot, embedded
PostgreSQL 17 and a local S3-compatible file store. No Docker, no separate
database install.

- Install `Itsaplan-Setup-*.exe`, start **Itsaplan** from the desktop shortcut.
- It opens http://127.0.0.1:3001 in your browser. Keep the console window open;
  closing it stops all services.
- Data (database, attachments, secrets, backups) is stored in
  `%LOCALAPPDATA%\Itsaplan` and survives reinstalls/upgrades.
- Ports used on localhost only: 3001 web, 3000 api, 55432 postgres, 59000 storage.
- Unsigned installer: Windows SmartScreen may warn on first run.

Build: GitHub Actions workflow `windows-setup.yml` (windows-latest) runs
`windows/build.ps1`, smoke-tests the bundle, compiles the Inno Setup
installer and publishes a GitHub Release with SHA256SUMS.

Based on [croffasia/itsaplan](https://github.com/croffasia/itsaplan), AGPL-3.0.
