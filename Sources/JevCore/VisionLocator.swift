import CoreGraphics
import Foundation

/// Returns a candidate in window-local points, top-left origin. Never authorizes an action.
public protocol VisionLocator: Sendable {
    func locate(control: String, in window: VisionWindow) async throws -> Frame?
}

public enum VisionError: Error, Sendable {
    case denied, invalidInput, budgetExceeded, timedOut, unavailable, invalidResponse
}

/// Only the capture boundary can attest to these facts. Check them afresh for each
/// capture. Never supply a display crop. For browsers supply only the page pixels.
public struct VisionWindow: Sendable {
    let image: CGImage
    let region: Frame

    /// region is the pictured area in window-local points, including the page offset.
    public init?(
        image: CGImage, region: Frame,
        visionEnabled: Bool?, consentThisSession: Bool?, singleWindowOrBrowserPageOnly: Bool?,
        isPrivate: Bool?, isBlocked: Bool?, hasPasswordField: Bool?, secureTyping: Bool?
    ) {
        guard visionEnabled == true, consentThisSession == true, singleWindowOrBrowserPageOnly == true,
              isPrivate == false, isBlocked == false, hasPasswordField == false, secureTyping == false,
              image.width > 0, image.height > 0, max(image.width, image.height) <= 1536,
              region.x >= 0, region.y >= 0, region.width > 0, region.height > 0,
              (region.x + region.width).isFinite, (region.y + region.height).isFinite else { return nil }
        self.image = image
        self.region = region
    }
}
