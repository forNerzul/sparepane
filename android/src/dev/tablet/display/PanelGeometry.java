package dev.tablet.display;

/**
 * Pure geometry decisions, free of Android classes (covered by android/test.sh).
 * <p>Panel size: the app reports the whole physical panel in landscape order, in physical pixels, i.e. the display bounds the
 * window manager gives for the maximum window (cutouts and system bars included). The stream is drawn edge to edge over all of
 * it (display-cutout mode shortEdges/always, system bars hidden), so a punch-hole may cover a few pixels of the picture rather
 * than shrinking it; this keeps the Mac's virtual display and the touch mapping 1:1 with the panel.
 */
final class PanelGeometry {
    private PanelGeometry() {}

    static final int MAX_DIMENSION = 0xffff;   // the hello carries u16 sizes

    /** @return {width, height}: the larger side first (the app is landscape-only), each within 1..65535. */
    static int[] panelSize(int boundsW, int boundsH) {
        int w = clampDim(Math.max(boundsW, boundsH));
        int h = clampDim(Math.min(boundsW, boundsH));
        return new int[] {w, h};
    }

    private static int clampDim(int v) { return Math.max(1, Math.min(v, MAX_DIMENSION)); }

    /** Maps a view coordinate to a stream coordinate on one axis (the video is stretched over the whole view; axes are independent). */
    static int mapAxis(float v, int viewSize, int streamSize) {
        if (viewSize <= 0 || streamSize <= 0) return 0;
        int r = (int) Math.floor(v * streamSize / viewSize);
        return Math.max(0, Math.min(r, streamSize - 1));
    }
}
