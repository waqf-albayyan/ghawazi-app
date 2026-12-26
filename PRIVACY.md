# Privacy in the local source edition

The app stores the ledger locally. It can read a pasted alert or an input from Shortcuts and apply on-device parsing. Compatible devices can also use Apple’s on-device models. A Ghawazi backend is not required. The local app composition disables server sync, cloud inference, training submissions and hosted telemetry.

The widget can read a limited summary through an App Group. Treat the widget as a separate visible surface and review its lock and privacy settings. Exported files, shared drafts, calendar entries, external links and email leave the app through the destination you choose. Files can include cloud storage. Keep backup passphrases separately and test recovery with synthetic data.

The links for previous account requests refer to earlier versions of the official service. Installing or removing a local build does not delete a previous server ledger. Review the [app manifest](iOS%20App/Ghawazi/PrivacyInfo.xcprivacy) and [widget manifest](iOS%20App/GhawaziWidgets/PrivacyInfo.xcprivacy) when changing data flows. Use [private reporting](SECURITY.md) for sensitive findings.
