# scripts/licenses

Verbatim `LICENSE` files of the BoringSSL revisions vendored by the SwiftPM pins, read by
`scripts/third-party-notices.sh` (no network access at generation time). One file per revision, named
`boringssl-<first 8 characters of the revision>.LICENSE`, taken unchanged from
`https://boringssl.googlesource.com/boringssl/+/<revision>/LICENSE`.

| File | Revision | Vendored by |
| --- | --- | --- |
| `boringssl-f4fa657f.LICENSE` | `f4fa657fc07c4a3741fc0bfd03905d7c84d147af` | `swift-nio-ssl` 2.38.1 (`CNIOBoringSSL`) |
| `boringssl-0226f304.LICENSE` | `0226f30467f540a3f62ef48d453f93927da199b6` | `swift-crypto` 4.5.2 (`CCryptoBoringSSL`) |

Both files are currently byte-identical (Apache-2.0 plus the "Licenses for support code" section). When a pin
moves to another BoringSSL revision the generator stops with an error until the matching file is added here;
compare the new text with the previous one before adding it.
