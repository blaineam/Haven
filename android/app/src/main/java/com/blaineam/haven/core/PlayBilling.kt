package com.blaineam.haven.core

import android.app.Activity
import android.content.Context
import androidx.compose.runtime.mutableStateOf
import com.android.billingclient.api.AcknowledgePurchaseParams
import com.android.billingclient.api.BillingClient
import com.android.billingclient.api.BillingClientStateListener
import com.android.billingclient.api.BillingFlowParams
import com.android.billingclient.api.BillingResult
import com.android.billingclient.api.ProductDetails
import com.android.billingclient.api.Purchase
import com.android.billingclient.api.PurchasesUpdatedListener
import com.android.billingclient.api.QueryProductDetailsParams
import com.android.billingclient.api.QueryPurchasesParams

/** One product row for the paywall; [price] is Play's store-localized string. */
data class PlusProduct(val id: String, val price: String, internal val details: ProductDetails)

/**
 * Play Billing wrapper for Haven Plus: lifetime is INAPP, monthly/yearly are SUBS. Entitlement is the
 * union of purchased products in state PURCHASED. Restore = re-query. Never talks to a Haven server.
 */
object PlayBilling {
    val products = mutableStateOf<List<PlusProduct>>(emptyList())
    val message = mutableStateOf<String?>(null)

    private var client: BillingClient? = null
    private var appContext: Context? = null

    private val listener = PurchasesUpdatedListener { result, purchases ->
        if (result.responseCode == BillingClient.BillingResponseCode.OK && purchases != null) handle(purchases)
        else if (result.responseCode != BillingClient.BillingResponseCode.USER_CANCELED) message.value = result.debugMessage
    }

    fun start(context: Context) {
        appContext = context.applicationContext
        val c = client ?: BillingClient.newBuilder(context.applicationContext)
            .setListener(listener).enablePendingPurchases().build().also { client = it }
        if (c.isReady) { refresh(); return }
        c.startConnection(object : BillingClientStateListener {
            override fun onBillingSetupFinished(r: BillingResult) {
                if (r.responseCode == BillingClient.BillingResponseCode.OK) refresh()
            }
            override fun onBillingServiceDisconnected() { /* retried on the next start() */ }
        })
    }

    /** Re-query purchases and product prices (also what "Restore purchases" does). */
    fun refresh() {
        queryPurchases()
        queryProducts()
    }

    private fun queryPurchases() {
        val c = client?.takeIf { it.isReady } ?: return
        val found = java.util.concurrent.atomic.AtomicInteger(0)
        val any = java.util.concurrent.atomic.AtomicBoolean(false)
        for (type in listOf(BillingClient.ProductType.INAPP, BillingClient.ProductType.SUBS)) {
            c.queryPurchasesAsync(QueryPurchasesParams.newBuilder().setProductType(type).build()) { r, list ->
                if (r.responseCode == BillingClient.BillingResponseCode.OK) {
                    if (handle(list)) any.set(true)
                }
                if (found.incrementAndGet() == 2 && r.responseCode == BillingClient.BillingResponseCode.OK) {
                    Entitlement.setPurchased(any.get())
                }
            }
        }
    }

    /** Acknowledge + report whether any of [purchases] grants Plus. */
    private fun handle(purchases: List<Purchase>): Boolean {
        var grants = false
        for (p in purchases) {
            if (p.purchaseState != Purchase.PurchaseState.PURCHASED) continue
            if (p.products.none { it in ids }) continue
            grants = true
            if (!p.isAcknowledged) {
                client?.acknowledgePurchase(
                    AcknowledgePurchaseParams.newBuilder().setPurchaseToken(p.purchaseToken).build()) { }
            }
        }
        if (grants) Entitlement.setPurchased(true)
        return grants
    }

    private val ids = listOf(PlusPolicy.PRODUCT_MONTHLY, PlusPolicy.PRODUCT_YEARLY, PlusPolicy.PRODUCT_LIFETIME)

    private fun queryProducts() {
        val c = client?.takeIf { it.isReady } ?: return
        fun q(type: String, productIds: List<String>) {
            val params = QueryProductDetailsParams.newBuilder().setProductList(productIds.map {
                QueryProductDetailsParams.Product.newBuilder().setProductId(it).setProductType(type).build()
            }).build()
            c.queryProductDetailsAsync(params) { r, list ->
                if (r.responseCode != BillingClient.BillingResponseCode.OK) return@queryProductDetailsAsync
                val rows = list.mapNotNull { d ->
                    val price = if (type == BillingClient.ProductType.INAPP) d.oneTimePurchaseOfferDetails?.formattedPrice
                    else d.subscriptionOfferDetails?.firstOrNull()?.pricingPhases?.pricingPhaseList?.lastOrNull()?.formattedPrice
                    price?.let { PlusProduct(d.productId, it, d) }
                }
                products.value = (products.value.filter { o -> rows.none { it.id == o.id } } + rows)
                    .sortedBy { ids.indexOf(it.id) }
            }
        }
        q(BillingClient.ProductType.SUBS, listOf(PlusPolicy.PRODUCT_MONTHLY, PlusPolicy.PRODUCT_YEARLY))
        q(BillingClient.ProductType.INAPP, listOf(PlusPolicy.PRODUCT_LIFETIME))
    }

    fun purchase(activity: Activity, product: PlusProduct) {
        val c = client?.takeIf { it.isReady } ?: return
        val pd = BillingFlowParams.ProductDetailsParams.newBuilder().setProductDetails(product.details).apply {
            product.details.subscriptionOfferDetails?.firstOrNull()?.offerToken?.let { setOfferToken(it) }
        }.build()
        c.launchBillingFlow(activity, BillingFlowParams.newBuilder().setProductDetailsParamsList(listOf(pd)).build())
    }
}
