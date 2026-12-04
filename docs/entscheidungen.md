# Entscheidungen (kurz)

Kurze Betriebs- und Wartungsentscheidungen, je Eintrag Datum, Entscheidung, Grund.
Architektur- und Fachentscheidungen stehen weiterhin als ADRs unter [decisions/](decisions/)
(Index in [README.md](README.md)); hier nur, was dafür zu klein ist.

| Datum | Entscheidung | Grund |
| --- | --- | --- |
| 04.12.2026 | Diese Datei ergänzt die ADRs, ersetzt sie nicht: keine Fachentscheidung doppelt ablegen. | Eine Ablage je Entscheidung; ADRs bleiben die Quelle für Architektur und Fachregeln. |
| 01.12.2026 | Wechselt eine Abhängigkeit ein transitives Paket, dessen Modul wir direkt importieren, wird das neue Paket direkt in `Package.swift` deklariert (hier `swift-cbor`, Modul `CBOR`, für webauthn-swift 1.0.0-beta.4; `bd9593e`). Kein Pinnen der alten Version. | Der Dependabot-PR „minor-and-patch“ (#23, Lauf 46182591644) scheiterte am Linker mit `undefined reference … SwiftCBOR` in `WebAuthnService.swift`; ein Pin hätte künftige Sicherheitsupdates von webauthn-swift blockiert. |
| 02.12.2026 | Redocly CLI Major 2 übernommen (#20), API-Seitenbau angepasst (`--openapi`, `--inlineBundle`; `6557608`). Rote Dependabot-PRs werden auf ihrem Branch repariert und gemergt, nicht geschlossen. | Der Pages-Build (Lauf 46808621350) brach mit Redocly 2 ab; Schließen hätte Dependabot nur denselben PR neu öffnen lassen. |
