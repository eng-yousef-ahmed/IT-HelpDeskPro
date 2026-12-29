# Release routine / روتين الإصدار

## Automated release via GitHub Actions (recommended)

1. `git checkout main && git pull`
2. Bump the version everywhere and rebuild the bundle:
   ```powershell
   powershell -NoProfile -ExecutionPolicy Bypass -File build\Set-Version.ps1 -Version 10.1.0 -RebuildBundle
   ```
3. Add the new section `## 10.1.0` at the top of `CHANGELOG.md` (used automatically as `notes.txt` and release notes).
4. Run all local release checks:
   ```powershell
   powershell -NoProfile -ExecutionPolicy Bypass -File build\Invoke-ReleaseCheck.ps1 -SkipBundle
   ```
5. Commit and push the release tag:
   ```powershell
   git commit -am "Release 10.1.0"
   git tag v10.1.0
   git push origin main --tags
   ```
6. `.github/workflows/release.yml` builds `IT-HelpDeskPro.exe`, signs it (if `CODESIGN_PFX_B64` and `CODESIGN_PASSWORD` repository secrets are set), computes `SHA256`, writes `version.txt`, `notes.txt`, and `SHA256SUMS.txt`, and attaches all assets to the GitHub Release.
7. Optional: download the release assets and copy them to your internal SMB share or run `build/Publish-Update.ps1 -Folder <share>`.

## Manual release on Windows

1. Run `build/Invoke-ReleaseCheck.ps1` (rebuilds bundle + runs checks).
2. Run `build/Build-Exe.ps1 -NonInteractive -Version 10.1.0`, then optionally `build/Sign-Exe.ps1`.
3. Smoke-test the exe on one PC (open every page, run Diagnostics, check update).
4. Publish to the share: `build/Publish-Update.ps1 -Folder <share>` (writes `.sha256`, then `version.txt`).

Notes: PCs on a version older than 10.0 (hash check) do not verify the hash, so the first move to the hash-checking version is a manual install. Lock the share with NTFS permissions (docs/ADMIN-GUIDE.md).
