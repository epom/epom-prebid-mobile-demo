import GoogleMobileAds
import ObjectiveC
import PrebidMobile
import UIKit
import WebKit

/// Tells the ad server who filled each header-bidding slot: Google, a partner, one of the ad server's
/// own campaigns, or nobody. The auction runs on a Prebid Server and Google answers inside the app,
/// so the app is the only place that sees both.
///
/// Copy this one file into your app. It needs nothing but the Prebid and Google SDKs you already have:
///
///     FillReporter.start("https://ads.example.com/eas/r/AbC123.json")     // once, at launch
///
///     // Prebid rendering API: hand the ad unit a reporting event handler. Without Google, name the
///     // sizes instead of a Google handler, and nothing at all for a full-screen ad.
///     BannerView(configID: id, eventHandler: FillReporter.banner(id, handler: GAMBannerEventHandler(...)))
///     BannerView(configID: id, eventHandler: FillReporter.banner(id, sizes: [CGSize(width: 300, height: 250)]))
///     InterstitialRenderingAdUnit(configID: id, eventHandler: FillReporter.interstitial(id))
///     // and, for a full-screen ad, from the delegate's "will present" call:
///     FillReporter.displayed(id)
///
///     // Prebid original API: right before Google is asked
///     FillReporter.watch(banner, slotId: id, request: request)
///     banner.load(request)
///
/// Every call takes the slot id the ad server gave you. It is the config id too, unless your own
/// Prebid Server stores the slot under a name of yours. Call from the main thread.
enum FillReporter {

    /// Called with every fill as it is sent, for a log line while you integrate.
    static var onReport: ((_ slotId: String, _ source: String) -> Void)?

    fileprivate static let lineItem = "ADSERVER"
    fileprivate static let googleDemand = "ADSERVER_BACKFILL"
    fileprivate static let unfilled = "UNFILLED"
    private static let own = "SELF"

    /// The app event the ad server's own tag sends when it is the creative of a Google line item.
    fileprivate static let ownAdEvent = "easHbSelf"

    /// How long a Google ad may still turn out to be the ad server's own, or tell its price.
    fileprivate static let settleAfter: TimeInterval = 10

    /// Permission to report a slot lasts a day. It is renewed well before it runs out.
    private static let renewBefore: TimeInterval = 3600
    private static let retryAfter: TimeInterval = 60
    private static let keptFills = 100

    private static var address: URL?
    private static var setup: Setup?
    private static var userAgent: String?
    private static var agentView: WKWebView?
    private static var waiting: [Fill] = []
    fileprivate static var held: [GoogleAd] = []
    private static var loading = false
    private static var loadedAt = Date.distantPast
    private static var leaving: NSObjectProtocol?

    /// `address` is on the Code tab of the header-bidding tag, under "In an app".
    static func start(_ address: String) {
        guard let url = URL(string: address), url.scheme != nil, url != self.address else { return }
        self.address = url
        setup = nil
        // An app in the background may never run again, so whatever is still held goes out now.
        if leaving == nil {
            leaving = NotificationCenter.default.addObserver(
                forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main
            ) { _ in held.forEach { $0.settle() } }
        }
        // The web view's own user agent: a bare HTTP client's looks like a bot to an ad server.
        let view = WKWebView(frame: .zero)
        agentView = view
        view.evaluateJavaScript("navigator.userAgent") { agent, _ in
            userAgent = agent as? String
            agentView = nil
            load()
        }
    }

    // MARK: - Prebid rendering API

    /// For a `BannerView` that only Prebid fills.
    static func banner(_ slotId: String, sizes: [CGSize]) -> BannerEventHandler {
        let handler = BannerEventHandlerStandalone()
        handler.adSizes = sizes
        return banner(slotId, handler: handler)
    }

    /// For a `BannerView` that Google fills too.
    static func banner(_ slotId: String, handler: BannerEventHandler) -> BannerEventHandler {
        ReportingBanner(slotId, handler)
    }

    /// Call `displayed` from its `interstitialWillPresentAd`.
    static func interstitial(
        _ slotId: String, handler: InterstitialEventHandlerProtocol = InterstitialEventHandlerStandalone()
    ) -> InterstitialEventHandlerProtocol {
        ReportingInterstitial(slotId, handler)
    }

    /// Call `displayed` from its `rewardedAdWillPresentAd`.
    static func rewarded(
        _ slotId: String, handler: RewardedEventHandlerProtocol = RewardedEventHandlerStandalone()
    ) -> RewardedEventHandlerProtocol {
        ReportingRewarded(slotId, handler)
    }

    /// Full-screen Prebid wins loaded and not shown yet, by slot.
    fileprivate static var loaded: [String: Round] = [:]

    /// A full-screen ad is on screen. The SDK tells the app and not the event handler, so pass it on.
    static func displayed(_ slotId: String) {
        loaded.removeValue(forKey: slotId)?.displayed()
    }

    // MARK: - Prebid original API

    /// For a banner Google renders. Call it before every `banner.load(request)`, from inside
    /// `fetchDemand`, and after your own `delegate` is set: it is kept and still called.
    static func watch(_ banner: AdManagerBannerView, slotId: String, request: AdManagerRequest) {
        let watching = banner.delegate as? Watching ?? Watching(slotId, banner.delegate)
        if banner.delegate !== watching {
            banner.delegate = watching
            objc_setAssociatedObject(banner, &watchingKey, watching, .OBJC_ASSOCIATION_RETAIN_NONATOMIC)
        }
        // One by one: the app's own keys may hold lists, and they would fail the whole dictionary.
        let targeting = request.customTargeting?.compactMapValues { $0 as? String }
        watching.bidder = targeting?["hb_bidder"]
        watching.cpm = price(targeting)
    }

    private static var watchingKey: UInt8 = 0

    /// For an ad the app draws itself, such as native. `targeting` is `bidInfo.targetingKeywords`.
    static func prebidRendered(_ slotId: String, targeting: [String: String]?) {
        guard let bidder = targeting?["hb_bidder"] else { return }
        report(Fill(slotId: slotId, source: bidder, cpm: price(targeting)))
    }

    private static func price(_ targeting: [String: String]?) -> Double {
        targeting?["hb_pb"].flatMap { Double($0) } ?? 0
    }

    // MARK: - Reporting

    fileprivate struct Fill {
        let slotId: String
        let source: String
        var cpm = 0.0
        var currency: String?
        var loaderKey: String?
    }

    /// What the ad server answered: its slots, and the names that mean the ad server itself.
    private struct Setup: Decodable {
        struct Slot: Decodable {
            let id: String
            let placementKey: String
            let fillReceipt: String
            let fillReceiptExpires: Int64
        }

        let fillReceiptUrl: String
        let bidders: [String]?
        let loaderKeys: [String]?
        let slots: [Slot]

        var expires: Date {
            Date(timeIntervalSince1970: Double(slots.map(\.fillReceiptExpires).min() ?? 0) / 1000)
        }
    }

    @discardableResult
    fileprivate static func googleDrew(_ slotId: String, _ view: UIView) -> GoogleAd {
        held.filter { $0.view === view }.forEach { $0.settle() }
        let ad = GoogleAd(slotId, view)
        held.append(ad)
        DispatchQueue.main.asyncAfter(deadline: .now() + settleAfter) { ad.settle() }
        return ad
    }

    fileprivate static func report(_ fill: Fill) {
        guard address != nil else { return }
        waiting.append(fill)
        if waiting.count > keptFills { waiting.removeFirst() }
        if let setup, Date() < setup.expires - renewBefore { send(setup) } else { load() }
    }

    private static func send(_ setup: Setup) {
        let fills = waiting
        waiting = []
        for fill in fills {
            guard let slot = setup.slots.first(where: { $0.id == fill.slotId }) else {
                NSLog("FillReporter: %@ is not a slot of this header-bidding tag, so its fill is not reported", fill.slotId)
                continue
            }
            let ours = setup.bidders?.contains(fill.source) == true
                || fill.source == lineItem && fill.loaderKey.map { setup.loaderKeys?.contains($0) == true } == true
            let source = ours ? own : fill.source
            guard var beacon = URLComponents(string: setup.fillReceiptUrl) else { continue }
            beacon.queryItems = [
                URLQueryItem(name: "k", value: slot.placementKey),
                URLQueryItem(name: "s", value: source),
                URLQueryItem(name: "t", value: slot.fillReceipt),
                URLQueryItem(name: "e", value: String(slot.fillReceiptExpires)),
                URLQueryItem(name: "r", value: "app"),
            ]
            if fill.cpm > 0 {
                beacon.queryItems?.append(URLQueryItem(name: "c", value: String(format: "%.6f", fill.cpm)))
                if let currency = fill.currency {
                    beacon.queryItems?.append(URLQueryItem(name: "cur", value: currency))
                }
            }
            // URLComponents leaves a plus as it is, and a server reads it as a space.
            beacon.percentEncodedQuery = beacon.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
            if let url = beacon.url { get(url) { _ in } }
            onReport?(fill.slotId, source)
        }
    }

    private static func load() {
        guard let from = address, userAgent != nil, !loading else { return }
        loading = true
        let wait = max(0, loadedAt.addingTimeInterval(retryAfter).timeIntervalSinceNow)
        DispatchQueue.main.asyncAfter(deadline: .now() + wait) {
            loadedAt = Date()
            get(from) { data in
                loading = false
                guard from == address else { return load() }
                guard let answer = data.flatMap({ try? JSONDecoder().decode(Setup.self, from: $0) }) else {
                    NSLog("FillReporter: no slots from %@", from.absoluteString)
                    return
                }
                setup = answer
                send(answer)
            }
        }
    }

    private static func get(_ url: URL, _ done: @escaping (Data?) -> Void) {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 10)
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        URLSession.shared.dataTask(with: request) { data, response, _ in
            let ok = (response as? HTTPURLResponse)?.statusCode == 200
            DispatchQueue.main.async { done(ok ? data : nil) }
        }.resume()
    }
}

// MARK: - What Prebid drew

/// One auction of a slot: the bid Prebid holds, and whether it is the one that will be shown.
private final class Round {
    private let slotId: String
    private let fullScreen: Bool
    private var bid: Bid?
    private var prebidWon = false {
        didSet { if fullScreen { FillReporter.loaded[slotId] = prebidWon ? self : nil } }
    }

    init(_ slotId: String, fullScreen: Bool = false) {
        self.slotId = slotId
        self.fullScreen = fullScreen
    }

    func asked(with response: BidResponse?) {
        bid = response?.winningBid
        prebidWon = false
    }

    func prebidDidWin() { prebidWon = true }

    /// Google had nothing. Prebid draws the bid it holds; with none, nobody filled the slot. Any
    /// other error, a lost connection say, is not an answer and is not reported.
    func failed(_ error: Error?) {
        prebidWon = bid != nil
        if bid == nil && isNoFill(error) {
            FillReporter.report(.init(slotId: slotId, source: FillReporter.unfilled))
        }
    }

    /// The Prebid creative is on screen. For a banner the SDK says so on every return to it.
    func displayed() {
        guard prebidWon, let bid else { return }
        prebidWon = false
        FillReporter.report(.init(
            slotId: slotId, source: bid.targetingInfo?["hb_bidder"] ?? "prebid", cpm: Double(bid.price)))
    }

    func googleShown() { FillReporter.report(.init(slotId: slotId, source: FillReporter.lineItem)) }
}

private func isNoFill(_ error: Error?) -> Bool {
    guard let error = error as NSError? else { return false }
    // 1 is Google's own "no fill", 9 the same answer from its mediation.
    return error.domain == "com.google.admob" && [1, 9].contains(error.code)
}

private final class ReportingBanner: NSObject, BannerEventHandler, BannerEventLoadingDelegate {
    private let slotId: String
    private let handler: BannerEventHandler
    private let round: Round
    weak var loadingDelegate: BannerEventLoadingDelegate?
    var interactionDelegate: BannerEventInteractionDelegate? {
        get { handler.interactionDelegate }
        set { handler.interactionDelegate = newValue }
    }
    var adSizes: [CGSize] { handler.adSizes }

    init(_ slotId: String, _ handler: BannerEventHandler) {
        self.slotId = slotId
        self.handler = handler
        round = Round(slotId)
        super.init()
        handler.loadingDelegate = self
    }

    func requestAd(with bidResponse: BidResponse?) {
        round.asked(with: bidResponse)
        handler.requestAd(with: bidResponse)
    }

    func trackImpression() {
        round.displayed()
        handler.trackImpression()
    }

    func prebidDidWin() {
        round.prebidDidWin()
        loadingDelegate?.prebidDidWin()
    }

    func adServerDidWin(_ view: UIView, adSize: CGSize) {
        FillReporter.googleDrew(slotId, view)
        loadingDelegate?.adServerDidWin(view, adSize: adSize)
    }

    func failedWithError(_ error: Error?) {
        round.failed(error)
        loadingDelegate?.failedWithError(error)
    }
}

private final class ReportingInterstitial: NSObject, InterstitialEventHandlerProtocol, InterstitialEventLoadingDelegate {
    private let handler: InterstitialEventHandlerProtocol
    private let round: Round
    weak var loadingDelegate: InterstitialEventLoadingDelegate?
    var interactionDelegate: InterstitialEventInteractionDelegate? {
        get { handler.interactionDelegate }
        set { handler.interactionDelegate = newValue }
    }
    var isReady: Bool { handler.isReady }

    init(_ slotId: String, _ handler: InterstitialEventHandlerProtocol) {
        self.handler = handler
        round = Round(slotId, fullScreen: true)
        super.init()
        handler.loadingDelegate = self
    }

    func requestAd(with bidResponse: BidResponse?) {
        round.asked(with: bidResponse)
        handler.requestAd(with: bidResponse)
    }

    /// Only reached when Google won.
    func show(from controller: UIViewController?) {
        round.googleShown()
        handler.show(from: controller)
    }

    func trackImpression() { handler.trackImpression?() }

    func prebidDidWin() {
        round.prebidDidWin()
        loadingDelegate?.prebidDidWin()
    }

    func adServerDidWin() { loadingDelegate?.adServerDidWin() }

    func failed(with error: Error?) {
        round.failed(error)
        loadingDelegate?.failed(with: error)
    }
}

private final class ReportingRewarded: NSObject, RewardedEventHandlerProtocol, InterstitialEventLoadingDelegate {
    private let handler: RewardedEventHandlerProtocol
    private let round: Round
    weak var loadingDelegate: InterstitialEventLoadingDelegate?
    var interactionDelegate: RewardedEventInteractionDelegate? {
        get { handler.interactionDelegate }
        set { handler.interactionDelegate = newValue }
    }
    var isReady: Bool { handler.isReady }

    init(_ slotId: String, _ handler: RewardedEventHandlerProtocol) {
        self.handler = handler
        round = Round(slotId, fullScreen: true)
        super.init()
        handler.loadingDelegate = self
    }

    func requestAd(with bidResponse: BidResponse?) {
        round.asked(with: bidResponse)
        handler.requestAd(with: bidResponse)
    }

    /// Only reached when Google won.
    func show(from controller: UIViewController?) {
        round.googleShown()
        handler.show(from: controller)
    }

    func trackImpression() { handler.trackImpression?() }

    func prebidDidWin() {
        round.prebidDidWin()
        loadingDelegate?.prebidDidWin()
    }

    func adServerDidWin() { loadingDelegate?.adServerDidWin() }

    func failed(with error: Error?) {
        round.failed(error)
        loadingDelegate?.failed(with: error)
    }
}

// MARK: - What Google drew

/// Listens to a banner beside the app's own delegate: whatever it does not handle goes straight there.
private final class Watching: NSObject, GoogleMobileAds.BannerViewDelegate {
    private let slotId: String
    private weak var app: GoogleMobileAds.BannerViewDelegate?
    var bidder: String?
    var cpm = 0.0

    init(_ slotId: String, _ app: GoogleMobileAds.BannerViewDelegate?) {
        self.slotId = slotId
        self.app = app
    }

    func bannerViewDidReceiveAd(_ bannerView: GoogleMobileAds.BannerView) {
        let ad = FillReporter.googleDrew(slotId, bannerView)
        // A creative that carries hb_size is the Prebid one, so the line item was Prebid's.
        if let bidder {
            let cpm = cpm
            AdViewUtils.findPrebidCreativeSize(bannerView, success: { _ in ad.wasPrebid(bidder, cpm) }, failure: { _ in })
        }
        app?.bannerViewDidReceiveAd?(bannerView)
    }

    func bannerView(_ bannerView: GoogleMobileAds.BannerView, didFailToReceiveAdWithError error: Error) {
        if isNoFill(error) { FillReporter.report(.init(slotId: slotId, source: FillReporter.unfilled)) }
        app?.bannerView?(bannerView, didFailToReceiveAdWithError: error)
    }

    override func responds(to selector: Selector!) -> Bool {
        super.responds(to: selector) || app?.responds(to: selector) == true
    }

    override func forwardingTarget(for selector: Selector!) -> Any? { app }
}

/// An ad Google rendered, held until its source is final. A line item may carry the ad server's own
/// tag, whose impression is counted already: reported as Google's it would be billed twice.
private final class GoogleAd: NSObject, AppEventDelegate {
    private let slotId: String
    private(set) weak var view: UIView?
    private var source: String
    private var cpm = 0.0
    private var currency: String?
    private var loaderKey: String?
    private var settled = false

    private weak var appEvents: AppEventDelegate?
    private var appPaid: ((AdValue) -> Void)?

    init(_ slotId: String, _ view: UIView) {
        self.slotId = slotId
        self.view = view
        let banner = view as? GoogleMobileAds.BannerView
        // Google names the line item for reservations only; its own demand has none to name.
        let extras = banner?.responseInfo?.extras
        source = extras != nil && extras?["line_item_id"] == nil ? FillReporter.googleDemand : FillReporter.lineItem
        super.init()

        if let managed = view as? AdManagerBannerView {
            appEvents = managed.appEventDelegate
            managed.appEventDelegate = self
        }
        appPaid = banner?.paidEventHandler
        banner?.paidEventHandler = { [weak self, appPaid] value in
            self?.paid(value)
            appPaid?(value)
        }
    }

    func wasPrebid(_ bidder: String, _ cpm: Double) {
        source = bidder
        self.cpm = cpm
        currency = nil
    }

    private func paid(_ value: AdValue) {
        guard source == FillReporter.lineItem || source == FillReporter.googleDemand else { return }
        // The value of one impression, and a CPM is the price of a thousand.
        cpm = value.value.doubleValue * 1000
        currency = value.currencyCode
    }

    func adView(_ banner: GoogleMobileAds.BannerView, didReceiveAppEvent name: String, with info: String?) {
        if name == FillReporter.ownAdEvent { loaderKey = info }
        appEvents?.adView?(banner, didReceiveAppEvent: name, with: info)
    }

    func settle() {
        guard !settled else { return }
        settled = true
        FillReporter.held.removeAll { $0 === self }
        if let managed = view as? AdManagerBannerView, managed.appEventDelegate === self {
            managed.appEventDelegate = appEvents
        }
        FillReporter.report(.init(slotId: slotId, source: source, cpm: cpm, currency: currency, loaderKey: loaderKey))
    }
}
