# Contributing to Little Set

Thanks for checking out Little Set!

## How this repo works

- **Source code:** MIT licensed ([LICENSE](LICENSE)).
- **Brand, name, icon, and official rooms:** Not covered by MIT ([TRADEMARK.md](TRADEMARK.md)).
- **Support boundary:** Building from source is self-supported. Official signed builds, curated rooms, auto-updates, and direct support are included with the official app at [littleset.com](https://littleset.com).

## Bug reports and issues

Before opening an issue, please include:
- Your macOS version and Mac model (Apple silicon)
- Whether you are running the official app or a local source build (and commit SHA / Xcode version)
- Clear reproduction steps

For security or privacy reports, email `francisco@littleset.com` instead of opening a public issue (see [SECURITY.md](SECURITY.md)).

## Pull requests

Small, focused pull requests (bug fixes, rendering/matte improvements, room tooling, and documentation) are welcome.

1. Run the test suites before opening a PR:
   ```sh
   cd live3d && swift test
   python3 -m unittest tools/test_check_room.py
   ```
2. Keep pull requests focused on one change and avoid introducing third-party binary assets unless they are CC0 / clearly MIT-compatible.
3. Do not include personal paths, Apple Developer Team IDs, `.log` files, or secrets.
