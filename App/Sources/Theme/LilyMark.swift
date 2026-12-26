import SwiftUI

/// The flower on Lily's icon, as its layers in `AppIcon.icon` draw it
nonisolated struct LilyMark: Shape {
    private static let flower: Path = {
        let stems = SVGPath.parse(
            "M 478 845 C 494 786 500 726 498 677 C 520 674 543 669 564 661 C 644 635 716 585 753 518 C 774 479 813 474 844 503 C 826 431 778 380 729 392 C 688 401 629 548 564 661"
            + " M 476 655 C 374 627 290 553 265 458 C 255 415 218 401 180 420 C 215 357 273 317 319 341 C 363 364 405 578 476 655"
            + " M 474 536 C 449 459 429 340 425 225 M 503 528 C 514 439 536 320 565 213 M 532 540 C 579 469 631 374 690 283"
        ).strokedPath(StrokeStyle(lineWidth: 38, lineCap: .round, lineJoin: .round))
        var tips = Path()
        for point in [CGPoint(x: 425, y: 225), CGPoint(x: 565, y: 213), CGPoint(x: 690, y: 283)] {
            tips.addEllipse(in: CGRect(x: point.x - 35, y: point.y - 35, width: 70, height: 70))
        }
        // A union, as the tips wind against the stems and would cut holes in them
        return stems.union(tips)
    }()

    func path(in rect: CGRect) -> Path {
        Self.flower.applying(
            CGAffineTransform(translationX: rect.minX, y: rect.minY).scaledBy(x: rect.width / 1024, y: rect.height / 1024)
        )
    }
}
