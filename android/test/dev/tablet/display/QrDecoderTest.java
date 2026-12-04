package dev.tablet.display;

import java.awt.image.BufferedImage;
import java.io.File;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;

import javax.imageio.ImageIO;

import com.google.zxing.BarcodeFormat;
import com.google.zxing.EncodeHintType;
import com.google.zxing.common.BitMatrix;
import com.google.zxing.qrcode.QRCodeWriter;
import com.google.zxing.qrcode.decoder.ErrorCorrectionLevel;

/**
 * QR decode path on a plain JVM (ZXing core from android/libs). Fixture test/fixtures/pairing-qr.png was rendered by the Mac host's
 * own QR generator (CoreImage CIQRCodeGenerator, level M, 8 px modules) for the link in test/fixtures/pairing-qr.txt, so this checks
 * ZXing against an independent encoder, through the same decodeLuma() call the camera preview uses. Usage: QrDecoderTest <fixtures dir>
 */
public class QrDecoderTest {
    static void check(String what, boolean ok) { ClientStateTest.check(what, ok); }

    public static void main(String[] args) throws Exception {
        File dir = new File(args[0]);
        String expected = new String(Files.readAllBytes(new File(dir, "pairing-qr.txt").toPath()), StandardCharsets.UTF_8).trim();
        BufferedImage png = ImageIO.read(new File(dir, "pairing-qr.png"));
        int w = png.getWidth(), h = png.getHeight();
        int[] px = png.getRGB(0, 0, w, h, null, 0, w);

        check("PNG from the Mac decodes (RGB path)", expected.equals(QrDecoder.decodeRgb(px, w, h)));
        PairingUri parsed = PairingUri.parse(expected);
        check("the decoded link is a valid pairing link", parsed != null && parsed.host.equals("192.168.200.224") && parsed.port == 7070);
        check("a non-ASCII Mac name survives (percent-encoded UTF-8)", parsed != null && parsed.name.equals("Café de Léonie"));

        // Camera-like frames: 1280x720 luma, QR at a smaller size on a grey background, every rotation a tablet camera may deliver.
        byte[] luma = lumaOf(px, w, h);
        for (int rot = 0; rot < 4; rot++) {
            for (int size : new int[] {420, 300}) {
                byte[] frame = frame(rotate(scale(luma, w, h, size), size, rot), size, 1280, 720, 400, 120);
                check("camera frame, QR " + size + " px, rotated " + (rot * 90) + "°: decodes (luma path)", expected.equals(QrDecoder.decodeLuma(frame, 1280, 720, false)));
            }
        }
        byte[] blurry = frame(blur(scale(luma, w, h, 360), 360), 360, 1280, 720, 300, 180);
        check("a slightly blurred frame decodes with the harder pass", expected.equals(QrDecoder.decodeLuma(blurry, 1280, 720, true)));

        check("a blank frame decodes to nothing", QrDecoder.decodeLuma(fill(1280 * 720, (byte) 128), 1280, 720, true) == null);
        check("noise decodes to nothing", QrDecoder.decodeLuma(noise(1280 * 720), 1280, 720, true) == null);
        check("too-small / short input is refused", QrDecoder.decodeLuma(new byte[10], 1280, 720, false) == null && QrDecoder.decodeLuma(null, 1280, 720, false) == null);

        // Another encoder (ZXing's own writer) with the same link: the decode path does not depend on the Mac's renderer.
        java.util.Map<EncodeHintType, Object> eh = new java.util.EnumMap<>(EncodeHintType.class);
        eh.put(EncodeHintType.ERROR_CORRECTION, ErrorCorrectionLevel.M);
        eh.put(EncodeHintType.MARGIN, 4);
        BitMatrix bm = new QRCodeWriter().encode(expected, BarcodeFormat.QR_CODE, 400, 400, eh);
        byte[] zl = new byte[400 * 400];
        for (int y = 0; y < 400; y++) for (int x = 0; x < 400; x++) zl[y * 400 + x] = (byte) (bm.get(x, y) ? 0 : 255);
        check("a QR written by ZXing's encoder decodes", expected.equals(QrDecoder.decodeLuma(frame(zl, 400, 1280, 720, 100, 100), 1280, 720, false)));

        // A QR that is not a pairing link decodes, but the scanner screen only accepts the sparepane scheme.
        BitMatrix other = new QRCodeWriter().encode("https://example.com/not-sparepane", BarcodeFormat.QR_CODE, 300, 300);
        byte[] ol = new byte[300 * 300];
        for (int y = 0; y < 300; y++) for (int x = 0; x < 300; x++) ol[y * 300 + x] = (byte) (other.get(x, y) ? 0 : 255);
        String text = QrDecoder.decodeLuma(frame(ol, 300, 1280, 720, 100, 100), 1280, 720, false);
        check("another QR decodes to its own text, which is not a pairing link", "https://example.com/not-sparepane".equals(text) && PairingUri.parse(text) == null && !text.startsWith(PairingUri.PREFIX));

        System.out.println((ClientStateTest.checks - ClientStateTest.failures) + "/" + ClientStateTest.checks + " QR checks passed");
        if (ClientStateTest.failures > 0) System.exit(1);
    }

    static byte[] lumaOf(int[] px, int w, int h) {
        byte[] l = new byte[w * h];
        for (int i = 0; i < l.length; i++) {
            int p = px[i];
            l[i] = (byte) (((p >> 16 & 0xff) * 299 + (p >> 8 & 0xff) * 587 + (p & 0xff) * 114) / 1000);
        }
        return l;
    }

    /** Nearest-neighbour square scale to size x size. */
    static byte[] scale(byte[] src, int w, int h, int size) {
        byte[] o = new byte[size * size];
        for (int y = 0; y < size; y++) for (int x = 0; x < size; x++) o[y * size + x] = src[(y * h / size) * w + (x * w / size)];
        return o;
    }

    static byte[] rotate(byte[] src, int n, int quarterTurns) {
        byte[] cur = src;
        for (int t = 0; t < quarterTurns; t++) {
            byte[] o = new byte[n * n];
            for (int y = 0; y < n; y++) for (int x = 0; x < n; x++) o[x * n + (n - 1 - y)] = cur[y * n + x];
            cur = o;
        }
        return cur;
    }

    static byte[] blur(byte[] src, int n) {
        byte[] o = new byte[src.length];
        for (int y = 1; y < n - 1; y++) for (int x = 1; x < n - 1; x++) {
            int s = 0;
            for (int dy = -1; dy <= 1; dy++) for (int dx = -1; dx <= 1; dx++) s += src[(y + dy) * n + x + dx] & 0xff;
            o[y * n + x] = (byte) (s / 9);
        }
        return o;
    }

    static byte[] frame(byte[] qr, int n, int fw, int fh, int left, int top) {
        byte[] f = fill(fw * fh, (byte) 110);
        for (int y = 0; y < n; y++) System.arraycopy(qr, y * n, f, (top + y) * fw + left, n);
        return f;
    }

    static byte[] fill(int len, byte v) { byte[] b = new byte[len]; java.util.Arrays.fill(b, v); return b; }

    static byte[] noise(int len) {
        byte[] b = new byte[len];
        new java.util.Random(42).nextBytes(b);
        return b;
    }
}
