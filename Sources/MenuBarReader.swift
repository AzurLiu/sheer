// Reads the frontmost app's menu titles and their exact frames through the Accessibility API.

import AppKit
import ApplicationServices

struct MenuTitle: Equatable {
    enum Kind { case apple, appName, normal }
    let title: String
    let frame: CGRect      // global CG coordinates (top-left origin)
    let kind: Kind
    let selected: Bool
    let enabled: Bool
}

private func axCopy(_ el: AXUIElement, _ attr: String) -> CFTypeRef? {
    var v: CFTypeRef?
    return AXUIElementCopyAttributeValue(el, attr as CFString, &v) == .success ? v : nil
}

private func axPoint(_ v: CFTypeRef?) -> CGPoint? {
    guard let v, CFGetTypeID(v) == AXValueGetTypeID() else { return nil }
    var p = CGPoint.zero
    return AXValueGetValue(v as! AXValue, .cgPoint, &p) ? p : nil
}

private func axSize(_ v: CFTypeRef?) -> CGSize? {
    guard let v, CFGetTypeID(v) == AXValueGetTypeID() else { return nil }
    var s = CGSize.zero
    return AXValueGetValue(v as! AXValue, .cgSize, &s) ? s : nil
}

private let axCallback: AXObserverCallback = { _, _, _, refcon in
    guard let refcon else { return }
    Unmanaged<MenuBarReader>.fromOpaque(refcon).takeUnretainedValue().scheduleRefresh()
}

/// AX can report an empty or half-built menu while the frontmost app changes.
/// Bridge only a brief gap following a drawable menu. A persistent icon-only
/// menu still belongs to macOS. Use a fixed deadline even if AX keeps notifying.
struct MenuTransition {
    private(set) var items: [MenuTitle] = []
    private var waitingSince: TimeInterval?
    private let grace: TimeInterval = 0.4

    static func drawable(_ entries: [MenuTitle]) -> Bool {
        !entries.isEmpty && entries.dropFirst().allSatisfy { !$0.title.isEmpty }
    }

    mutating func receive(_ next: [MenuTitle], at now: TimeInterval) -> TimeInterval? {
        let ready = Self.drawable(next) && next.contains { $0.kind == .appName }
        if !ready && Self.drawable(items) {
            let start = waitingSince ?? now
            waitingSince = start
            let elapsed = now - start
            if elapsed < grace {
                // Don't leave the previous app's labels over the new app's menus.
                // Keep the Apple menu and any titles already reported by AX.
                if elapsed >= 0.04, let apple = items.first, apple.kind == .apple {
                    let current = next.filter { $0.kind == .apple || !$0.title.isEmpty }
                    if current.first?.kind == .apple {
                        items = current
                    } else {
                        items = [MenuTitle(title: apple.title, frame: apple.frame, kind: .apple,
                                           selected: false, enabled: true)]
                    }
                }
                return min(grace - elapsed, elapsed < 0.1 ? 0.02 : 0.05)
            }
        }
        waitingSince = nil
        items = next
        return nil
    }
}

final class MenuBarReader {
    var onChange: (() -> Void)?
    private var transition = MenuTransition()
    private var retry: DispatchWorkItem?
    var items: [MenuTitle] { transition.items }
    private var appElement: AXUIElement?
    private var observer: AXObserver?
    private var pending = false

    /// True when every menu can be redrawn as text. Some apps put icons instead of titles in the
    /// menu bar; Sheer can't redraw those, so it falls back to the system menu bar for that app.
    var isDrawable: Bool {
        MenuTransition.drawable(items)
    }

    func attach(to app: NSRunningApplication?) {
        detach()
        guard AXIsProcessTrusted() else { update([], trusted: false); return }
        guard let app else { update([]); return }
        let pid = app.processIdentifier
        let el = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(el, 0.25)
        appElement = el

        var obs: AXObserver?
        if AXObserverCreate(pid, axCallback, &obs) == .success, let obs {
            let ref = Unmanaged.passUnretained(self).toOpaque()
            for n in [kAXMenuOpenedNotification, kAXMenuClosedNotification,
                      kAXMenuItemSelectedNotification, kAXTitleChangedNotification,
                      kAXUIElementDestroyedNotification, kAXCreatedNotification] {
                AXObserverAddNotification(obs, el, n as CFString, ref)
            }
            CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(obs), .commonModes)
            observer = obs
        }
        refresh()
    }

    func detach() {
        retry?.cancel()
        retry = nil
        if let observer {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .commonModes)
        }
        observer = nil
        appElement = nil
    }

    /// Coalesce bursts of notifications; the "selected" state sometimes updates just after the
    /// notification arrives, so read once more a moment later.
    func scheduleRefresh() {
        guard !pending else { return }
        pending = true
        DispatchQueue.main.async { [weak self] in
            self?.pending = false
            self?.refresh()
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.06) { self?.refresh() }
        }
    }

    func refresh() {
        guard AXIsProcessTrusted() else { update([], trusted: false); return }
        guard let el = appElement else { update([]); return }
        guard let barRef = axCopy(el, kAXMenuBarAttribute), CFGetTypeID(barRef) == AXUIElementGetTypeID() else {
            update([]); return
        }
        let bar = barRef as! AXUIElement
        guard let children = axCopy(bar, kAXChildrenAttribute) as? [AXUIElement] else { update([]); return }

        let attrs = [kAXTitleAttribute, kAXPositionAttribute, kAXSizeAttribute,
                     kAXSelectedAttribute, kAXEnabledAttribute] as CFArray
        var result: [MenuTitle] = []
        for (i, child) in children.enumerated() {
            var values: CFArray?
            guard AXUIElementCopyMultipleAttributeValues(child, attrs, [], &values) == .success,
                  let arr = values as? [AnyObject], arr.count == 5 else { continue }
            let title = arr[0] as? String ?? ""
            guard let pos = axPoint(arr[1]), let size = axSize(arr[2]), size.width > 1, size.height > 1 else { continue }
            let kind: MenuTitle.Kind = i == 0 ? .apple : (i == 1 ? .appName : .normal)
            result.append(MenuTitle(title: title, frame: CGRect(origin: pos, size: size), kind: kind,
                                    selected: (arr[3] as? Bool) ?? false, enabled: (arr[4] as? Bool) ?? true))
        }
        update(result)
    }

    private func update(_ new: [MenuTitle], trusted: Bool = true) {
        let previous = items
        if !trusted { transition = MenuTransition() }
        if let delay = transition.receive(new, at: ProcessInfo.processInfo.systemUptime) {
            scheduleRetry(after: delay)
        } else {
            retry?.cancel()
            retry = nil
        }
        guard previous != items else { return }
        Debug.write(items.map { "\($0.title)\t\($0.frame)\tsel=\($0.selected)" }.joined(separator: "\n"), "menus.txt")
        onChange?()
    }

    private func scheduleRetry(after delay: TimeInterval) {
        guard retry == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.retry = nil
            if self.appElement == nil, let app = NSWorkspace.shared.menuBarOwningApplication {
                self.attach(to: app)
            } else {
                self.refresh()
            }
        }
        retry = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: work)
    }
}
