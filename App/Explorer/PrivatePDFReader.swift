import FileManagerCore
import SwiftUI
import UIKit
import Vision

/// Only the visible page and iPadOS's immediate paging neighbours obtain views.
/// There is no ForEach over every page of a long private book.
struct PrivatePDFReader: View {
    let document: SeekablePrivatePDF
    @State private var page = 1
    @State private var jump = false
    @State private var input = ""
    @State private var reading = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        PrivatePDFPager(document: document, page: $page, reduceMotion: reduceMotion)
            .safeAreaInset(edge: .bottom, spacing: 0) {
                HStack(spacing: 18) {
                    Button { if page > 1 { page -= 1 } } label: { Image(systemName: "chevron.backward") }
                        .accessibilityLabel("Previous page").disabled(page <= 1)
                    Button { input = String(page); jump = true } label: {
                        Text("Page \(page) of \(document.pageCount)").font(.callout.weight(.semibold)).monospacedDigit()
                    }.accessibilityHint("Jump to a page")
                    Button { if page < document.pageCount { page += 1 } } label: { Image(systemName: "chevron.forward") }
                        .accessibilityLabel("Next page").disabled(page >= document.pageCount)
                    Divider().frame(height: 20)
                    Button { reading = true } label: { Image(systemName: "text.magnifyingglass") }
                        .accessibilityLabel("Read or search this page")
                }.buttonStyle(.borderless).padding(.horizontal).frame(maxWidth: .infinity, minHeight: 48).background(.bar)
            }
            .alert("Go to page", isPresented: $jump) {
                TextField("1–\(document.pageCount)", text: $input).keyboardType(.numberPad)
                Button("Go") { if let requested = PDFPageLayout.validPage(input, count: document.pageCount) { page = requested } }
                    .disabled(PDFPageLayout.validPage(input, count: document.pageCount) == nil)
                Button("Cancel", role: .cancel) {}
            }
            .sheet(isPresented: $reading) { PrivatePDFPageText(document: document, page: page) }
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)) { _ in
                Task { await document.dropCachedPages() }
            }
    }


}

/// Recognition is opt-in and limited to this page. The results and the user's
/// search are never persisted; sweeping an entire book for OCR would be costly.
private struct PrivatePDFPageText: View {
    let document: SeekablePrivatePDF, page: Int
    @State private var lines: [String]?
    @State private var query = ""
    @State private var failure: String?
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            Group {
                if let lines {
                    let matches = query.isEmpty ? lines : lines.filter { $0.localizedStandardContains(query) }
                    if matches.isEmpty {
                        if query.isEmpty { ContentUnavailableView("No readable text", systemImage: "text.viewfinder", description: Text("This page may contain only images.")) }
                        else { ContentUnavailableView.search(text: query) }
                    } else {
                        ScrollView { Text(matches.joined(separator: "\n")).frame(maxWidth: .infinity, alignment: .leading).textSelection(.enabled).padding() }
                    }
                } else if let failure { ContentUnavailableView("Couldn’t read this page", systemImage: "text.viewfinder", description: Text(failure)) }
                else { ProgressView("Reading this page…") }
            }.appNavigationTitle("Page \(page) text").navigationBarTitleDisplayMode(.inline)
                .searchable(text: $query, prompt: "Find text on this page")
                .toolbar { ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } } }
        }.presentationDragIndicator(.visible)
            .task(id: page) {
                do {
                    let image = try await document.image(page: page, pixels: 1792)
                    var request = RecognizeTextRequest(); request.recognitionLevel = .accurate; request.automaticallyDetectsLanguage = true
                    let results = try await request.perform(on: image, orientation: .up)
                    try Task.checkCancellation(); lines = results.prefix(4096).compactMap { $0.topCandidates(1).first?.string }
                } catch is CancellationError {} catch { if !Task.isCancelled { failure = error.localizedDescription } }
            }
    }
}

private struct PrivatePDFPager: UIViewControllerRepresentable {
    let document: SeekablePrivatePDF
    @Binding var page: Int
    let reduceMotion: Bool
    func makeCoordinator() -> Coordinator { Coordinator(self) }
    func makeUIViewController(context: Context) -> UIPageViewController {
        let controller = UIPageViewController(transitionStyle: .scroll, navigationOrientation: .horizontal)
        controller.dataSource = context.coordinator; controller.delegate = context.coordinator
        controller.setViewControllers([context.coordinator.leaf(page)], direction: .forward, animated: false)
        return controller
    }
    func updateUIViewController(_ ui: UIPageViewController, context: Context) {
        context.coordinator.parent = self; context.coordinator.synchronize(ui)
    }
    static func dismantleUIViewController(_ ui: UIPageViewController, coordinator: Coordinator) {
        coordinator.alive = false; ui.dataSource = nil; ui.delegate = nil
        for case let page as PrivatePDFPageController in ui.viewControllers ?? [] { page.discard() }
    }

    @MainActor final class Coordinator: NSObject, UIPageViewControllerDataSource, UIPageViewControllerDelegate {
        var parent: PrivatePDFPager, alive = true
        private var turning = false, interactiveOrigin: Int?
        init(_ parent: PrivatePDFPager) { self.parent = parent }
        func leaf(_ n: Int) -> PrivatePDFPageController { PrivatePDFPageController(document: parent.document, page: n) }
        func synchronize(_ ui: UIPageViewController) {
            guard alive, !turning, let shown = (ui.viewControllers?.first as? PrivatePDFPageController)?.number,
                  shown != parent.page, (1...parent.document.pageCount).contains(parent.page) else { return }
            turning = true
            // A distant jump is immediate; one-step changes use the system's native
            // page transition. Never stack competing animations on rapid taps.
            let adjacent = abs(parent.page - shown) == 1
            ui.setViewControllers([leaf(parent.page)], direction: parent.page > shown ? .forward : .reverse,
                                  animated: adjacent && !parent.reduceMotion && ui.view.window != nil) { [weak self, weak ui] _ in
                guard let self, self.alive, let ui else { return }; self.turning = false; self.synchronize(ui)
            }
        }
        func pageViewController(_ pageViewController: UIPageViewController, viewControllerBefore viewController: UIViewController) -> UIViewController? {
            guard let current = viewController as? PrivatePDFPageController, current.number > 1 else { return nil }; return leaf(current.number - 1)
        }
        func pageViewController(_ pageViewController: UIPageViewController, viewControllerAfter viewController: UIViewController) -> UIViewController? {
            guard let current = viewController as? PrivatePDFPageController, current.number < parent.document.pageCount else { return nil }; return leaf(current.number + 1)
        }
        func pageViewController(_ pageViewController: UIPageViewController, willTransitionTo pendingViewControllers: [UIViewController]) {
            turning = true; interactiveOrigin = parent.page
        }
        func pageViewController(_ pageViewController: UIPageViewController, didFinishAnimating finished: Bool,
                                previousViewControllers: [UIViewController], transitionCompleted completed: Bool) {
            guard alive else { return }; turning = false
            // An explicit jump during a swipe takes precedence over the gesture.
            if parent.page == interactiveOrigin, completed, let current = pageViewController.viewControllers?.first as? PrivatePDFPageController {
                parent.page = current.number
            }
            interactiveOrigin = nil; synchronize(pageViewController)
        }
    }
}

@MainActor private final class PrivatePDFPageController: UIViewController, UIScrollViewDelegate {
    let document: SeekablePrivatePDF, number: Int
    private let scroll = UIScrollView(), canvas = UIImageView(), spinner = UIActivityIndicatorView(style: .medium), errorLabel = UILabel()
    private var task: Task<Void, Never>?, requested: Int?, visible = false
    private var lastSize: CGSize = .zero
    init(document: SeekablePrivatePDF, page: Int) { self.document = document; number = page; super.init(nibName: nil, bundle: nil) }
    required init?(coder: NSCoder) { nil }
    override func viewDidLoad() {
        super.viewDidLoad(); view.backgroundColor = .secondarySystemBackground
        scroll.delegate = self; scroll.maximumZoomScale = 4; scroll.contentInsetAdjustmentBehavior = .never
        scroll.showsVerticalScrollIndicator = false; scroll.showsHorizontalScrollIndicator = false
        canvas.contentMode = .scaleAspectFit; canvas.isAccessibilityElement = true; canvas.accessibilityLabel = "Page \(number)"
        errorLabel.textAlignment = .center; errorLabel.numberOfLines = 0; errorLabel.textColor = .secondaryLabel
        errorLabel.font = .preferredFont(forTextStyle: .body); errorLabel.adjustsFontForContentSizeCategory = true
        view.addSubview(scroll); scroll.addSubview(canvas); view.addSubview(spinner); view.addSubview(errorLabel)
        let tap = UITapGestureRecognizer(target: self, action: #selector(doubleTapped(_:))); tap.numberOfTapsRequired = 2; scroll.addGestureRecognizer(tap)
    }
    override func viewWillAppear(_ animated: Bool) { super.viewWillAppear(animated); visible = true; view.setNeedsLayout(); requestPixels() }
    override func viewDidDisappear(_ animated: Bool) { super.viewDidDisappear(animated); discard() }
    func discard() { visible = false; task?.cancel(); task = nil; requested = nil; canvas.image = nil; spinner.stopAnimating() }
    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews(); let size = view.bounds.size
        guard size.width > 0, size.height > 0 else { return }
        if size != lastSize {
            lastSize = size; scroll.setZoomScale(1, animated: false); scroll.frame = view.bounds
            canvas.frame = CGRect(origin: .zero, size: size); scroll.contentSize = size
        }
        spinner.center = CGPoint(x: view.bounds.midX, y: view.bounds.midY); errorLabel.frame = view.bounds.insetBy(dx: 18, dy: 0)
        if !scroll.isZooming { requestPixels() }
    }
    private func requestPixels() {
        guard visible, lastSize.width > 0, lastSize.height > 0 else { return }
        let edge = PDFPageLayout.rasterBucket(for: max(lastSize.width, lastSize.height) * traitCollection.displayScale * scroll.zoomScale)
        guard requested != edge else { return }; requested = edge; task?.cancel(); errorLabel.text = nil
        if canvas.image == nil { spinner.startAnimating() }
        let document = document, number = number
        task = Task { [weak self] in
            do {
                let image = try await document.image(page: number, pixels: CGFloat(edge)); try Task.checkCancellation()
                guard let self, self.visible, self.requested == edge else { return }
                self.canvas.image = UIImage(cgImage: image); self.spinner.stopAnimating()
            } catch is CancellationError {} catch {
                guard let self, self.visible, !Task.isCancelled, self.requested == edge else { return }
                self.spinner.stopAnimating(); if self.canvas.image == nil { self.errorLabel.text = error.localizedDescription }
            }
        }
    }
    func viewForZooming(in scrollView: UIScrollView) -> UIView? { canvas }
    func scrollViewDidEndZooming(_ scrollView: UIScrollView, with view: UIView?, atScale scale: CGFloat) { requestPixels() }
    @objc private func doubleTapped(_ sender: UITapGestureRecognizer) {
        if scroll.zoomScale > 1.01 { scroll.setZoomScale(1, animated: !UIAccessibility.isReduceMotionEnabled); return }
        let point = sender.location(in: canvas), size = CGSize(width: scroll.bounds.width / 2, height: scroll.bounds.height / 2)
        scroll.zoom(to: CGRect(x: point.x - size.width / 2, y: point.y - size.height / 2, width: size.width, height: size.height), animated: !UIAccessibility.isReduceMotionEnabled)
    }
}
