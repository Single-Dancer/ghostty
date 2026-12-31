import SwiftUI

struct WorkspaceJobConfirmation: View {
    @ObservedObject var page: WorkspaceServicePage
    let request: WorkspaceJobInterrupt

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Interrupt this task?").font(.headline)
            Text(verbatim: request.source.title).lineLimit(2).truncationMode(.middle)
            ScrollView {
                Text(verbatim: request.command)
                    .font(.system(.callout, design: .monospaced))
                    .frame(maxWidth: .infinity, alignment: .leading)
            }.frame(maxHeight: 100)
            Text(verbatim: request.scope).monospacedDigit()
            HStack {
                Spacer()
                Button("Cancel") { page.confirmation = nil }.keyboardShortcut(.cancelAction)
                Button("Stop", role: .destructive) { page.confirmInterrupt(request) }
            }
        }
        .padding(20).frame(minWidth: 280, idealWidth: 360, maxWidth: 420)
    }
}
