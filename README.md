# AWC PR Acceptance Action (`useawc/awc-action`)

Apache-2.0 GitHub Action wrapper and public JSON schemas for running AWC verification in GitHub Actions without pre-installing binaries or connecting to an external AWC server.

- Documentation: https://useawc.dev/docs#ci-and-editors
- Binary releases: https://github.com/useawc/awc
- Public schemas: `./schemas/`

## Quickstart (Shadow Mode)

```yaml
name: AWC Acceptance Report
on: [pull_request]
permissions:
  contents: read

jobs:
  verify:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1
        with:
          fetch-depth: 0
          persist-credentials: false
      - uses: useawc/awc-action@v1
        with:
          checkout: ${{ github.workspace }}
          trusted-head: ${{ github.event.pull_request.head.sha }}
          awc-version: v0.1.0-alpha.1
          manifest-sha256: 3cfb0a537a1f4b0f6662ad0a35323e5f5d16e874d47ef3ebe75aa13cc3594a5f
          require-strict: 'false'
          write-summary: 'true'
```

See [action.yml](./action.yml) for all supported inputs and outputs (`pr-acceptance-report.schema.json`, `release-manifest.schema.json`, `acceptance-bundle.schema.json`, `bundle-trust-config.schema.json`, and `provider-execution-context.schema.json`).
