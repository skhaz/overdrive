import AppKit
import SwiftUI

enum About {
    static let repository = URL(string: "https://github.com/skhaz/overdrive")!
    static let issues = URL(string: "https://github.com/skhaz/overdrive/issues")!
    static let releases = URL(string: "https://github.com/skhaz/overdrive/releases")!

    static var version: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.0.0"
    }

    static let credits: LocalizedStringKey = """
    Lyrics from [LRCLIB](https://lrclib.net) and [lyrics.ovh](https://lyrics.ovh). \
    Scrobbles with [Last.fm](https://www.last.fm). Setlists from [setlist.fm](https://www.setlist.fm). \
    Music videos from [YouTube](https://www.youtube.com). \
    App icon “[iPod Orange](https://macosicons.com/icon/ipod-orange-siHDxmuV8f)” by p_bluealt. \
    GitHub mark from [Primer Octicons](https://github.com/primer/octicons).
    """

    static let github = """
    <svg xmlns="http://www.w3.org/2000/svg" width="24" height="24" viewBox="0 0 24 24"><path d="M10.226 17.284c-2.965-.36-5.054-2.493-5.054-5.256 0-1.123.404-2.336 1.078-3.144-.292-.741-.247-2.314.09-2.965.898-.112 2.111.36 2.83 1.01.853-.269 1.752-.404 2.853-.404 1.1 0 1.999.135 2.807.382.696-.629 1.932-1.1 2.83-.988.315.606.36 2.179.067 2.942.72.854 1.101 2 1.101 3.167 0 2.763-2.089 4.852-5.098 5.234.763.494 1.28 1.572 1.28 2.807v2.336c0 .674.561 1.056 1.235.786 4.066-1.55 7.255-5.615 7.255-10.646C23.5 6.188 18.334 1 11.978 1 5.62 1 .5 6.188.5 12.545c0 4.986 3.167 9.12 7.435 10.669.606.225 1.19-.18 1.19-.786V20.63a2.9 2.9 0 0 1-1.078.224c-1.483 0-2.359-.808-2.987-2.313-.247-.607-.517-.966-1.034-1.033-.27-.023-.359-.135-.359-.27 0-.27.45-.471.898-.471.652 0 1.213.404 1.797 1.235.45.651.921.943 1.483.943.561 0 .92-.202 1.437-.719.382-.381.674-.718.944-.943"/></svg>
    """

    static let mark: NSImage = {
        let image = NSImage(data: Data(github.utf8)) ?? NSImage()
        image.isTemplate = true
        return image
    }()
}

struct AboutView: View {
    var body: some View {
        ScrollView {
            AboutCard()
                .frame(maxWidth: 420)
                .padding(40)
                .frame(maxWidth: .infinity)
        }
        .modifier(Selected(tracks: []))
    }
}

struct AboutCard: View {
    var check = true
    @Environment(\.openURL) private var openURL
    @State private var update = Update.State.checking

    var body: some View {
            VStack(spacing: 16) {
                Image(nsImage: NSApplication.shared.applicationIconImage)
                    .resizable()
                    .frame(width: 128, height: 128)
                    .shadow(radius: 4, y: 2)

                VStack(spacing: 4) {
                    Text("Overdrive").font(.largeTitle.bold())
                    HStack(spacing: 6) {
                        Text("Version \(About.version)").foregroundStyle(.secondary).textSelection(.enabled)
                        UpdateBadge(state: update) { open($0) }
                    }
                    .frame(height: 20)
                }
                .task {
                    guard check else { return update = .unknown }

                    update = await Update.check(current: About.version)
                }

                Text("A music player for the music that is already on your Mac.")
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.secondary)

                Button { open(About.repository) } label: {
                    Label {
                        Text("View on GitHub")
                    } icon: {
                        Image(nsImage: About.mark).resizable().frame(width: 16, height: 16)
                    }
                    .padding(.horizontal, 6)
                }
                .controlSize(.large)
                .buttonStyle(.borderedProminent)

                Text("[Report an Issue](\(About.issues.absoluteString))   ·   [Releases](\(About.releases.absoluteString))")
                    .tint(.blue)
                    .environment(\.openURL, OpenURLAction { url in
                        Log.app.info("open link", metadata: ["url": "\(url.absoluteString)"])
                        return .systemAction
                    })

                Text(About.credits)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .tint(.blue)
                    .multilineTextAlignment(.center)
                    .environment(\.openURL, OpenURLAction { url in
                        Log.app.info("open link", metadata: ["url": "\(url.absoluteString)"])
                        return .systemAction
                    })
            }
    }

    private func open(_ url: URL) {
        Log.app.info("open link", metadata: ["url": "\(url.absoluteString)"])
        openURL(url)
    }
}

struct UpdateBadge: View {
    let state: Update.State
    let open: (URL) -> Void

    var body: some View {
        switch state {
        case .checking:
            Image(systemName: "arrow.triangle.2.circlepath")
                .foregroundStyle(.blue)
                .symbolEffect(.rotate, options: .repeat(.continuous))
                .help("Looking for a new version")
        case .current:
            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green).help("This is the latest version")
        case .available(let release):
            Text("[Version \(release.version) is available](\(release.url.absoluteString))")
                .tint(.blue)
                .environment(\.openURL, OpenURLAction { url in
                    open(url)
                    return .handled
                })
        case .unknown:
            EmptyView()
        }
    }
}
