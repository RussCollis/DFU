import SwiftUI
import AppKit

@main struct MyApp: App {
    @State private var model = AppModel()
    @Environment(\.openURL) private var openURL

    var body: some Scene {
        Window("DFU Restore", id: "main") {
            ContentView()
                .environment(model)
        }
        .defaultSize(width: 1100, height: 780)
        // The navy sidebar runs to the top of the window, with the traffic lights over it.
        .windowStyle(.hiddenTitleBar)
        .commands {
            CommandGroup(replacing: .appInfo) {
                Button("About DFU Restore") { showAboutPanel() }
                Button("Acknowledgements") { model.page = .about }
            }
            CommandGroup(replacing: .help) {
                ForEach(Acknowledgement.all) { item in
                    Section(item.name) {
                        ForEach(item.sites) { site in
                            Button(site.title) { openURL(site.url) }
                        }
                    }
                }
            }
        }
    }

    /// Standard About panel, with the tool credits and their websites in the credits area.
    private func showAboutPanel() {
        let credits = NSMutableAttributedString()
        let body: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.labelColor]
        let bold: [NSAttributedString.Key: Any] = [.font: NSFont.boldSystemFont(ofSize: 11), .foregroundColor: NSColor.labelColor]
        let dim: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.secondaryLabelColor]

        credits.append(NSAttributedString(string: "Acknowledgements\n\n", attributes: bold))
        for item in Acknowledgement.all {
            credits.append(NSAttributedString(string: item.name + "\n", attributes: bold))
            credits.append(NSAttributedString(string: item.author + "\n", attributes: body))
            credits.append(NSAttributedString(string: item.licence + "\n", attributes: dim))
            for site in item.sites {
                credits.append(NSAttributedString(string: site.title + "\n",
                                                  attributes: body.merging([.link: site.url]) { $1 }))
            }
            credits.append(NSAttributedString(string: "\n", attributes: body))
        }
        let centred = NSMutableParagraphStyle()
        centred.alignment = .center
        credits.addAttribute(.paragraphStyle, value: centred, range: NSRange(location: 0, length: credits.length))

        NSApp.orderFrontStandardAboutPanel(options: [.credits: credits])
        NSApp.activate()
    }
}
