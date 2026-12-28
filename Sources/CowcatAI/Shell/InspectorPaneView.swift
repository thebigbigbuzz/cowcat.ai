import SwiftUI

/// U1 Task 3c: trailing inspector. Hosts the status strip content that used
/// to sit at the bottom of the window, so nothing is lost when the custom
/// bottom strip is removed (R2.3/R3.2).
struct InspectorPaneView: View {
    @ObservedObject var chat: ChatModel
    @ObservedObject var modelServer: LMSServerStore
    @ObservedObject var panes: PaneStore

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                StatusStripView(chat: chat, modelServer: modelServer, panes: panes)
            }
            .padding(12)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}
