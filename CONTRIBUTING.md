# Contributing

Thanks for taking an interest in QuoteTerminal. This is a small prototype, so the contribution bar is intentionally practical: keep changes focused and verifiable.

## Before you start

- Open an issue for anything larger than a typo so the design can be discussed first.
- Do not commit generated bridge data, logs, screenshots from local runs, or personal watchlists.
- Public endpoints can change. If a data source fails, prefer a clear fallback and a diagnostic log line over hiding the failure.

## macOS changes

From the repository root:

```bash
swift build --disable-sandbox
.build/debug/CoreSmoke
```

`CoreSmoke` is the headless guard for bridge decoding, geometry, and rendering. If you change pure logic in `Sources/Core`, add a small assertion there rather than relying only on GUI inspection.

## Python bridge changes

Use only the Python standard library. Test scripts directly:

```bash
python3 bridge/fetch_live.py --mode snapshot
python3 bridge/sync_watchlist.py
python3 -m unittest discover -s bridge -p 'test_*.py'
```

Write raw responses atomically and keep the JSON schema backward-compatible with `ingest.py` and `build_bridge.py`.

## Windows WPF changes

The WPF project can only be fully built on Windows with the .NET 8 SDK. On other platforms, at least verify XML well-formedness of XAML/csproj files and keep `Core.Port` behavior aligned with its Swift counterpart.

## Pull requests

- One logical change per PR.
- Explain the root cause, not just the symptom.
- Include the exact commands you ran and their results.
- Update the README only when user-facing behavior changes.

By contributing, you agree that your changes are licensed under the MIT License.
