package com.woundmeasurement.app.pipeline

import android.graphics.Bitmap
import androidx.compose.material3.MaterialTheme
import androidx.compose.ui.test.*
import androidx.compose.ui.test.junit4.createComposeRule
import org.json.JSONObject
import org.junit.Assert.*
import org.junit.Rule
import org.junit.Test

class RasterProvenanceTest {
    @get:Rule val compose = createComposeRule()
    private fun raster(baseline: Boolean = true): EditRaster {
        val mask = ByteArray(64) { if (it % 8 in 2..5 && it / 8 in 2..5) 1 else 0 }
        return EditRaster(mask, ByteArray(64) { 1 }, mask.copyOf(), 0f, 0f, 8, 8,
            1f, .123, tissueEditedPx = 7, maskPx = 16, canvasW = 8, canvasH = 8,
            autoBaseline = if (baseline) ByteArray(64) { 2 } else null)
    }
    @Test fun codecPreservesBaselineAndLegacySavedCounts() {
        for (hasBaseline in listOf(true, false)) {
            val original = raster(hasBaseline)
            val (png, json) = EditRasterCodec.encode(original)!!
            val restored = EditRasterCodec.decode(png, json, 8, 8)!!
            assertTrue(EditRasterIdentity.sameContent(original, restored))
            assertEquals(7, restored.tissueEditedPx)
            assertEquals(hasBaseline, restored.autoBaseline != null)
            if (hasBaseline) assertArrayEquals(original.autoBaseline, restored.autoBaseline)
            else {
                val legacy = JSONObject(json).apply { remove("tissue_edit_count_known") }.toString()
                assertEquals(7, EditRasterCodec.decode(png, legacy, 8, 8)!!.tissueEditedPx)
            }
        }
    }
    @Test fun rejectsCorruptBaselineAndWrongCanvas() {
        val (png, json) = EditRasterCodec.encode(raster())!!
        assertNull(EditRasterCodec.decode(png, json, 9, 8))
        val bad = JSONObject(json).put("baseline_plane", false).toString()
        assertNull(EditRasterCodec.decode(png, bad, 8, 8))
    }
    @Test fun identityRequiresExactPixelsAndCoordinates() {
        val a = raster(); val b = raster()
        assertTrue(EditRasterIdentity.sameContent(a, b))
        b.tissue[18] = 3
        assertFalse(EditRasterIdentity.sameContent(a, b))
        b.tissue[18] = 1
        assertTrue(EditRasterIdentity.sameContent(a, b))
        b.mask[18] = 0
        assertFalse(EditRasterIdentity.sameContent(a, b))
    }
    @Test fun editorNoChangesReturnsOriginalEvenWithoutHistoricalBaseline() {
        val original = raster(false)
        val polygon = listOf(listOf(2,2), listOf(5,2), listOf(5,5), listOf(2,5))
        var result: EditRaster? = null
        var area: Double? = null
        val bitmap = Bitmap.createBitmap(8,8,Bitmap.Config.ARGB_8888).apply { eraseColor(0xff885544.toInt()) }
        compose.setContent { MaterialTheme {
            WoundEditScreen(bitmap = bitmap, initialPolygon = polygon, originalArea = 16.2,
                tissueFrac = mapOf("granulation" to 1.0), exudate = 0,
                // No fresh calibration. Supplying a new scale is an edit even without a stroke.
                mmPerPx = null, resume = original, onCancel = {},
                onDone = { _, _, _, a, _, r -> result = r; area = a })
        } }
        val before = compose.onNodeWithText("完成修邊").fetchSemanticsNode().boundsInRoot
        compose.onNodeWithContentDescription("放大").performClick()
        compose.onNodeWithText("看原圖").performClick()
        compose.onNodeWithText("回修邊").assertIsDisplayed()
        compose.onNodeWithContentDescription("復原").assertIsNotEnabled()
        compose.onNodeWithContentDescription("重做").assertIsNotEnabled()
        compose.onNodeWithText("回修邊").performClick()
        val after = compose.onNodeWithText("完成修邊").fetchSemanticsNode().boundsInRoot
        assertEquals(before, after)
        compose.onNodeWithText("完成修邊").performClick()
        compose.runOnIdle {
            assertSame(original, result)
            assertEquals(7, result!!.tissueEditedPx)
            assertEquals(16.2, area!!, 0.0)
            assertEquals(.123, result!!.cm2PerPx!!, 0.0)
        }
    }

    @Test fun editorRecalibrationUpdatesAreaEvenWithoutDrawing() {
        val mask = ByteArray(16 * 16) { if (it % 16 in 3..12 && it / 16 in 3..12) 1 else 0 }
        val original = EditRaster(mask, mask.copyOf(), mask.copyOf(), 0f, 0f, 16, 16,
            1f, .01, maskPx = 100, canvasW = 16, canvasH = 16)
        val bitmap = Bitmap.createBitmap(16, 16, Bitmap.Config.ARGB_8888).apply { eraseColor(0xff885544.toInt()) }
        val polygon = listOf(listOf(3, 3), listOf(12, 3), listOf(12, 12), listOf(3, 12))
        var result: EditRaster? = null
        var area: Double? = null
        compose.setContent { MaterialTheme {
            WoundEditScreen(bitmap = bitmap, initialPolygon = polygon, originalArea = 1.0,
                tissueFrac = mapOf("granulation" to 1.0), exudate = 0,
                mmPerPx = 2.0, resume = original, onCancel = {},
                onDone = { _, _, _, a, _, r -> result = r; area = a })
        } }
        compose.onNodeWithText("完成修邊").performClick()
        compose.runOnIdle {
            val updated = requireNotNull(result)
            assertNotSame(original, updated)
            assertArrayEquals(original.mask, updated.mask)
            assertEquals(.01, original.cm2PerPx!!, 0.0)
            assertEquals(.04, updated.cm2PerPx!!, 1e-12)
            assertEquals(4.0, area!!, 1e-12)
        }
    }
}
