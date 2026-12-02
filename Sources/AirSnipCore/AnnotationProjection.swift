import CoreGraphics

package struct AnnotationCrop {
    package let pixelRect: CGRect
    package let origin: ASPoint

    package init?(selection: ASRect, scale: Double, imageWidth: Int, imageHeight: Int) {
        guard selection.width >= 1, selection.height >= 1 else { return nil }
        let requested = CGRect(x: (selection.minX * scale).rounded(.down), y: (selection.minY * scale).rounded(.down),
                               width: max(1, (selection.width * scale).rounded()), height: max(1, (selection.height * scale).rounded()))
        let clipped = requested.intersection(CGRect(x: 0, y: 0, width: imageWidth, height: imageHeight))
        guard !clipped.isEmpty else { return nil }
        pixelRect = clipped
        origin = ASPoint(clipped.minX / scale, clipped.minY / scale)
    }
}

/// Maps top-down document points onto the displayed image, not the viewport crop.
package struct AnnotationProjection {
    package static let identity = AnnotationProjection(origin: ASPoint(0, 0), scale: CGSize(width: 1, height: 1))
    package let origin: ASPoint
    package let scale: CGSize

    package init(origin: ASPoint, scale: CGSize) {
        self.origin = origin
        self.scale = scale
    }

    package var transform: CGAffineTransform {
        CGAffineTransform(translationX: origin.x, y: origin.y).scaledBy(x: scale.width, y: scale.height)
    }

    package var minimumScale: Double { min(scale.width, scale.height) }

    package func canvasPoint(_ point: ASPoint) -> ASPoint {
        ASPoint(origin.x + point.x * scale.width, origin.y + point.y * scale.height)
    }

    package func documentPoint(_ point: ASPoint) -> ASPoint {
        ASPoint((point.x - origin.x) / scale.width, (point.y - origin.y) / scale.height)
    }

    package func canvasRect(_ rect: ASRect) -> ASRect {
        let start = canvasPoint(ASPoint(rect.minX, rect.minY))
        return ASRect(x: start.x, y: start.y, width: rect.width * scale.width, height: rect.height * scale.height)
    }

    package func documentRect(_ rect: ASRect) -> ASRect {
        let start = documentPoint(ASPoint(rect.minX, rect.minY))
        return ASRect(x: start.x, y: start.y, width: rect.width / scale.width, height: rect.height / scale.height)
    }
}
