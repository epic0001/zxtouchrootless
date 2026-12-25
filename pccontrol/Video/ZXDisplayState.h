#ifndef ZX_DISPLAY_STATE_H
#define ZX_DISPLAY_STATE_H

#import <Foundation/Foundation.h>
#include "../ScreenCoordinates.h"

#ifdef __cplusplus
extern "C" {
#endif

typedef struct {
    int portraitWidth;
    int portraitHeight;
    int surfaceWidth;
    int surfaceHeight;
    ZXFrameRotation orientation;
    BOOL landscapeRenderSurface;
    BOOL displayOn;
    BOOL valid;
    uint64_t geometryGeneration;
} ZXDisplaySnapshot;

void zxDisplayStateStartMonitoring(void);
void zxDisplayStateStopMonitoring(void);
ZXDisplaySnapshot zxDisplayStateSnapshot(void);
ZXDisplaySnapshot zxDisplayStateRefreshNow(void);

#ifdef __cplusplus
}
#endif

#endif
