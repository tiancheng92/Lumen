import SwiftUI

@MainActor
protocol PanelPage: View {
    var panel: SearchPanel { get }
    var pageTitle: String { get }
    var canRemember: Bool { get }
    var actionsVisible: Bool { get }
    func show(restoring: NSView?, opening: Bool)
    func leave() -> Bool
    func back()
    func lostFocus()
    func handle(_ event: NSEvent, equivalent: Bool) -> Bool
}

extension PanelPage {
    var canRemember: Bool { true }
    var actionsVisible: Bool { false }

    func show(restoring: NSView?, opening: Bool) {
        panel.displayTool(self, restoring: restoring)
    }

    func leave() -> Bool { true }

    func back() {
        if panel.canGoBackToSearch { panel.present(nil) }
        else { panel.dismiss(restoreFocus: true) }
    }

    func lostFocus() { panel.dismiss() }

    func handle(_ event: NSEvent, equivalent: Bool) -> Bool {
        navigate(event, equivalent: equivalent)
    }

    func navigate(_ event: NSEvent, equivalent: Bool, closeOnReturn: Bool = false) -> Bool {
        if equivalent {
            guard event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command,
                  event.keyCode == 13 || (closeOnReturn && [36, 76].contains(event.keyCode)) else { return false }
        } else if event.keyCode != 53 { return false }
        if !event.isARepeat { back() }
        return true
    }
}
