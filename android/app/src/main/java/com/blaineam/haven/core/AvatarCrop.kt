package com.blaineam.haven.core

import kotlin.math.ln
import kotlin.math.max
import kotlin.math.min
import kotlin.math.pow

/**
 * Which part of a picture becomes the round profile photo: a square, by its centre (a fraction of the picture's
 * width and height) and how far in it is zoomed. 1 is the largest square the picture holds, which is what Haven
 * showed before a picture could be cropped.
 *
 * The same rules as iOS (`AvatarCrop.swift`) and desktop: the square never leaves the picture, a zoom holds the
 * point under the fingers, and it stops where the photo friends receive would start to blur. No Android types, so
 * the rules are tested on their own.
 */
data class AvatarCrop(val centerX: Float = 0.5f, val centerY: Float = 0.5f, val zoom: Float = 1f) {

    /** A square of the picture, in its pixels. */
    data class Square(val left: Float, val top: Float, val side: Float)

    fun square(width: Int, height: Int): Square {
        val side = min(width, height) / zoom
        return Square(centerX * width - side / 2, centerY * height - side / 2, side)
    }

    /** The nearest crop that stays inside the picture and the zoom range. */
    fun clamped(width: Int, height: Int): AvatarCrop {
        val z = (if (zoom.isFinite()) zoom else 1f).coerceIn(1f, maxZoom(width, height))
        val half = min(width, height) / z / 2
        return AvatarCrop(inside(centerX, half / width), inside(centerY, half / height), z)
    }

    /** The picture dragged by a fraction of the square: it follows the finger, so the square goes the other way. */
    fun dragged(dx: Float, dy: Float, width: Int, height: Int): AvatarCrop {
        val side = min(width, height) / zoom
        return copy(centerX = centerX - dx * side / width, centerY = centerY - dy * side / height).clamped(width, height)
    }

    /** Zoomed to [target] while the point at [anchorX], [anchorY] (fractions of the square) stays where it is. */
    fun zoomedTo(target: Float, width: Int, height: Int, anchorX: Float = 0.5f, anchorY: Float = 0.5f): AvatarCrop {
        val before = square(width, height)
        val z = copy(zoom = target).clamped(width, height).zoom
        val side = min(width, height) / z
        return AvatarCrop(
            (before.left + anchorX * before.side + (0.5f - anchorX) * side) / width,
            (before.top + anchorY * before.side + (0.5f - anchorY) * side) / height, z,
        ).clamped(width, height)
    }

    /** The slider runs 0 to 1 and every bit of travel zooms by the same factor. */
    fun sliderValue(width: Int, height: Int): Float = (ln(zoom) / ln(maxZoom(width, height))).coerceIn(0f, 1f)

    companion object {
        /** One press of an arrow key, or one TalkBack move, as a share of the square. */
        const val NUDGE = 0.08f
        /** One press of a zoom button. */
        const val ZOOM_STEP = 1.25f

        /**
         * Up to 8 times, while the square still fills the photo friends receive. A small picture can always be
         * zoomed 3 times, so the control never does nothing.
         */
        fun maxZoom(width: Int, height: Int): Float =
            max(3f, min(8f, min(width, height).toFloat() / MediaTargets.AVATAR_LONG_EDGE))

        fun zoomAt(slider: Float, width: Int, height: Int): Float = maxZoom(width, height).pow(slider.coerceIn(0f, 1f))

        private fun inside(center: Float, half: Float): Float =
            if (!center.isFinite() || half >= 0.5f) 0.5f else center.coerceIn(half, 1 - half)
    }
}
