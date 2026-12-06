import SwiftUI
import AppKit

/// Single shared service instance so the menu-bar UI and the
/// `--panel-test` debug window (if used) never run two pollers.
@MainActor
enum AppServices {
    static let service = ContainerService()
}

@main
struct ContainerBarApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var service: ContainerService

    init() {
        if CommandLine.arguments.contains("--dump") {
            runDumpMode() // Exits; the instance lock only guards long-running UI instances.
        }
        InstanceLock.acquireOrExit()
        _service = StateObject(wrappedValue: AppServices.service)
    }

    var body: some Scene {
        MenuBarExtra {
            MenuPanelView()
                .environmentObject(service)
                .onAppear { service.startIfNeeded() }
        } label: {
            MenuBarLabel(service: service)
                // The label is created at launch; the panel content only when
                // the user opens the panel. Monitoring must run in the
                // background regardless (flaps, notifications, history),
                // so start polling when the label appears.
                .onAppear { service.startIfNeeded() }
        }
        .menuBarExtraStyle(.window)
    }
}

// MARK: - Panel test window (debug)

/// `ContainerBar --panel-test` renders the exact MenuPanelView in a regular
/// titled window. Menu-bar panels can't be opened or inspected
/// programmatically, but a titled window can (accessibility, cursor moves,
/// screenshots, window-frame reads), which makes the hover/auto-size
/// resize behavior verifiable end to end.
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        guard CommandLine.arguments.contains("--panel-test") else { return }
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 460, height: 520),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.title = "ContainerBar Panel Test"
        // NSHostingController drives the window's content size from the
        // SwiftUI view's preferred size — the same behavior as the
        // menu-bar window.
        let hostingController = NSHostingController(rootView: MenuPanelView().environmentObject(AppServices.service))
        hostingController.sizingOptions = [.preferredContentSize]
        window.contentViewController = hostingController
        // Put the window on the screen the user is working at (the one
        // under the mouse), which is also the one Orca drives.
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main
        if let screen {
            let visible = screen.visibleFrame
            window.setFrameOrigin(NSPoint(x: visible.minX + 100, y: visible.maxY - window.frame.height - 100))
        } else {
            window.center()
        }
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        AppServices.service.startIfNeeded()
        DebugLog.line("panel-test window opened")
    }
}

/// The status item. The glyph itself is the at-a-glance status:
///   shippingbox                  nothing running
///   shippingbox.fill + N         N containers running
///   shippingbox (hollow)         container services are stopped
///   exclamationmark.triangle (red)  a container is crash-looping
struct MenuBarLabel: View {
    @ObservedObject var service: ContainerService
    @State private var loggedCrashLoop = false

    var body: some View {
        HStack(spacing: 3) {
            // Crash loops get their own unmistakable alarm glyph: the SF
            // Symbols set has no shippingbox.badge.* / shippingbox.slash
            // variants, so a red triangle reads better than a box with a
            // missing badge. (If the menu bar flattens the label to a
            // template image the shape alone still reads as an alarm.)
            if isCrashLooping {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(.red)
            } else {
                Image(systemName: symbolName)
                    .foregroundStyle(iconColor)
            }
            if service.runningCount > 0 {
                Text("\(service.runningCount)")
                    .font(.system(size: 10, weight: .bold))
            }
        }
        .onChange(of: isCrashLooping) { _, crashing in
            if crashing != loggedCrashLoop {
                loggedCrashLoop = crashing
                DebugLog.line("menubar: crash-loop state = \(crashing)")
            }
        }
    }

    private var isCrashLooping: Bool {
        service.containers.contains { service.isCrashLooping(for: $0.id) }
    }

    private var symbolName: String {
        if let system = service.system, !system.isRunning {
            return "shippingbox" // hollow = service stopped
        }
        return service.runningCount > 0 ? "shippingbox.fill" : "shippingbox"
    }

    private var iconColor: Color {
        if let system = service.system, !system.isRunning { return .secondary }
        return .primary
    }
}
