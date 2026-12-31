import Foundation

/// Immutable geometry and navigation policy shared by the native reader and its
/// reproducible host tests. Never allocate a PDF-sized canvas just to fit a page.
public enum PDFPageLayout {
    public static func rasterBucket(for pixels: CGFloat) -> Int {
        guard pixels.isFinite else { return pixels == .infinity ? 3072 : 768 }
        if pixels <= 768 { return 768 }; if pixels <= 1280 { return 1280 }
        if pixels <= 1792 { return 1792 }; if pixels <= 2304 { return 2304 }; return 3072
    }

    /// Clamp both the long edge and total area. A huge PDF media box must not turn
    /// a pinch or rotation into an unbounded bitmap allocation.
    public static func rasterSize(page: CGSize, bucket: Int) -> CGSize? {
        guard page.width.isFinite, page.height.isFinite, page.width > 0, page.height > 0 else { return nil }
        let edge = CGFloat(min(3072, max(1, bucket))), aspect = min(page.width, page.height) / max(page.width, page.height)
        let long = min(edge, (5_000_000 / aspect).squareRoot())
        let large = max(1, floor(long)), small = max(1, floor(large * aspect))
        return page.width >= page.height ? CGSize(width: large, height: small) : CGSize(width: small, height: large)
    }

    public static func validPage(_ input: String, count: Int) -> Int? {
        guard count > 0, let page = Int(input.trimmingCharacters(in: .whitespacesAndNewlines)), page >= 1, page <= count else { return nil }
        return page
    }
}
