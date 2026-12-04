package dev.tablet.display;

import com.google.zxing.BinaryBitmap;
import com.google.zxing.DecodeHintType;
import com.google.zxing.NotFoundException;
import com.google.zxing.PlanarYUVLuminanceSource;
import com.google.zxing.ReaderException;
import com.google.zxing.RGBLuminanceSource;
import com.google.zxing.LuminanceSource;
import com.google.zxing.BarcodeFormat;
import com.google.zxing.common.HybridBinarizer;
import com.google.zxing.qrcode.QRCodeReader;

import java.util.Collections;
import java.util.EnumMap;
import java.util.Map;

/**
 * QR decoding with ZXing core (vendored in android/libs, see its README). No Android classes: the camera preview feeds the Y
 * (luma) plane of an NV21 frame to {@link #decodeLuma}; the JVM test feeds pixels of a PNG to {@link #decodeRgb}.
 * Only QR codes are tried; the caller decides what a decoded text means.
 */
final class QrDecoder {
    private QrDecoder() {}

    private static Map<DecodeHintType, Object> hints(boolean harder) {
        Map<DecodeHintType, Object> h = new EnumMap<>(DecodeHintType.class);
        h.put(DecodeHintType.POSSIBLE_FORMATS, Collections.singletonList(BarcodeFormat.QR_CODE));
        h.put(DecodeHintType.CHARACTER_SET, "UTF-8");
        if (harder) h.put(DecodeHintType.TRY_HARDER, Boolean.TRUE);
        return h;
    }

    /** @param luma at least width*height bytes, row-major, 0 = black (the first width*height bytes of an NV21 preview frame) */
    static String decodeLuma(byte[] luma, int width, int height, boolean harder) {
        if (luma == null || width < 21 || height < 21 || luma.length < width * height) return null;
        return decode(new PlanarYUVLuminanceSource(luma, width, height, 0, 0, width, height, false), harder);
    }

    /** @param argb width*height packed 0xAARRGGBB pixels */
    static String decodeRgb(int[] argb, int width, int height) {
        if (argb == null || argb.length < width * height) return null;
        return decode(new RGBLuminanceSource(width, height, argb), true);
    }

    private static String decode(LuminanceSource source, boolean harder) {
        try {
            return new QRCodeReader().decode(new BinaryBitmap(new HybridBinarizer(source)), hints(harder)).getText();
        } catch (NotFoundException e) {
            return null;   // no QR in this frame: the normal case while the camera moves
        } catch (ReaderException e) {
            return null;   // found something unreadable (checksum / format): try the next frame
        }
    }
}
