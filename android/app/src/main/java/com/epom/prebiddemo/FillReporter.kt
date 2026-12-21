package com.epom.prebiddemo

import android.app.Activity
import android.app.Application
import android.content.Context
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.util.Log
import android.view.View
import android.webkit.WebSettings
import com.google.android.gms.ads.AdListener
import com.google.android.gms.ads.AdRequest
import com.google.android.gms.ads.BaseAdView
import com.google.android.gms.ads.LoadAdError
import com.google.android.gms.ads.OnPaidEventListener
import com.google.android.gms.ads.admanager.AdManagerAdRequest
import com.google.android.gms.ads.admanager.AdManagerAdView
import com.google.android.gms.ads.admanager.AppEventListener
import org.json.JSONObject
import org.prebid.mobile.AdSize
import org.prebid.mobile.addendum.AdViewUtils
import org.prebid.mobile.addendum.PbFindSizeError
import org.prebid.mobile.api.exceptions.AdException
import org.prebid.mobile.rendering.bidding.data.bid.Bid
import org.prebid.mobile.rendering.bidding.interfaces.BannerEventHandler
import org.prebid.mobile.rendering.bidding.interfaces.InterstitialEventHandler
import org.prebid.mobile.rendering.bidding.interfaces.RewardedEventHandler
import org.prebid.mobile.rendering.bidding.interfaces.StandaloneBannerEventHandler
import org.prebid.mobile.rendering.bidding.interfaces.StandaloneInterstitialEventHandler
import org.prebid.mobile.rendering.bidding.interfaces.StandaloneRewardedVideoEventHandler
import org.prebid.mobile.rendering.bidding.listeners.BannerEventListener
import org.prebid.mobile.rendering.bidding.listeners.InterstitialEventListener
import org.prebid.mobile.rendering.bidding.listeners.RewardedVideoEventListener
import java.net.HttpURLConnection
import java.net.URL
import java.net.URLEncoder
import java.util.Locale
import java.util.concurrent.Executors

/**
 * Tells the ad server who filled each header-bidding slot: Google, a partner, one of the ad server's
 * own campaigns, or nobody. The auction runs on a Prebid Server and Google answers inside the app,
 * so the app is the only place that sees both.
 *
 * Copy this one file into your app. It needs nothing but the Prebid and Google SDKs you already have:
 *
 *     FillReporter.start(this, "https://ads.example.com/eas/r/AbC123.json")     // once, at launch
 *
 *     // Prebid rendering API: hand the ad unit a reporting event handler. Without Google, name the
 *     // sizes instead of a Google handler, and nothing at all for a full-screen ad.
 *     BannerView(this, configId, FillReporter.banner(configId, GamBannerEventHandler(...)))
 *     BannerView(this, configId, FillReporter.banner(configId, AdSize(300, 250)))
 *     InterstitialAdUnit(this, configId, formats, FillReporter.interstitial(configId))
 *
 *     // Prebid original API: right before Google is asked
 *     FillReporter.watch(adView, configId, request)
 *     adView.loadAd(request)
 *
 * Every call takes the slot id the ad server gave you. It is the config id too, unless your own
 * Prebid Server stores the slot under a name of yours. Call from the main thread.
 */
object FillReporter {

    private const val TAG = "FillReporter"
    private const val LINE_ITEM = "ADSERVER"
    private const val GOOGLE_DEMAND = "ADSERVER_BACKFILL"
    private const val UNFILLED = "UNFILLED"
    private const val OWN = "SELF"

    /** The app event the ad server's own tag sends when it is the creative of a Google line item. */
    private const val OWN_AD_EVENT = "easHbSelf"

    /** How long a Google ad may still turn out to be the ad server's own, or tell its price. */
    private const val SETTLE_MS = 10_000L

    /** Permission to report a slot lasts a day. It is renewed well before it runs out. */
    private const val RENEW_BEFORE_MS = 3_600_000L
    private const val RETRY_MS = 60_000L
    private const val KEPT_FILLS = 100

    /** Called with every fill as it is sent, for a log line while you integrate. */
    var onReport: ((slotId: String, source: String) -> Unit)? = null

    private val main = Handler(Looper.getMainLooper())
    private val network = Executors.newSingleThreadExecutor()
    private val waiting = ArrayDeque<Fill>()
    private val held = mutableListOf<GoogleAd>()

    /** Full-screen Prebid wins loaded and not shown yet, by slot. */
    private val loaded = mutableMapOf<String, Bid>()

    private var address: String? = null
    private var userAgent = ""
    private var setup: Setup? = null
    private var loading = false
    private var loadedAt = 0L

    /** [address] is on the Code tab of the header-bidding tag, under "In an app". */
    fun start(context: Context, address: String) {
        if (address.isBlank() || this.address == address) return
        this.address = address
        setup = null
        // The WebView's own user agent: a bare HTTP client's looks like a bot to an ad server.
        userAgent = runCatching { WebSettings.getDefaultUserAgent(context) }.getOrDefault("")
        (context.applicationContext as? Application)?.apply {
            unregisterActivityLifecycleCallbacks(leaving)
            registerActivityLifecycleCallbacks(leaving)
        }
        load()
    }

    // region ---- Prebid rendering API

    /** For a `BannerView` that only Prebid fills. */
    fun banner(slotId: String, vararg sizes: AdSize): BannerEventHandler =
        banner(slotId, object : StandaloneBannerEventHandler() {
            override fun getAdSizeArray(): Array<AdSize> = arrayOf(*sizes)
        })

    /** For a `BannerView` that Google fills too. The view needs a `BannerViewListener` of its own. */
    fun banner(slotId: String, handler: BannerEventHandler): BannerEventHandler =
        object : BannerEventHandler by handler {
            private var bid: Bid? = null
            private var prebidWon = false

            override fun requestAdWithBid(bid: Bid?) {
                this.bid = bid
                prebidWon = false
                handler.requestAdWithBid(bid)
            }

            override fun setBannerEventListener(listener: BannerEventListener) =
                handler.setBannerEventListener(object : BannerEventListener by listener {
                    override fun onPrebidSdkWin() {
                        prebidWon = true
                        listener.onPrebidSdkWin()
                    }

                    override fun onAdServerWin(view: View?) {
                        googleDrew(slotId, view as? BaseAdView)
                        listener.onAdServerWin(view)
                    }

                    override fun onAdFailed(exception: AdException?) {
                        // Google had nothing. Prebid draws the bid it holds; with none, nobody filled.
                        prebidWon = bid != null
                        if (bid == null && isNoFill(exception)) report(Fill(slotId, UNFILLED))
                        listener.onAdFailed(exception)
                    }
                })

            /** The SDK's word that its creative is on screen, and it says so on every return to it. */
            override fun trackImpression() {
                val won = bid.takeIf { prebidWon }
                prebidWon = false
                won?.let { report(prebidFill(slotId, it)) }
                handler.trackImpression()
            }
        }

    /** For an `InterstitialAdUnit`. Call [displayed] from its `onAdDisplayed`. */
    fun interstitial(
        slotId: String, handler: InterstitialEventHandler = StandaloneInterstitialEventHandler(),
    ): InterstitialEventHandler = object : InterstitialEventHandler by handler {
        private var bid: Bid? = null

        override fun requestAdWithBid(bid: Bid?) {
            this.bid = bid
            loaded.remove(slotId)
            handler.requestAdWithBid(bid)
        }

        override fun setInterstitialEventListener(listener: InterstitialEventListener) =
            handler.setInterstitialEventListener(object : InterstitialEventListener by listener {
                override fun onPrebidSdkWin() {
                    bid?.let { loaded[slotId] = it }
                    listener.onPrebidSdkWin()
                }

                override fun onAdFailed(exception: AdException?) {
                    fullScreenFailed(slotId, bid, exception)
                    listener.onAdFailed(exception)
                }
            })

        /** Only reached when Google won. */
        override fun show() {
            report(Fill(slotId, LINE_ITEM))
            handler.show()
        }
    }

    /** For a `RewardedAdUnit`. Call [displayed] from its `onAdDisplayed`. */
    fun rewarded(
        slotId: String, handler: RewardedEventHandler = StandaloneRewardedVideoEventHandler(),
    ): RewardedEventHandler = object : RewardedEventHandler by handler {
        private var bid: Bid? = null

        override fun requestAdWithBid(bid: Bid?) {
            this.bid = bid
            loaded.remove(slotId)
            handler.requestAdWithBid(bid)
        }

        override fun setRewardedEventListener(listener: RewardedVideoEventListener) =
            handler.setRewardedEventListener(object : RewardedVideoEventListener by listener {
                override fun onPrebidSdkWin() {
                    bid?.let { loaded[slotId] = it }
                    listener.onPrebidSdkWin()
                }

                override fun onAdFailed(exception: AdException?) {
                    fullScreenFailed(slotId, bid, exception)
                    listener.onAdFailed(exception)
                }
            })

        override fun show() {
            report(Fill(slotId, LINE_ITEM))
            handler.show()
        }

        // A default method of a Java interface is not delegated by `by`.
        override fun getReward() = handler.reward
    }

    /** A full-screen ad is on screen. The SDK tells the app and not the event handler, so pass it on. */
    fun displayed(slotId: String) {
        loaded.remove(slotId)?.let { report(prebidFill(slotId, it)) }
    }

    private fun fullScreenFailed(slotId: String, bid: Bid?, exception: AdException?) {
        when {
            bid != null -> loaded[slotId] = bid
            isNoFill(exception) -> report(Fill(slotId, UNFILLED))
        }
    }

    /** Prebid's Google handlers report a lost connection the same way, and that is not an answer. */
    private fun isNoFill(exception: AdException?) = exception?.message?.contains("no fill", ignoreCase = true) == true

    // endregion
    // region ---- Prebid original API

    /**
     * For a banner Google renders. Call it before every `adView.loadAd(request)`, from inside
     * `fetchDemand`, and after your own `adListener` is set: it is kept and still called.
     */
    fun watch(adView: BaseAdView, slotId: String, request: AdManagerAdRequest) {
        val asked = request.customTargeting
        val listener = adView.adListener as? Watching ?: Watching(adView, slotId, adView.adListener).also { adView.adListener = it }
        listener.bidder = asked.getString("hb_bidder")
        listener.cpm = asked.getString("hb_pb")?.toDoubleOrNull() ?: 0.0
    }

    private class Watching(private val adView: BaseAdView, private val slotId: String, private val app: AdListener?) : AdListener() {
        var bidder: String? = null
        var cpm = 0.0

        override fun onAdLoaded() {
            val ad = googleDrew(slotId, adView)
            val bidder = bidder
            val cpm = cpm
            // A creative that carries hb_size is the Prebid one, so the line item was Prebid's.
            if (bidder != null) {
                AdViewUtils.findPrebidCreativeSize(adView, object : AdViewUtils.PbFindSizeListener {
                    override fun success(width: Int, height: Int) = ad.wasPrebid(bidder, cpm)
                    override fun failure(error: PbFindSizeError) = Unit
                })
            }
            app?.onAdLoaded()
        }

        override fun onAdFailedToLoad(error: LoadAdError) {
            if (error.code == AdRequest.ERROR_CODE_NO_FILL || error.code == AdRequest.ERROR_CODE_MEDIATION_NO_FILL) {
                report(Fill(slotId, UNFILLED))
            }
            app?.onAdFailedToLoad(error)
        }

        override fun onAdOpened() { app?.onAdOpened() }
        override fun onAdClosed() { app?.onAdClosed() }
        override fun onAdClicked() { app?.onAdClicked() }
        override fun onAdImpression() { app?.onAdImpression() }
        override fun onAdSwipeGestureClicked() { app?.onAdSwipeGestureClicked() }
    }

    /** For an ad the app draws itself, such as native. [targeting] is `bidInfo.targetingKeywords`. */
    fun prebidRendered(slotId: String, targeting: Map<String, String>?) {
        val bidder = targeting?.get("hb_bidder") ?: return
        report(Fill(slotId, bidder, targeting["hb_pb"]?.toDoubleOrNull() ?: 0.0))
    }

    // endregion
    // region ---- What Google drew

    private fun googleDrew(slotId: String, view: BaseAdView?): GoogleAd {
        held.filter { it.view != null && it.view === view }.forEach { it.settle() }
        return GoogleAd(slotId, view).also {
            held += it
            it.listen()
            main.postDelayed(it::settle, SETTLE_MS)
        }
    }

    /**
     * An ad Google rendered, held until its source is final. A line item may carry the ad server's own
     * tag, whose impression is counted already: reported as Google's it would be billed twice.
     */
    private class GoogleAd(private val slotId: String, val view: BaseAdView?) {
        // Google names the line item for reservations only; its own demand has none to name.
        private var source =
            if (view?.responseInfo?.responseExtras?.containsKey("line_item_id") == false) GOOGLE_DEMAND else LINE_ITEM
        private var cpm = 0.0
        private var currency: String? = null
        private var loaderKey: String? = null
        private var settled = false

        private val managed = view as? AdManagerAdView
        private val appEvents: AppEventListener? = managed?.appEventListener
        private val appPaid: OnPaidEventListener? = view?.onPaidEventListener
        private val events = AppEventListener { name, info ->
            if (name == OWN_AD_EVENT) loaderKey = info
            appEvents?.onAppEvent(name, info)
        }
        private val paid = OnPaidEventListener { value ->
            if (source == LINE_ITEM || source == GOOGLE_DEMAND) {
                // Micros of one impression, and a CPM is the price of a thousand.
                cpm = value.valueMicros / 1000.0
                currency = value.currencyCode
            }
            appPaid?.onPaidEvent(value)
        }

        fun listen() {
            managed?.appEventListener = events
            view?.onPaidEventListener = paid
        }

        fun wasPrebid(bidder: String, cpm: Double) {
            source = bidder
            this.cpm = cpm
            currency = null
        }

        fun settle() {
            if (settled) return
            settled = true
            held -= this
            if (managed?.appEventListener === events) managed.appEventListener = appEvents
            if (view?.onPaidEventListener === paid) view.onPaidEventListener = appPaid
            report(Fill(slotId, source, cpm, currency, loaderKey))
        }
    }

    // endregion
    // region ---- Reporting

    private class Fill(
        val slotId: String, val source: String, val cpm: Double = 0.0, val currency: String? = null, val loaderKey: String? = null,
    )

    private class Slot(val key: String, val receipt: String, val expires: Long)

    /** What the ad server answered: its slots, and the names that mean the ad server itself. */
    private class Setup(json: JSONObject) {
        val beacon: String = json.getString("fillReceiptUrl")
        val ownBidders = strings(json, "bidders")
        val ownLoaders = strings(json, "loaderKeys")
        val slots: Map<String, Slot> = json.getJSONArray("slots").let { all ->
            (0 until all.length()).map(all::getJSONObject).associate {
                it.getString("id") to Slot(it.getString("placementKey"), it.getString("fillReceipt"), it.getLong("fillReceiptExpires"))
            }
        }
        val expires: Long = slots.values.minOfOrNull { it.expires } ?: 0L

        private fun strings(json: JSONObject, name: String): List<String> =
            json.optJSONArray(name)?.let { all -> (0 until all.length()).map(all::getString) } ?: emptyList()
    }

    private fun prebidFill(slotId: String, bid: Bid) =
        Fill(slotId, bid.prebid?.targeting?.get("hb_bidder") ?: "prebid", bid.price)

    private fun report(fill: Fill) {
        if (address == null) return
        waiting.addLast(fill)
        if (waiting.size > KEPT_FILLS) waiting.removeFirst()
        val current = setup
        if (current != null && System.currentTimeMillis() < current.expires - RENEW_BEFORE_MS) send(current) else load()
    }

    private fun send(setup: Setup) {
        while (waiting.isNotEmpty()) {
            val fill = waiting.removeFirst()
            val slot = setup.slots[fill.slotId]
            if (slot == null) {
                Log.w(TAG, "${fill.slotId} is not a slot of this header-bidding tag, so its fill is not reported")
                continue
            }
            val own = fill.source in setup.ownBidders || fill.source == LINE_ITEM && fill.loaderKey in setup.ownLoaders
            val source = if (own) OWN else fill.source
            val beacon = StringBuilder(setup.beacon)
                .append("?k=").append(encoded(slot.key))
                .append("&s=").append(encoded(source))
                .append("&t=").append(encoded(slot.receipt))
                .append("&e=").append(slot.expires)
                .append("&r=app")
            if (fill.cpm > 0) {
                beacon.append("&c=").append(String.format(Locale.US, "%.6f", fill.cpm))
                fill.currency?.let { beacon.append("&cur=").append(encoded(it)) }
            }
            network.execute { runCatching { get(beacon.toString()) } }
            onReport?.invoke(fill.slotId, source)
        }
    }

    private fun load() {
        val from = address
        if (from == null || loading) return
        val wait = loadedAt + RETRY_MS - System.currentTimeMillis()
        if (loadedAt > 0 && wait > 0) {
            loading = true
            main.postDelayed({ loading = false; loadedAt = 0; load() }, wait)
            return
        }
        loading = true
        loadedAt = System.currentTimeMillis()
        network.execute {
            val answer = runCatching { Setup(JSONObject(get(from))) }
            main.post {
                loading = false
                answer.onFailure { Log.w(TAG, "No slots from $from: ${it.message}") }
                if (from == address) answer.getOrNull()?.let {
                    setup = it
                    send(it)
                }
            }
        }
    }

    private fun get(url: String): String {
        val connection = URL(url).openConnection() as HttpURLConnection
        try {
            connection.connectTimeout = 10_000
            connection.readTimeout = 10_000
            connection.useCaches = false
            if (userAgent.isNotEmpty()) connection.setRequestProperty("User-Agent", userAgent)
            return connection.inputStream.bufferedReader().use { it.readText() }
        } finally {
            connection.disconnect()
        }
    }

    private fun encoded(value: String) = URLEncoder.encode(value, "UTF-8")

    // endregion

    /** An app in the background may never run again, so whatever is still held goes out now. */
    private val leaving = object : Application.ActivityLifecycleCallbacks {
        // By activity and not by count: one that was already open when reporting started also stops.
        private val visible = mutableSetOf<Activity>()
        override fun onActivityStarted(activity: Activity) { visible += activity }
        override fun onActivityStopped(activity: Activity) {
            if (visible.remove(activity) && visible.isEmpty()) held.toList().forEach { it.settle() }
        }

        override fun onActivityCreated(activity: Activity, state: Bundle?) = Unit
        override fun onActivityResumed(activity: Activity) = Unit
        override fun onActivityPaused(activity: Activity) = Unit
        override fun onActivitySaveInstanceState(activity: Activity, state: Bundle) = Unit
        override fun onActivityDestroyed(activity: Activity) = Unit
    }
}
