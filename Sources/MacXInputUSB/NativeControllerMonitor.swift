import Foundation
import GameController

/// Read-only information about a controller exposed by macOS GameController.
public struct NativeControllerSnapshot: Equatable, Sendable {
  public let vendorName: String
  public let productCategory: String

  public init(vendorName: String, productCategory: String) {
    self.vendorName = vendorName
    self.productCategory = productCategory
  }

  public var displayName: String {
    productCategory.isEmpty ? vendorName : "\(vendorName) (\(productCategory))"
  }
}

/// Lists native macOS controllers without opening USB devices or changing their input handlers.
public final class NativeControllerMonitor: @unchecked Sendable {
  public init() {}

  public func controllers() -> [NativeControllerSnapshot] {
    GCController.controllers().map { controller in
      NativeControllerSnapshot(
        vendorName: controller.vendorName ?? "Unknown Game Controller",
        productCategory: controller.productCategory
      )
    }.sorted {
      if $0.vendorName != $1.vendorName { return $0.vendorName < $1.vendorName }
      return $0.productCategory < $1.productCategory
    }
  }
}
