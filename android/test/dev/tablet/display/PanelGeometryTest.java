package dev.tablet.display;

/** Plain-JVM tests of {@link PanelGeometry}: the panel size reported in the hello and the touch mapping for any aspect ratio. */
final class PanelGeometryTest {
    private PanelGeometryTest() {}

    static void check(String what, boolean ok) { ClientStateTest.check(what, ok); }

    static boolean size(int w, int h, int ew, int eh) {
        int[] s = PanelGeometry.panelSize(w, h);
        return s[0] == ew && s[1] == eh;
    }

    static void run() {
        check("tablet landscape bounds", size(1280, 800, 1280, 800));
        check("tablet reported portrait is swapped to landscape", size(800, 1280, 1280, 800));
        check("Flip5 main screen landscape (very wide)", size(2640, 1080, 2640, 1080));
        check("Flip5 main screen portrait is swapped", size(1080, 2640, 2640, 1080));
        check("square panel stays square", size(1000, 1000, 1000, 1000));
        check("zero or negative sizes fall back to a safe minimum", size(0, -5, 1, 1));
        check("sizes beyond the protocol's u16 are clamped", size(100000, 70000, 65535, 65535));

        check("touch at the top-left maps to 0", PanelGeometry.mapAxis(0f, 2640, 2640) == 0);
        check("touch at the far edge maps to the last pixel", PanelGeometry.mapAxis(2639.9f, 2640, 2640) == 2639);
        check("touch past the edge is clamped", PanelGeometry.mapAxis(5000f, 2640, 1920) == 1919 && PanelGeometry.mapAxis(-3f, 2640, 1920) == 0);
        check("view wider than the stream scales down", PanelGeometry.mapAxis(1320f, 2640, 1280) == 640);
        check("view narrower than the stream scales up", PanelGeometry.mapAxis(540f, 1080, 2160) == 1080);
        check("independent axes: 2.44:1 panel onto a 16:10 stream", PanelGeometry.mapAxis(2640f * 0.25f, 2640, 1280) == 320
                && PanelGeometry.mapAxis(1080f * 0.75f, 1080, 800) == 600);
        check("an unknown (zero) view or stream size maps to 0", PanelGeometry.mapAxis(10f, 0, 100) == 0 && PanelGeometry.mapAxis(10f, 100, 0) == 0);
    }
}
