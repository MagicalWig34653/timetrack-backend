# Timetrack – Deploy

Dieser Branch enthält nur Stack-Datei, Betriebsskripte und Betriebsdokumentation für Docker Swarm, keinen Quellcode.
Er wird automatisch aus `main` erzeugt (`scripts/sync-deploy-branch.sh`); Änderungen bitte dort vornehmen.

- Anleitung: `docs/DEPLOYMENT.md`, Updates: `docs/UPDATE.md`
- Einrichtung: `deploy/swarm/setup.sh` fragt alle Einstellungen und Secrets ab (Zufallsschlüssel erzeugt es selbst), schreibt
  `.env` im Wurzelordner (Vorlage: `.env.example`, nicht im Git) und rollt aus; bei einem bestehenden Stack mit `.env` und
  `tt_*`-Secrets übernimmt es beides (Migration)
- Einstellungen und Secret-Rotation: `deploy/swarm/settings.sh` (`show`, `set`, `secret-rotate`, `apply`)
- Update: `deploy/swarm/update.sh` (`--status`, `--rollback`, `--dry-run`); neueste Fassung des Skripts: `deploy/swarm/update.sh --self-update`
  oder `git pull --ff-only` im Klon dieses Branches
- Sicherung und Wiederherstellung: `scripts/backup.sh`, `scripts/restore.sh` (`docs/BETRIEB.md`, Abschnitte 2 und 3)
