#include "../pccontrol/ScreenCoordinates.h"
#include <assert.h>

static void expect_point(ZXScreenFrame frame, double x, double y, double expected_x, double expected_y)
{
    ZXNormalizedPoint point = ZXNormalizeTouch(frame, x, y);
    assert(fabs(point.x - expected_x) < 1e-9);
    assert(fabs(point.y - expected_y) < 1e-9);
}

int main(void)
{
    // The same off-center physical point viewed in all four orientations.
    ZXScreenFrame portrait = ZXScreenFrameForPortrait(1242, 2208, ZXFrameUpright);
    ZXScreenFrame upside_down = ZXScreenFrameForPortrait(1242, 2208, ZXFrameUpsideDown);
    ZXScreenFrame left = ZXScreenFrameForPortrait(1242, 2208, ZXFrameRotatedLeft);
    ZXScreenFrame right = ZXScreenFrameForPortrait(1242, 2208, ZXFrameRotatedRight);
    assert(portrait.width == 1242 && portrait.height == 2208);
    assert(left.width == 2208 && left.height == 1242);
    assert(right.width == 2208 && right.height == 1242);
    expect_point(portrait, 310.5, 276, 0.25, 0.125);
    expect_point(upside_down, 931.5, 1932, 0.25, 0.125);
    expect_point(left, 276, 931.5, 0.25, 0.125);
    expect_point(right, 1932, 310.5, 0.25, 0.125);
    expect_point(left, 0, 0, 1.0, 0.0);
    expect_point(right, 0, 0, 0.0, 1.0);

    // On-disk iPhone 8 Plus recordings and live touches reach the same point.
    expect_point(ZXScreenFrameForPortrait(1080, 1920, ZXFrameUpright), 270, 240, 0.25, 0.125);

    // The mapping uses the orientation even when rotating preserves dimensions.
    ZXScreenFrame square = ZXScreenFrameForPortrait(1400, 1400, ZXFrameRotatedLeft);
    assert(square.width == 1400 && square.height == 1400);
    expect_point(square, 350, 700, 0.5, 0.25);
    expect_point(ZXScreenFrameForPortrait(1000, 3000, ZXFrameUpright), 100, 2700, 0.1, 0.9);
    expect_point(portrait, -10, 2500, 0.0, 1.0);

    // Raw render surface to public orientation quarter turns (normal vs landscape-render iPad).
    assert(ZXRenderQuarterTurns(ZXFrameUpright, 0) == 0);
    assert(ZXRenderQuarterTurns(ZXFrameUpsideDown, 0) == 2);
    assert(ZXRenderQuarterTurns(ZXFrameRotatedLeft, 0) == 3);
    assert(ZXRenderQuarterTurns(ZXFrameRotatedRight, 0) == 1);

    assert(ZXRenderQuarterTurns(ZXFrameUpright, 1) == 1);
    assert(ZXRenderQuarterTurns(ZXFrameUpsideDown, 1) == 3);
    assert(ZXRenderQuarterTurns(ZXFrameRotatedLeft, 1) == 0);
    assert(ZXRenderQuarterTurns(ZXFrameRotatedRight, 1) == 2);

    // Raw surface dimensions stay constant across app orientations.
    int raw_w = 0, raw_h = 0;
    ZXRawSurfaceSize(1242, 2208, 0, &raw_w, &raw_h);
    assert(raw_w == 1242 && raw_h == 2208);
    ZXRawSurfaceSize(2048, 2732, 1, &raw_w, &raw_h);
    assert(raw_w == 2732 && raw_h == 2048);

    // Downscaling rounds to positive even dimensions and never upscales.
    int sw = 0, sh = 0;
    ZXScaledEvenSize(1170, 2532, 1280, &sw, &sh);
    assert(sw == 590 && sh == 1280);
    ZXScaledEvenSize(1242, 2208, 720, &sw, &sh);
    assert(sw == 404 && sh == 720);
    ZXScaledEvenSize(640, 480, 1280, &sw, &sh);
    assert(sw == 640 && sh == 480);
    ZXScaledEvenSize(641, 481, 1280, &sw, &sh);
    assert(sw == 640 && sh == 480);
}
