package com.blaineam.haven.core

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

/** Runs in the direct build only: what the app accepts from the Licensing service when someone starts a purchase. */
class DirectCheckoutTest {
    private fun answer(url: String, session: String = "cs_test_1") = """{"url":"$url","session_id":"$session"}"""

    @Test fun aStripePageIsOpened() {
        assertTrue(DirectUnlock.AVAILABLE)
        assertEquals("https://checkout.stripe.com/c/pay/x" to "cs_test_1", DirectUnlock.checkoutFrom(200, answer("https://checkout.stripe.com/c/pay/x")))
    }

    @Test fun nothingElseIsOpened() {
        for (u in listOf("http://checkout.stripe.com/x", "https://checkout.stripe.com.evil.example/x", "https://evilstripe.com/x",
            "https://checkout.stripe.com@evil.example/x", "javascript:alert(1)", "intent://x", "")) {
            assertNull(u, DirectUnlock.checkoutFrom(200, answer(u)))
        }
        assertNull("no session to claim", DirectUnlock.checkoutFrom(200, answer("https://checkout.stripe.com/x", "")))
        assertNull(DirectUnlock.checkoutFrom(500, answer("https://checkout.stripe.com/x")))
        assertNull(DirectUnlock.checkoutFrom(200, "not json"))
    }

    /** The plans the live catalog sells for Haven (Licensing repo, product `haven`). */
    @Test fun plansMatchTheCatalog() {
        assertEquals(listOf("plus-yearly", "plus-lifetime"), DirectUnlock.Plan.entries.map { it.id })
    }
}
