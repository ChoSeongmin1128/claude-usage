import SwiftUI

struct ClaudeSetupSectionShell<Content: View>: View {
    private let content: Content

    init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: AppDesign.Space.content) {
            ProviderSettingsSectionHeader(
                provider: .claude,
                title: "Claude"
            )

            content
        }
    }
}
