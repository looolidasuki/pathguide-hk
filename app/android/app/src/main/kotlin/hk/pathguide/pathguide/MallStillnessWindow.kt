package hk.pathguide.pathguide

/**
 * 商場門外靜止偵測窗口（純 Kotlin、不依賴 Android，可在 JVM 單元測試）。
 *
 * 演算法與常數與 iOS `RouteCameraPlugin.swift` 的 `MallStillnessWindow` 完全一致：
 * - 時間軸使用與相機影格相同的 monotonic host clock（秒）；
 * - 兩筆取樣間隔超過 0.3s 視為斷裂，重設靜止起點；
 * - 連續 1.5s 線性加速度 < 0.04 G 且角速度 < 0.1 rad/s 才判為靜止；
 * - 影格只讀取拍攝時間點（含）以前 0.3s 內的最新靜止取樣。
 */
class MallStillnessWindow {
    private data class Sample(val time: Double, val quiet: Boolean)

    private var lastTime: Double? = null
    private var quietSince: Double? = null
    private val samples = ArrayDeque<Sample>()

    fun add(time: Double, accelerationGSquared: Double, rotationRadPerSecSquared: Double) {
        if (!time.isFinite() || time < 0.0) return
        val prev = lastTime
        if (prev != null && time <= prev) return
        if (prev != null && time - prev > MAX_GAP_SECONDS) {
            quietSince = null
        }
        lastTime = time
        val quiet =
            accelerationGSquared.isFinite() &&
                rotationRadPerSecSquared.isFinite() &&
                accelerationGSquared >= 0.0 &&
                accelerationGSquared < MAX_ACCEL_G_SQ &&
                rotationRadPerSecSquared >= 0.0 &&
                rotationRadPerSecSquared < MAX_ROTATION_RAD_SQ
        quietSince = if (quiet) (quietSince ?: time) else null
        val since = quietSince
        val confirmed = since != null && (time - since) >= REQUIRED_QUIET_SECONDS
        samples.addLast(Sample(time, confirmed))
        while (samples.size > MAX_SAMPLES) {
            samples.removeFirst()
        }
    }

    fun stationarySample(atCapturedSeconds: Double): Double? {
        if (!atCapturedSeconds.isFinite()) return null
        val sample = samples.lastOrNull { it.time <= atCapturedSeconds } ?: return null
        if (atCapturedSeconds - sample.time > MAX_GAP_SECONDS || !sample.quiet) return null
        return sample.time
    }

    fun clear() {
        lastTime = null
        quietSince = null
        samples.clear()
    }

    companion object {
        const val GRAVITY_MPS2 = 9.80665
        private const val MAX_GAP_SECONDS = 0.3
        private const val REQUIRED_QUIET_SECONDS = 1.5
        private const val MAX_ACCEL_G_SQ = 0.04 * 0.04
        private const val MAX_ROTATION_RAD_SQ = 0.1 * 0.1
        private const val MAX_SAMPLES = 30
    }
}
