import SwiftUI

struct ConnectAssistantSheet: View {
  @ObservedObject var mcpVM: RelayMCPViewModel
  @Binding var isPresented: Bool
  let open: (EditorTarget) -> Void

  var body: some View {
    VStack(spacing: 0) {
      ScrollView {
        VStack(alignment: .leading, spacing: 16) {
          CloudPairingAndGrantsCard(mcpVM: mcpVM, showsHistory: false)
          Label(
            "Local MCP is free on this Mac. Remote assistants use Cloud Bridge.",
            systemImage: "info.circle"
          )
          .foregroundStyle(.secondary)
          .fixedSize(horizontal: false, vertical: true)
          DisclosureGroup("Advanced") {
            HStack {
              Button("Local access…") { navigate(.localMCP) }
              Button("Cloud Bridge settings…") { navigate(.cloudBridge) }
              Spacer()
            }.padding(.top, 6)
          }
        }.padding(20)
      }
      Divider()
      HStack {
        Spacer()
        Button("Done") { isPresented = false }.keyboardShortcut(.cancelAction)
      }.padding()
    }.frame(width: 580, height: 460)
      .onChange(of: mcpVM.incomingReview, initial: true) { _, review in
        if review != nil { isPresented = false }
      }
  }

  private func navigate(_ section: RelayEditor) {
    isPresented = false
    open(EditorTarget(section))
  }
}
