# Entscheidungen (Kurzform)

Ausführliche Entscheidungen stehen als ADRs unter [decisions/](decisions/), Index in [README.md](README.md#adr-index).
Diese Datei hält nur kurze Einträge (Datum, Entscheidung, Grund), die keinen eigenen ADR brauchen.

## 04.12.2026: Pool-Timeouts, keine zweite Lösung

- **Entscheidung:** Die Pool-Timeouts der Produktion sind mit POOL-FIX (02.11.2026, `4b42364`) behoben: `/ready` prüft jeden Event-Loop, Keep-Alive je Loop schließt tote Verbindungen. Es kommt kein zweiter Fix dazu. Der Stand von heute wurde erneut geprüft: Pool-Code seit dem Fix unverändert, Suite auf SQLite und MariaDB, Ergebnis in `docs/handoffs/POOL-FIX.md` (Nachprüfung).
- **Grund:** Ursache und Gegenmittel sind belegt (Handoff POOL-FIX); seitdem keine neue Meldung im Repository. Offen bleibt nur, dass die Black-Hole-Tests ein nicht eingechecktes Linux-Gerüst brauchen (Restbefund als eigene Karte).

## 05.12.2026: Black-Hole-Pooltests als CI-Schritt im MariaDB-Job

- **Entscheidung:** Die zwei Black-Hole-Tests laufen als eigener Schritt im Job „Swift tests (MariaDB 12.3)“: socat per apt im `swift:6.3-noble`-Job-Container, `POOL_PROXY=1`, `scripts/pool-blackhole-freeze.sh` als `/work/freeze.sh`; der Schritt schlägt fehl, wenn ein Test nicht als *passed* im Log steht (skipped zählt als Fehler). Kein lokaler Kaltbuild (Colima 4 GiB, OOM).
- **Grund:** Antwort Lino FC42EBEF auf Karte 097736CB; reproduzierbarer Beleg ohne lokale Speicherlast.
