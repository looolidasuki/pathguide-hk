package hk.pathguide.pathguide

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

class MallStillnessWindowTest {
    @Test
    fun requiresContinuous1500msQuietBeforeReportingStationary() {
        val window = MallStillnessWindow()
        var t = 10.0
        repeat(15) {
            window.add(t, accelerationGSquared = 0.0001, rotationRadPerSecSquared = 0.0004)
            t += 0.1
        }
        // 10.0 -> 11.4 is only 1.4s
        assertNull(window.stationarySample(11.4))

        window.add(11.5, accelerationGSquared = 0.0001, rotationRadPerSecSquared = 0.0004)
        assertEquals(11.5, window.stationarySample(11.6)!!, 1e-9)
        // Older than 0.3s from captured frame is rejected
        assertNull(window.stationarySample(11.9))
    }

    @Test
    fun gapOrMotionResetsQuietInterval() {
        val window = MallStillnessWindow()
        for (i in 0..16) {
            window.add((10 + i) / 10.0, 0.0, 0.0)
        }
        assertEquals(2.6, window.stationarySample(2.6)!!, 1e-9)

        // Motion spike breaks stillness
        window.add(2.7, accelerationGSquared = 0.05 * 0.05, rotationRadPerSecSquared = 0.0)
        assertNull(window.stationarySample(2.7))

        // Gap > 0.3s also resets stillness
        window.add(3.2, 0.0, 0.0)
        assertNull(window.stationarySample(3.2))
    }
}
