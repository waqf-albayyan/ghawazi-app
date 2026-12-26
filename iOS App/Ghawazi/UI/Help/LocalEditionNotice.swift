import SwiftUI

/// Shown after an update and always available from Help & Support.
struct LocalEditionNotice: View {
    var body: some View {
        Form {
            Section {
                Text("local.notice.everyone")
                Text("local.notice.processing")
            }
            Section {
                Text("local.notice.backup")
            } header: {
                Text("settings.hub.data.title")
            }
            Section {
                Text("local.notice.returning")
                Link("local.previous.help", destination: CustomerLinks.previousAccountURL)
            }
        }
        .navigationTitle("local.notice.title")
        .navigationBarTitleDisplayMode(.inline)
    }
}
