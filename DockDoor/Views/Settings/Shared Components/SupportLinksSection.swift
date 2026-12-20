import SwiftUI

struct SupportLinksSection: View {
    var body: some View {
        SettingsLinkRow(
            title: "Original Source Code (DockDoor)",
            description: "DockX is built on the open-source DockDoor project",
            icon: "chevron.left.forwardslash.chevron.right",
            iconColor: .purple,
            destination: Links.repository
        )
    }
}
