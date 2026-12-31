import AppKit
import SwiftUI

// MARK: - About Fugue Window

final class FugueAboutWindowController {
    private let presenter = SingletonUtilityWindowController<NSWindow, FugueAboutView>()
    var window: NSWindow? { presenter.window }

    func present(version: String, build: String, makeVisible: Bool = true) {
        let view = FugueAboutView(version: version, build: build)
        presenter.present(
            makeVisible: makeVisible,
            activate: true,
            updateExisting: { _, host in
                host?.rootView = view
            },
            makeWindow: {
                NSWindow(
                    contentRect: NSRect(x: 0, y: 0, width: 300, height: 282),
                    styleMask: [.titled, .closable, .fullSizeContentView],
                    backing: .buffered,
                    defer: false
                )
            },
            configure: { win in
                win.title = "About Fugue"
                win.titleVisibility = .hidden
                win.titlebarAppearsTransparent = true
                win.isMovableByWindowBackground = true
                win.setAccessibilityIdentifier("fugue-about-window")
                win.center()
            },
            content: { _ in view }
        )
    }
}

struct FugueAboutView: View {
    private static let iconCache: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 2
        return cache
    }()

    let version: String
    let build: String
    @ObservedObject private var updater = FugueAppUpdater.shared
    @State private var copied = false

    private var appIcon: NSImage {
        let key = (Bundle.main.bundlePath + ":AppIcon") as NSString
        if let cached = Self.iconCache.object(forKey: key) {
            return cached
        }
        if let url = Bundle.main.url(forResource: "AppIcon", withExtension: "icns"),
           let image = NSImage(contentsOf: url) {
            Self.iconCache.setObject(image, forKey: key)
            return image
        }
        return NSApp?.applicationIconImage ?? NSImage(systemSymbolName: "terminal.fill", accessibilityDescription: "Fugue") ?? NSImage()
    }

    var body: some View {
        VStack(spacing: 12) {
            Spacer(minLength: 10)
            Image(nsImage: appIcon)
                .resizable()
                .interpolation(.high)
                .frame(width: 76, height: 76)
                .shadow(color: .black.opacity(0.16), radius: 8, y: 3)
            VStack(spacing: 4) {
                Text("Fugue")
                    .font(.system(size: 20, weight: .bold))
                Text("Version \(version) (\(build))")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            }
            Button {
                let text = "Fugue \(version) (\(build))\nmacOS \(ProcessInfo.processInfo.operatingSystemVersionString)"
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(text, forType: .string)
                copied = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
                    copied = false
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: copied ? "checkmark" : "doc.on.doc")
                        .font(.system(size: 11, weight: .semibold))
                    Text(L(copied ? "Copied Version Info" : "Copy Version Info"))
                        .font(.system(size: 12, weight: .medium))
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.08)))
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("fugue-about-copy-version")
            aboutUpdateControl
            Spacer(minLength: 12)
        }
        .frame(width: 300, height: 282)
    }

    @ViewBuilder
    private var aboutUpdateControl: some View {
        switch updater.phase {
        case .checking:
            HStack(spacing: 6) {
                ProgressView().controlSize(.small).scaleEffect(0.7)
                Text(L("Checking for updates"))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
        case .upToDate:
            HStack(spacing: 5) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 11))
                    .foregroundStyle(.green)
                Text(L("Fugue Is Up to Date"))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
        case .available(let v, let b, _):
            Button {
                updater.downloadUpdate()
            } label: {
                Label(L(format: "Download Update (%@ · %@)", v, b), systemImage: "arrow.down.circle.fill")
                    .font(.system(size: 11, weight: .medium))
            }
            .buttonStyle(.link)
            .accessibilityIdentifier("fugue-about-update-action")
        case .readyToInstall:
            Button {
                _ = updater.installUpdateNow()
            } label: {
                Label(L("Restart to Update Fugue"), systemImage: "shippingbox.fill")
                    .font(.system(size: 11, weight: .medium))
            }
            .buttonStyle(.link)
            .accessibilityIdentifier("fugue-about-update-action")
        case .downloading, .preparing, .installing:
            Text(L(updater.phase.menuItemTitle))
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
        case .pausedNetwork(let reason, _, _):
            Button {
                updater.continueDownload()
            } label: {
                Text(L(reason.subtitle) + " — " + L("Continue Download"))
                    .font(.system(size: 11))
            }
            .buttonStyle(.link)
            .accessibilityIdentifier("fugue-about-update-action")
        case .error(let msg, _):
            Button {
                updater.retry()
            } label: {
                Text(msg)
                    .font(.system(size: 11))
                    .foregroundStyle(.orange)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: 260)
            }
            .buttonStyle(.plain)
            .help(msg)
            .accessibilityIdentifier("fugue-about-update-action")
        case .idle:
            Button {
                updater.checkForUpdates()
            } label: {
                Text(L("Check for Updates..."))
                    .font(.system(size: 11))
            }
            .buttonStyle(.link)
            .accessibilityIdentifier("fugue-about-check-updates")
        }
    }
}
