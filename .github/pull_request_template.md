<!-- See CONTRIBUTING.md: one topic per pull request, branched from main. -->

## What and why

<!-- What changes and why. The symptom and its cause for a fix. -->

Addresses: <!-- #123, STEAMAC-XX, or "none" -->

## How it was tested

<!-- Mac (chip, RAM), macOS version, Vulkan driver; what you built and ran:
     self-tests (--selftest-settings, --selftest-provision, …), scripts/test/…, games. -->

## Screenshots

<!-- For changes to the launcher's UI or the website. Delete otherwise. -->

## Checklist

- [ ] Commit subjects start with the area (`launcher: …`, `KosmicKrisp NNNN (STEAMAC-XX): …`) and the bodies say why
- [ ] No exceptions for a single game or engine in the code (name, App ID, executable, `pEngineName`): the fix addresses the cause. Default launch options for a game are only in `launch-options.json`
- [ ] New launcher strings are translated: `python3 host/launcher/l10n.py check --strict` passes, catalogs committed
- [ ] README and manual updated in English, Russian and Simplified Chinese, or the missing translations are named here
- [ ] Website text in all four languages (`en`, `ru`, `zh`, `es`), if the site changed
- [ ] New third-party files are listed in `NOTICE`
