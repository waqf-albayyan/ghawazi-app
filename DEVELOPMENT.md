# Run Ghawazi locally

Use macOS, Xcode with the iOS SDK, an installed iPhone simulator and XcodeGen. The deployment target is iOS 17. From the repository root run

```sh
(cd "iOS App" && xcodegen generate)
open "iOS App/Ghawazi.xcodeproj"
```

Choose the **Ghawazi** scheme, an iPhone simulator and Debug. The [project specification](iOS%20App/project.yml) generates the app, widget and test targets. Regenerate after changing the spec or adding files. Signing is disabled for simulator builds. A fork for a physical device needs its own bundle ID, signing team, matching App Group and entitlements. Set `GHAWAZI_BUNDLE_ID`, `GHAWAZI_APP_GROUP` and your signing team before device use. Keep credentials and signing material outside Git.

## Try a transaction

Use a fresh simulator with invented data. Open Transactions, choose **+** and enter a manual expense for OMR 1.250 in an OMR account. Verify the saved amount and the account balance. To try the parser, choose the paste option, copy a synthetic message from [the examples](iOS%20App/GhawaziTests/Fixtures/Meethaq/format-samples.json) and compare the preview against its expected values. A preview can require review.

## Check a change

```sh
python3 -B scripts/check-local-edition.py
python3 -B scripts/check-fixtures.py
bash scripts/check-localization.sh
```

For the app tests, use Test Navigator or the [CI command](.github/workflows/ci.yml) with the name of an installed iPhone simulator. Check that the requested test cases actually ran. Keep real accounts, bank messages and backups out of tests and support reports. Test Arabic and English independently after user-facing changes.
