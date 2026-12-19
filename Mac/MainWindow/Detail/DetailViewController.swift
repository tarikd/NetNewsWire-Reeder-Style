//
//  DetailViewController.swift
//  NetNewsWire
//
//  Created by Brent Simmons on 7/26/15.
//  Copyright © 2015 Ranchero Software, LLC. All rights reserved.
//

import Foundation
import WebKit
import RSCore
import Articles
import ArticleExtractor
import RSWeb

enum DetailState: Equatable {
	case noSelection
	case multipleSelection
	case loading
	case article(Article, CGFloat?)
	case extracted(Article, ExtractedArticle, CGFloat?)
}

extension DetailState {

	/// What to show once Reader View extraction has failed. A pane that was
	/// waiting on the extractor falls back to the feed's own version of the
	/// article. Anything else is left as it is.
	func afterExtractionFailure(for article: Article, scrollY: CGFloat?) -> DetailState {
		self == .loading ? .article(article, scrollY) : self
	}
}

@MainActor protocol DetailViewControllerDelegate: AnyObject {
	func detailViewController(_: DetailViewController, didRequestInAppBrowserFor url: URL)
	func detailViewControllerDidRequestArticle(_: DetailViewController)
	func detailViewController(_: DetailViewController, didRequestReaderView enabled: Bool)

	func detailViewController(_ detailViewController: DetailViewController, mouseoverLinkDidChange link: String?)
}

final class DetailViewController: NSViewController, WKUIDelegate {

	@IBOutlet var containerView: DetailContainerView!
	@IBOutlet var linkOverlayView: DetailLinkOverlayView!

	weak var delegate: DetailViewControllerDelegate?

	/// Whether the hovered link shows in the floating overlay. The delegate gets the hovered link either way.
	var showsMouseoverLinkOverlay = true {
		didSet {
			if showsMouseoverLinkOverlay != oldValue {
				updateMouseoverLinkOverlay()
			}
		}
	}

	private lazy var regularWebViewController = createWebViewController()
	private var searchWebViewController: DetailWebViewController?

	private var browserViewController: DetailBrowserViewController?
	private var isShowingBrowser = false

	// Horizontal-swipe detection. A two-finger "swipe between pages" gesture
	// arrives as scroll events (not discrete .swipe events), and WKWebView
	// handles scrolling in its own internal view — so we watch via a local
	// event monitor rather than an NSResponder override.
	private var swipeEventMonitor: Any?
	private var swipeTracking = false
	private var swipeFired = false
	private var swipeAccumX: CGFloat = 0
	private var swipeAccumY: CGFloat = 0
	private static let swipeHorizontalThreshold: CGFloat = 60

	// Pinch-to-toggle Reader View. A trackpad pinch arrives as .magnify events;
	// accumulate the magnification and fire once it clearly crosses a threshold —
	// pinch open (zoom in) enters Reader View, pinch closed (zoom out) leaves it.
	private var magnifyTracking = false
	private var magnifyFired = false
	private var magnifyAccum: CGFloat = 0
	private static let readerViewMagnificationThreshold: CGFloat = 0.3

	var windowState: DetailWindowState {
		currentWebViewController.windowState
	}

	private var currentWebViewController: DetailWebViewController! {
		didSet {
			let webview = currentWebViewController.view
			if containerView.contentView === webview {
				return
			}
			mouseoverLink = nil
			containerView.contentView = webview
		}
	}

	private var mouseoverLink: String? {
		didSet {
			guard mouseoverLink != oldValue else {
				return
			}
			updateMouseoverLinkOverlay()
			delegate?.detailViewController(self, mouseoverLinkDidChange: mouseoverLink)
		}
	}

	private var currentSourceMode: TimelineSourceMode = .regular {
		didSet {
			currentWebViewController = webViewController(for: currentSourceMode)
		}
	}

	private var detailStateForRegular: DetailState = .noSelection {
		didSet {
			webViewController(for: .regular).state = detailStateForRegular
		}
	}

	private var detailStateForSearch: DetailState = .noSelection {
		didSet {
			webViewController(for: .search).state = detailStateForSearch
		}
	}

	convenience init() {
		self.init(nibName: "DetailView", bundle: nil)
	}

	override func viewDidLoad() {
		currentWebViewController = regularWebViewController
		updateMouseoverLinkOverlay()
	}

	override func viewDidAppear() {
		super.viewDidAppear()
		if swipeEventMonitor == nil {
			swipeEventMonitor = NSEvent.addLocalMonitorForEvents(matching: [.swipe, .scrollWheel, .magnify]) { [weak self] event in
				self?.handleSwipeEvent(event) ?? event
			}
		}
	}

	override func viewWillDisappear() {
		super.viewWillDisappear()
		if let swipeEventMonitor {
			NSEvent.removeMonitor(swipeEventMonitor)
			self.swipeEventMonitor = nil
		}
	}

	// MARK: - API

	func setState(_ state: DetailState, mode: TimelineSourceMode) {
		dismissBrowserIfNeeded()
		switch mode {
		case .regular:
			detailStateForRegular = state
		case .search:
			detailStateForSearch = state
		}
	}

	/// Reader View extraction failed for the article. If the pane is still
	/// showing "Loading…" for it, show the feed's own version instead.
	func articleExtractionDidFail(for article: Article, scrollY: CGFloat?, mode: TimelineSourceMode) {
		switch mode {
		case .regular:
			detailStateForRegular = detailStateForRegular.afterExtractionFailure(for: article, scrollY: scrollY)
		case .search:
			detailStateForSearch = detailStateForSearch.afterExtractionFailure(for: article, scrollY: scrollY)
		}
	}

	func state(for mode: TimelineSourceMode) -> DetailState {
		switch mode {
		case .regular:
			detailStateForRegular
		case .search:
			detailStateForSearch
		}
	}

	func showDetail(for mode: TimelineSourceMode) {
		dismissBrowserIfNeeded()
		currentSourceMode = mode
	}

	func stopMediaPlayback() {
		currentWebViewController.stopMediaPlayback()
	}

	func fetchSelectedHTML(_ completion: @escaping (String?) -> Void) {
		currentWebViewController.fetchSelectedHTML(completion)
	}

	func canScrollDown() async -> Bool {
		await currentWebViewController.canScrollDown()
	}

	func canScrollUp() async -> Bool {
		await currentWebViewController.canScrollUp()
	}

	override func scrollPageDown(_ sender: Any?) {
		currentWebViewController.scrollPageDown(sender)
	}

	override func scrollPageUp(_ sender: Any?) {
		currentWebViewController.scrollPageUp(sender)
	}

	// MARK: - Navigation

	func focus() {
		guard let window = currentWebViewController.webView.window else {
			return
		}
		window.makeFirstResponderUnlessDescendantIsFirstResponder(currentWebViewController.webView)
	}
}

// MARK: - DetailWebViewControllerDelegate

extension DetailViewController: DetailWebViewControllerDelegate {

	func mouseDidEnter(_ detailWebViewController: DetailWebViewController, link: String) {
		guard !link.isEmpty, detailWebViewController === currentWebViewController else {
			return
		}
		mouseoverLink = link
	}

	func mouseDidExit(_ detailWebViewController: DetailWebViewController) {
		guard detailWebViewController === currentWebViewController else {
			return
		}
		mouseoverLink = nil
	}

	func openInAppBrowser(_ detailWebViewController: DetailWebViewController, url: URL) {
		guard detailWebViewController === currentWebViewController else {
			return
		}
		delegate?.detailViewController(self, didRequestInAppBrowserFor: url)
	}
}

// MARK: - Browser

extension DetailViewController {

	var isBrowsing: Bool { isShowingBrowser }
	var browserPageTitle: String? { browserViewController?.pageTitle }
	var browserCanGoBack: Bool { browserViewController?.canGoBack ?? false }
	var browserCanGoForward: Bool { browserViewController?.canGoForward ?? false }
	func browserGoBack() { browserViewController?.goBack() }
	func browserGoForward() { browserViewController?.goForward() }
	func browserReload() { browserViewController?.reload() }
	func browserOpenInDefaultBrowser() { browserViewController?.openInDefaultBrowser() }

	func showBrowser(url: URL) {
		mouseoverLink = nil
		let controller = DetailBrowserViewController()
		controller.delegate = self
		browserViewController = controller
		containerView.contentView = controller.view   // realize the view before load
		controller.load(url)
		controller.focusWebView()
		isShowingBrowser = true
	}

	func dismissBrowser() {
		guard isShowingBrowser else {
			return
		}
		isShowingBrowser = false
		browserViewController?.stopMediaPlayback()
		browserViewController = nil
		containerView.contentView = currentWebViewController.view
		focus()
	}
}

// MARK: - Swipe handling

private extension DetailViewController {

	/// Returns nil to swallow the event (we acted on it), or the event to pass it through.
	func handleSwipeEvent(_ event: NSEvent) -> NSEvent? {
		guard let window = view.window, event.window === window, window.isKeyWindow else {
			return event
		}
		let pointInContainer = containerView.convert(event.locationInWindow, from: nil)
		guard containerView.bounds.contains(pointInContainer) else {
			return event
		}

		switch event.type {
		case .swipe:
			// Three-finger "swipe between pages" arrives as a discrete event.
			return performSwipe(deltaX: event.deltaX) ? nil : event
		case .scrollWheel:
			return handleScrollSwipe(event)
		case .magnify:
			return handleMagnify(event)
		default:
			return event
		}
	}

	/// A trackpad pinch toggles Reader View: pinch open (positive magnification)
	/// enters it, pinch closed (negative) leaves it. Fires once per gesture.
	func handleMagnify(_ event: NSEvent) -> NSEvent? {
		// Pinch only acts on an article, never the in-app browser.
		guard !isShowingBrowser else {
			return event
		}

		switch event.phase {
		case .began:
			magnifyTracking = true
			magnifyFired = false
			magnifyAccum = 0
		case .changed:
			guard magnifyTracking, !magnifyFired else {
				break
			}
			magnifyAccum += event.magnification
			if abs(magnifyAccum) > Self.readerViewMagnificationThreshold {
				delegate?.detailViewController(self, didRequestReaderView: magnifyAccum > 0)
				magnifyFired = true
				magnifyTracking = false
				return nil
			}
		case .ended, .cancelled:
			magnifyTracking = false
		default:
			break
		}
		return event
	}

	/// Two-finger swipe-navigation arrives as a scroll gesture; accumulate the
	/// horizontal travel and fire once it clearly dominates the vertical.
	func handleScrollSwipe(_ event: NSEvent) -> NSEvent? {
		guard event.hasPreciseScrollingDeltas else {
			return event
		}

		switch event.phase {
		case .began:
			swipeTracking = true
			swipeFired = false
			swipeAccumX = 0
			swipeAccumY = 0
		case .changed:
			guard swipeTracking, !swipeFired else {
				break
			}
			swipeAccumX += event.scrollingDeltaX
			swipeAccumY += event.scrollingDeltaY
			if abs(swipeAccumX) > Self.swipeHorizontalThreshold, abs(swipeAccumX) > abs(swipeAccumY) * 2 {
				// scrollingDeltaX is negative when the fingers move right-to-left.
				let deltaX: CGFloat = swipeAccumX < 0 ? -1 : 1
				if performSwipe(deltaX: deltaX) {
					swipeFired = true
					swipeTracking = false
					return nil
				}
			}
		case .ended, .cancelled:
			swipeTracking = false
		default:
			break
		}
		return event
	}

	@discardableResult
	func performSwipe(deltaX: CGFloat) -> Bool {
		switch SwipeDecider.action(deltaX: deltaX, isBrowsing: isShowingBrowser) {
		case .openWeb:
			guard let url = currentWebViewController.currentArticleURL else {
				return false
			}
			delegate?.detailViewController(self, didRequestInAppBrowserFor: url)
			return true
		case .returnToArticle:
			if let delegate {
				delegate.detailViewControllerDidRequestArticle(self)
			} else {
				dismissBrowser()
			}
			return true
		case .ignore:
			return false
		}
	}
}

// MARK: - DetailBrowserViewControllerDelegate

extension DetailViewController: DetailBrowserViewControllerDelegate {

	func detailBrowserViewControllerDidRequestArticle(_ controller: DetailBrowserViewController) {
		if let delegate {
			delegate.detailViewControllerDidRequestArticle(self)
		} else {
			dismissBrowser()
		}
	}
}

// MARK: - Private

private extension DetailViewController {

	func dismissBrowserIfNeeded() {
		guard isShowingBrowser else {
			return
		}
		if let delegate {
			delegate.detailViewControllerDidRequestArticle(self)
		} else {
			dismissBrowser()
		}
	}

	func updateMouseoverLinkOverlay() {
		guard isViewLoaded else {
			return
		}
		linkOverlayView.mouseoverLink = showsMouseoverLinkOverlay ? mouseoverLink : nil
	}

	func createWebViewController() -> DetailWebViewController {
		let controller = DetailWebViewController()
		controller.delegate = self
		controller.state = .noSelection
		return controller
	}

	func webViewController(for mode: TimelineSourceMode) -> DetailWebViewController {
		switch mode {
		case .regular:
			return regularWebViewController
		case .search:
			if searchWebViewController == nil {
				searchWebViewController = createWebViewController()
			}
			return searchWebViewController!
		}
	}
}
