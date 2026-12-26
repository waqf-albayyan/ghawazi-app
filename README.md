# Ghawazi · غوازي

Ghawazi is a bilingual personal finance app for iPhone. Record an expense, paste a bank alert for on-device parsing, review an import, or follow a budget. Omani rial amounts retain all three decimal places.

غوازي تطبيق لإدارة الأموال على آيفون بالعربية والإنجليزية. سجّل مصروفاتك، والصق إشعار البنك لاستخراج المبلغ على جهازك، وراجع المعاملة قبل اعتمادها. يحتفظ التطبيق بالخانات العشرية الثلاث للريال العُماني.

## Local edition 2.0

The app opens without a Ghawazi account or purchase. Local features include reports, budgeting, import, device recovery copies and encrypted backup export through Files. Apple’s on-device models are optional on supported devices. Server sync and hosted inference are disabled. This source release does not describe the availability of a store build or change any previous account.

الإصدار ٢٫٠ يعمل على جهازك دون حساب أو اشتراك. التقارير والميزانيات واستيراد المعاملات متاحة مجانًا. يمكنك حفظ نسخة احتياطية مشفّرة في «الملفات». لا يزامن هذا الإصدار بياناتك مع خوادم غوازي.

[Run the example](DEVELOPMENT.md) · [Privacy and data flows](PRIVACY.md) · [Contributing](CONTRIBUTING.md) · [Security](SECURITY.md) · [Changes](CHANGELOG.md)

| Area | Source |
|---|---|
| iPhone app, local stores and parser | [Ghawazi](iOS%20App/Ghawazi/) |
| Widget and shared summaries | [Widget](iOS%20App/GhawaziWidgets/) · [Snapshot store](iOS%20App/Ghawazi/Widgets/WidgetSnapshotStore.swift) |
| Settings and additional compiled sources | [comp](comp/) |
| Tests and invented examples | [Tests](iOS%20App/GhawaziTests/) · [Fixture rules](iOS%20App/GhawaziTests/Fixtures/README.md) |
| Project and configuration | [XcodeGen spec](iOS%20App/project.yml) |

The repository contains the active iPhone and widget sources. It excludes signing credentials, hosted deployments, historical server infrastructure, the retired Android port and private operational records. Compatibility types in the client support older data and tests. The project uses a separate example bundle identifier.

## License

The [Binjamshid Public Fork License, Version 1.0](LICENSE) covers the released software. It is source-available and restricts commercial use by or on behalf of for-profit organizations. Section 4 sets the public-source requirements and deadlines for modified versions, including private edits. Review the [third-party notices](THIRD_PARTY_NOTICES.md) and use a distinct identity for redistributed forks.
