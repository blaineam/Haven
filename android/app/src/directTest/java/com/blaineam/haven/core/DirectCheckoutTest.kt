package com.blaineam.haven.core

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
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

    @Test fun severalStartedCheckoutsAreKept() {
        assertEquals("as earlier versions wrote it", listOf("cs_1"), DirectUnlock.sessionsIn("cs_1"))
        assertEquals(listOf("cs_1", "cs_2"), DirectUnlock.sessionsIn("cs_1\n cs_2 \n\n"))
        assertEquals(emptyList<String>(), DirectUnlock.sessionsIn(null))
    }

    @Test fun severalClaimsGiveOneAnswer() {
        val on = DirectUnlock.Outcome.ACTIVATED; val pending = DirectUnlock.Outcome.PENDING; val limit = DirectUnlock.Outcome.INSTALL_LIMIT
        assertEquals(pending, DirectUnlock.betterOf(null, pending))
        assertEquals(on, DirectUnlock.betterOf(on, DirectUnlock.Outcome.OFFLINE))
        assertEquals(on, DirectUnlock.betterOf(pending, on))
        assertEquals(limit, DirectUnlock.betterOf(limit, pending))
        assertEquals(limit, DirectUnlock.betterOf(pending, limit))
    }

    @Test fun aLicenceIsRefreshedNearItsDateAndPastItsGrace() {
        val day = 24L * 3600; val now = 1_800_000_000L
        for (left in listOf(4 * day, 0L, -1 * day, -8 * day, -30 * day)) assertTrue("$left", DirectUnlock.refreshDue(now + left, now))
        for (left in listOf(6 * day, -31 * day)) assertFalse("$left", DirectUnlock.refreshDue(now + left, now))
        assertFalse("bought once needs no refresh", DirectUnlock.refreshDue(0, now))
        assertTrue(DirectUnlock.stillServed(0, now) && !DirectUnlock.stillServed(now - 31 * day, now))
    }

    @Test fun theListOfWithdrawnLicencesIsReadOnceADay() {
        val now = 1_800_000_000L
        assertTrue(DirectUnlock.revocationsDue(0, now))
        assertFalse(DirectUnlock.revocationsDue(now, now) || DirectUnlock.revocationsDue(now - 24 * 3600 + 1, now))
        assertTrue(DirectUnlock.revocationsDue(now - 24 * 3600, now))
        assertTrue("the clock went back", DirectUnlock.revocationsDue(now + 60, now))
    }

    /** The plans the live catalog sells for Haven (Licensing repo, product `haven`). */
    @Test fun plansMatchTheCatalog() {
        assertEquals(listOf("plus-yearly", "plus-lifetime"), DirectUnlock.Plan.entries.map { it.id })
    }
}
