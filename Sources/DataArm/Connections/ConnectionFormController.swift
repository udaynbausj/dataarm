import AppKit
import DataArmCore
import SwiftUI

/// Hosts the SwiftUI connection form as a sheet.
@MainActor
final class ConnectionFormController: NSHostingController<ConnectionFormView> {
    let model: ConnectionFormModel

    init(model: ConnectionFormModel) {
        self.model = model
        super.init(rootView: ConnectionFormView(model: model))
        preferredContentSize = NSSize(width: 540, height: 700)
        sizingOptions = []
    }

    @MainActor required dynamic init?(coder: NSCoder) { fatalError() }
}
