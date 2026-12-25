//
//  AccentNavigationBarTint.swift
//  Eclipse
//
//  Keeps UIKit's native navigation back indicator in sync with Eclipse's
//  selected accent, including SwiftUI navigation destinations.
//

#if os(iOS) && !targetEnvironment(macCatalyst)
import SwiftUI
import UIKit

struct AccentNavigationBarTint: UIViewControllerRepresentable {
    let color: UIColor

    func makeUIViewController(context: Context) -> AccentNavigationBarTintController {
        let controller = AccentNavigationBarTintController()
        controller.tintColor = color
        return controller
    }

    func updateUIViewController(_ controller: AccentNavigationBarTintController, context: Context) {
        controller.tintColor = color
        controller.applyTintToNavigationController()
    }
}

final class AccentNavigationBarTintController: UIViewController {
    var tintColor: UIColor = .systemBlue

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        applyTintToNavigationController()
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        applyTintToNavigationController()
    }

    override func didMove(toParent parent: UIViewController?) {
        super.didMove(toParent: parent)
        applyTintToNavigationController()
    }

    func applyTintToNavigationController() {
        let color = tintColor
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            var current: UIViewController? = self
            while let controller = current {
                if let navigationController = controller as? UINavigationController {
                    navigationController.navigationBar.tintColor = color
                    return
                }
                if let navigationController = controller.navigationController {
                    navigationController.navigationBar.tintColor = color
                    return
                }
                current = controller.parent
            }
        }
    }
}
#endif
