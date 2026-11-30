# Release routine / روتين الإصدار

1. `git checkout main && git pull`; make sure the tests pass: `pwsh -NoProfile -File tests/Check-Static.ps1`.
2. Pick the version (X.Y) and bump it everywhere: `pwsh -File build/Set-Version.ps1 -Version 10.0`.
3. Add the new section at the top of `CHANGELOG.md`.
4. Regenerate the bundle: `python3 build/bundle.py`, then run the tests again.
5. Commit: `git commit -am "Release 10.0"`; tag: `git tag v10.0`.
6. On Windows: `build/Build-Exe.ps1` (builds the exe, version taken from step 2), then optionally `build/Sign-Exe.ps1`.
7. Smoke-test the exe on one PC (open every page, run Diagnostics, check update).
8. Publish to the share: `build/Publish-Update.ps1 -Folder <share>` (writes `.sha256`, then `version.txt`).
9. `git push origin main --tags`.

Notes: PCs on a version older than 10.0 (hash check) do not verify the hash, so the first move to the hash-checking version is a manual install. Lock the share with NTFS permissions (docs/ADMIN-GUIDE.md).
