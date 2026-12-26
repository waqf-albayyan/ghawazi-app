"""Check the shipping app, widget, and Shortcut composition against the local edition policy."""
import argparse
import plistlib
from pathlib import Path
import subprocess
import sys

IOS = Path(__file__).resolve().parents[1] / "iOS App"
APP = IOS / "Ghawazi"
HOSTED_SETTINGS = ("SupabaseHost", "SupabaseAnonKey", "SupabasePinnedSPKIHashes")
HOSTED_ENTITLEMENTS = (
    "com.apple.developer.applesignin",
    "com.apple.developer.associated-domains",
    "com.apple.developer.devicecheck.appattest-environment",
)


def read_plist(path):
    with path.open("rb") as file:
        return plistlib.load(file)


def check_manifest(manifest, name):
    if manifest.get("NSPrivacyTracking") is not False or manifest.get("NSPrivacyTrackingDomains") != []:
        yield f"{name} must disable tracking"
    if manifest.get("NSPrivacyCollectedDataTypes") != []:
        yield f"{name} still declares collection"


def check_source():
    project = (IOS / "project.yml").read_text()
    for key in HOSTED_SETTINGS:
        if key + ":" in project:
            yield f"Generated project exposes {key}"
    for name in ("Ghawazi", "GhawaziWidgets"):
        entitlements = read_plist(IOS / "Config" / f"{name}.entitlements")
        for key in HOSTED_ENTITLEMENTS:
            if key in entitlements:
                yield f"{name} requests {key}"
        yield from check_manifest(read_plist(IOS / name / "PrivacyInfo.xcprivacy"), name)
    for path, forbidden in {
        "App/AppEnvironment.swift": ("StoreKit.Transaction.updates", "GoTrueAuthBackend(", "HTTPSyncClient(",
                                    "HTTPTelemetryUploader(", "HTTPProfileClient(", "HTTPAccountDeletionClient("),
        "Services/TrainingShareService.swift": ("SupabaseConfig.live(", "KeychainTokenStore("),
        "Services/WidgetSnapshotWriter.swift": ("KeychainEntitlementCacheStore.cachedTier(",),
        "Services/PurchaseService.swift": ("StoreKit.Transaction.currentEntitlements", "try await AppStore.sync("),
        "Services/LegacyServiceRights.swift": ("StoreKit.Transaction.currentEntitlements",),
        "App/RootTabView.swift": ("await env.syncNow(", "await env.refreshEntitlement("),
        "App/Intents/ForwardMessageIntent.swift": ("CloudAIComposition.", "KeychainTokenStore(", "cloudFallback:"),
    }.items():
        source = (APP / path).read_text()
        for call in forbidden:
            if call in source:
                yield f"{path} still uses {call}"


def check_archive(archive, bundle_id, group_id):
    app = archive / "Products" / "Applications" / "Ghawazi.app"
    widget = app / "PlugIns" / "GhawaziWidgets.appex"
    for bundle, identifier in ((app, bundle_id), (widget, bundle_id + ".widgets")):
        info = read_plist(bundle / "Info.plist")
        if info["CFBundleIdentifier"] != identifier:
            yield f"Unexpected identifier for {bundle.name}"
        for key in HOSTED_SETTINGS:
            if key in info:
                yield f"{bundle.name} contains {key}"
        yield from check_manifest(read_plist(bundle / "PrivacyInfo.xcprivacy"), bundle.name)
        signed = subprocess.check_output(["codesign", "-d", "--entitlements", "-", "--xml", str(bundle)],
                                         stderr=subprocess.DEVNULL)
        entitlements = plistlib.loads(signed)
        for key in HOSTED_ENTITLEMENTS:
            if key in entitlements:
                yield f"{bundle.name} signed for {key}"
        if info.get("GhawaziAppGroup") != group_id or group_id not in entitlements.get("com.apple.security.application-groups", []):
            yield f"{bundle.name} missing shared widget container"
        binary = (bundle / info["CFBundleExecutable"]).read_bytes()
        if b"api.ghawazi.net" in binary:
            yield f"{bundle.name} embeds the Ghawazi API host"
    if list(app.rglob("*.storekit")) or list(app.rglob("*.xctest")) or list(app.rglob("real-samples.json")):
        yield "Test material found in the application"


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--archive", type=Path)
    parser.add_argument("--bundle-id", default="org.example.ghawazi")
    parser.add_argument("--app-group")
    args = parser.parse_args()
    failures = list(check_source())
    if args.archive:
        failures.extend(check_archive(args.archive, args.bundle_id, args.app_group or "group." + args.bundle_id))
    if failures:
        sys.exit("\n".join(failures))
    print("Local edition checks passed" + (" including the signed archive" if args.archive else ""))
