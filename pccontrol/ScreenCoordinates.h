#ifndef ZX_SCREEN_COORDINATES_H
#define ZX_SCREEN_COORDINATES_H

#include <math.h>

// Rotation applied to the portrait image to produce the public screen frame.
typedef enum {
    ZXFrameUpright = 1,
    ZXFrameUpsideDown = 2,
    ZXFrameRotatedLeft = 3,
    ZXFrameRotatedRight = 4,
} ZXFrameRotation;

typedef struct {
    int width;
    int height;
    ZXFrameRotation rotation;
} ZXScreenFrame;

typedef struct {
    double x;
    double y;
} ZXNormalizedPoint;

static inline ZXScreenFrame ZXScreenFrameForPortrait(int width, int height, ZXFrameRotation rotation)
{
    if (rotation == ZXFrameRotatedLeft || rotation == ZXFrameRotatedRight) {
        return (ZXScreenFrame){height, width, rotation};
    }
    return (ZXScreenFrame){width, height, rotation};
}

// IOHID uses normalized portrait axes, even when the frame has been rotated.
static inline ZXNormalizedPoint ZXNormalizeTouch(ZXScreenFrame frame, double x, double y)
{
    double u = fmin(fmax(x / frame.width, 0.0), 1.0);
    double v = fmin(fmax(y / frame.height, 0.0), 1.0);
    switch (frame.rotation) {
        case ZXFrameUpsideDown: return (ZXNormalizedPoint){1.0 - u, 1.0 - v};
        case ZXFrameRotatedLeft: return (ZXNormalizedPoint){1.0 - v, u};
        case ZXFrameRotatedRight: return (ZXNormalizedPoint){v, 1.0 - u};
        case ZXFrameUpright: return (ZXNormalizedPoint){u, v};
    }
    return (ZXNormalizedPoint){u, v};
}

// Clockwise 90-degree turns (0..3) required to rotate the raw render surface
// into the public screen orientation used by screenshot(), ocr(), and touch().
static inline unsigned ZXRenderQuarterTurns(ZXFrameRotation rotation, int landscapeRenderSurface)
{
    unsigned turns = 0;
    switch (rotation) {
        case ZXFrameUpsideDown: turns = 2; break;
        case ZXFrameRotatedLeft: turns = 3; break;
        case ZXFrameRotatedRight: turns = 1; break;
        case ZXFrameUpright:
        default: turns = 0; break;
    }
    return (turns + (landscapeRenderSurface ? 1u : 0u)) & 3u;
}

// Raw CARenderServerRenderDisplay surface pixel dimensions for a portrait display.
static inline void ZXRawSurfaceSize(int portraitWidth, int portraitHeight, int landscapeRenderSurface,
                                    int *outWidth, int *outHeight)
{
    if (outWidth) *outWidth = landscapeRenderSurface ? portraitHeight : portraitWidth;
    if (outHeight) *outHeight = landscapeRenderSurface ? portraitWidth : portraitHeight;
}

// Scale (srcWidth, srcHeight) so the longer edge does not exceed maxDim without
// upscaling, rounding both dimensions to positive even integers for NV12/H.264.
static inline void ZXScaledEvenSize(int srcWidth, int srcHeight, int maxDim,
                                    int *outWidth, int *outHeight)
{
    if (srcWidth <= 0 || srcHeight <= 0) {
        if (outWidth) *outWidth = 0;
        if (outHeight) *outHeight = 0;
        return;
    }

    int longEdge = srcWidth > srcHeight ? srcWidth : srcHeight;
    double scale = 1.0;
    if (maxDim > 0 && longEdge > maxDim) {
        scale = (double)maxDim / (double)longEdge;
    }

    int w = ((int)floor((double)srcWidth * scale) / 2) * 2;
    int h = ((int)floor((double)srcHeight * scale) / 2) * 2;
    if (w < 2) w = 2;
    if (h < 2) h = 2;

    if (outWidth) *outWidth = w;
    if (outHeight) *outHeight = h;
}

#endif
