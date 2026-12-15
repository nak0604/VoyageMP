# VoyageMP development

* `README.md`, `SECURITY.md` - for players; shipped in every release zip.
* `mod/VoyageMP` - the mod's Lua source. This is the only copy to
  edit: the launcher's Install/Update replace the scripts in the game folder.
* `mod/DevBridge` - test harness remote control (dev only, never shipped; inert unless VOYAGE_DEVBRIDGE=1).
* `launcher` - the launcher (C#, compiled on the player's PC by Windows PowerShell).
* `tools/deploy_dev.ps1` - copy `mod/` into the game folder to test it (itest.ps1 does this itself).
* `tools/itest.ps1` - two isolated game copies over the relay; `tools/itests/` holds the tests.
* `tools/package_release.ps1 -Version x.y.z` - build a release zip from an allowlist and leak-scan it.
* `tools/release/sign_release.ps1` - sign a release (the key file lives outside this folder).
* `checklist/index.html` - the test checklist bundled into the launcher.
