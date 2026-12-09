# Third-party code in V

- **PhoneBox** (https://github.com/ersinkoc/phonebox), MIT License, Copyright (c) its authors. DASHBOARD mode
  uses its iOS companion (`ios/PhoneBox`: pairing, pinned TLS, panel WebView) and its web panel
  (`android/app/src/main/assets/www`). CI fetches them at the pinned commit in `.github/workflows/ios-v.yml`
  into `vendor/phonebox` (not committed); the only changes are leaving out its `@main` app file and icon, and
  `scripts/patch-phonebox.py`, which removes its options toolbar (a long press on the top-right corner opens the options).
  The licence ships inside the app as `PhoneBox-LICENSE.txt`.
- **FluidAudio** (https://github.com/FluidInference/FluidAudio), Swift package, for Kokoro on-device speech.
