# Security

## Reporting a vulnerability

Report it privately through GitHub: open the repository's **Security** tab and choose
**Report a vulnerability**. Please don't open a public issue, pull request or discussion.

Include what you found, how to reproduce it, and the version (`atoa --version`) and install
method (installer, npm or a downloaded archive).

## Verifying a release

Every release is built and signed only by this repository's GitHub Actions. Each file can be
checked independently:

| Check | How |
|---|---|
| Build provenance | `gh attestation verify <file> -R ATOAPaymentsLimited/Atoa-CLI --signer-workflow ATOAPaymentsLimited/Atoa-CLI/.github/workflows/binaries.yml` works on every download, on the binary inside each archive, and on the installer scripts |
| Checksums | `SHA256SUMS`, signed as `SHA256SUMS.asc` |
| Windows | Authenticode signature from `O=Atoa Payments Limited` |
| macOS | Developer ID signature from Team ID `93322BSZUH`, notarized by Apple |

The release key that signs `SHA256SUMS` is `scripts/atoa-release-signing-key.asc`, attached to
every release:

```
DE54 9E33 8BA7 8373 A461  8A01 AD3E BCC2 5B8E DD16
```

`install.sh` pins this fingerprint. If you've imported the key, it refuses a `SHA256SUMS` that
isn't signed by it.

Published releases are immutable: their files can't be replaced or added to, and a version
number is never reused. If anything you downloaded fails one of these checks, don't run it.
Report it as above.

## Supported versions

Only the latest release gets security fixes. Upgrade by running the installer again, or with
`npm install -g @atoapayments/atoa-cli@latest`.
