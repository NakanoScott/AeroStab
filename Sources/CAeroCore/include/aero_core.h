#ifndef AERO_CORE_H
#define AERO_CORE_H

#include <stdint.h>
#include <stddef.h>
#include <stdbool.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef enum {
    AERO_FILTER_BICUBIC = 0,   // Catmull-Rom cubic (zero ringing, sharp, great for Log highlights)
    AERO_FILTER_LANCZOS3 = 1   // Lanczos-3 (maximum sharpness for telephoto jet detail)
} AeroFilterMode;

typedef enum {
    AERO_BORDER_CLAMP = 0,     // Edge pixel replication (clean for auto-crop tap margins)
    AERO_BORDER_BLACK = 1      // Neutral YUV black (for uncropped inspection)
} AeroBorderMode;

/// Resamples a single 10-bit or 12-bit planar channel (stored in little-endian uint16_t)
/// using exact separable pure-translation + uniform-scale interpolation.
/// Preserves raw Log code values with zero color space or range transformation.
///
/// @param src        Source plane buffer (width * height uint16_t elements)
/// @param dst        Destination plane buffer (width * height uint16_t elements)
/// @param scratch    Reusable float scratch buffer of size (width * height) floats
/// @param width      Plane width in pixels
/// @param height     Plane height in pixels
/// @param dx         Horizontal image shift in plane pixels (positive shifts image right)
/// @param dy         Vertical image shift in plane pixels (positive shifts image down)
/// @param scale      Uniform zoom factor (>= 1.0) centered on plane center
/// @param bitDepth   Channel bit depth (10 or 12)
/// @param neutralVal Neutral value for black border (0 or 64 for Y, 512 for 10-bit UV, 2048 for 12-bit UV)
/// @param filterMode Bicubic or Lanczos-3
/// @param borderMode Clamp or Black border
/// @param ditherSeed Frame index for deterministic subtle TPDF dither (pass 0 to disable dither)
void aero_resample_plane16(
    const uint16_t *src,
    uint16_t *dst,
    float *scratch,
    int width,
    int height,
    double dx,
    double dy,
    double scale,
    int bitDepth,
    uint16_t neutralVal,
    AeroFilterMode filterMode,
    AeroBorderMode borderMode,
    uint32_t ditherSeed
);

/// Resamples a single 8-bit planar channel with pure-translation + uniform-scale.
void aero_resample_plane8(
    const uint8_t *src,
    uint8_t *dst,
    float *scratch,
    int width,
    int height,
    double dx,
    double dy,
    double scale,
    uint8_t neutralVal,
    AeroFilterMode filterMode,
    AeroBorderMode borderMode
);

/// Result from sky-adaptive foreground silhouette tracker inside an RGBA ROI.
typedef struct {
    bool found;
    double centroidX;      // In ROI pixel coordinates
    double centroidY;
    double bboxMinX;
    double bboxMinY;
    double bboxMaxX;
    double bboxMaxY;
    int pixelCount;
    double confidence;     // 0.0 to 1.0
    double meanContrast;   // Mean Mahalanobis/color distance of foreground pixels from local sky
} AeroSilhouetteResult;

/// Segments the foreground aircraft silhouette inside an RGBA8888 ROI by modeling the
/// local sky/cloud background from the ROI perimeter ring, isolating the connected
/// component anchored nearest (predX, predY), and returning its weighted centroid and bbox.
/// Optional maskOut buffer (roiW * roiH bytes, may be NULL) receives 255 for target silhouette pixels.
AeroSilhouetteResult aero_sky_silhouette_track(
    const uint8_t *rgba,
    int roiW,
    int roiH,
    double predX,
    double predY,
    double prevArea,
    const uint8_t *exclusionMask, // optional roiW * roiH mask (non-zero pixels excluded)
    uint8_t *maskOut              // optional roiW * roiH output binary mask
);

/// Result from sub-pixel normalized cross-correlation (NCC) core matcher.
typedef struct {
    bool valid;
    double bestX;      // Center X of best match in search grayscale image
    double bestY;      // Center Y of best match in search grayscale image
    double score;      // Peak NCC score in [-1, 1]
    double sharpness;  // Peak-to-sidelobe ratio / distinctiveness
} AeroNCCResult;

/// Performs multi-step coarse-to-fine Normalized Cross-Correlation of a grayscale float template
/// inside a grayscale float search ROI around (predX, predY) with parabolic sub-pixel refinement.
AeroNCCResult aero_subpixel_ncc_match(
    const float *searchImg,
    int searchW,
    int searchH,
    const float *tmplImg,
    int tmplW,
    int tmplH,
    double predX,
    double predY,
    int maxRadius
);

/// Preview-only Log monitoring assist (applied strictly to display RGBA preview buffer,
/// NEVER to exported video).
/// mode: 0 = Off (Raw Log), 1 = S-Log3 Assist, 2 = N-Log Assist, 3 = Generic Log Boost
void aero_apply_log_preview_rgba(
    uint8_t *rgba,
    int width,
    int height,
    int mode
);

/// Result from sub-pixel Pyramid Weighted-ZNCC + Robust IRLS Gauss-Newton (Lucas-Kanade) tracker.
typedef struct {
    bool valid;
    double newX;       // Exact sub-pixel center X in currGray
    double newY;       // Exact sub-pixel center Y in currGray
    double znccScore;  // Weighted zero-mean normalized cross-correlation [-1, 1]
    double fbError;    // Forward-backward loop closure error in pixels (small <0.5 = rock-solid lock)
    double inlierRatio;// Fraction of patch pixels consistent with rigid translation (detects occlusion/heat haze)
} AeroLKTrackResult;

/// Extracts a contrast-normalized grayscale float image (0..255) from RGBA8888,
/// applying gentle local gamma/contrast boost so flat S-Log3/N-Log low-vis jets
/// yield strong, clean spatial gradients for sub-pixel tracking.
void aero_rgba_to_track_luma(
    const uint8_t *rgba,
    float *lumaOut,
    int width,
    int height
);

/// Tracks a patch centered at exact floating-point (prevX, prevY) in prevGray
/// into currGray starting around (initX, initY) using:
///   1. Exact bilinear sub-pixel template extraction (zero integer rounding jitter!)
///   2. 3-level coarse-to-fine Weighted-ZNCC search (handles +/-88px single-frame shake)
///   3. Robust IRLS Huber Inverse-Compositional Gauss-Newton refinement (~0.02px precision, heat-haze immune)
///   4. Forward-backward consistency loop check (flags occlusions reliably)
AeroLKTrackResult aero_pyramid_lk_track(
    const float *prevGray,
    const float *currGray,
    int imgW,
    int imgH,
    double prevX,
    double prevY,
    double initX,
    double initY,
    int patchW,
    int patchH,
    int maxSearchRadius,
    const uint8_t *exclusionMaskFull // optional imgW*imgH mask (non-zero pixels excluded)
);

/// Extracts an exact sub-pixel bilinear-sampled patch centered at (cx, cy) into patchOut (patchW * patchH floats).
void aero_extract_subpixel_patch(
    const float *gray,
    int imgW,
    int imgH,
    double cx,
    double cy,
    int patchW,
    int patchH,
    float *patchOut
);

/// Matches a stored exact sub-pixel reference patch against currGray around (predX, predY)
/// using Weighted-ZNCC + IRLS Gauss-Newton refinement (used as gentle zero-drift anchor).
AeroLKTrackResult aero_match_ref_patch(
    const float *refPatch,
    int patchW,
    int patchH,
    const float *currGray,
    int imgW,
    int imgH,
    double predX,
    double predY,
    int maxSearchRadius
);

/// Computes centroid, bounding box, and area of a CVPixelBuffer/uint8 mask (non-zero = foreground)
/// optionally restricted to a specific instance label (if targetLabel > 0, matches == targetLabel;
/// if targetLabel == 0, matches > 0).
typedef struct {
    bool found;
    double centroidX;
    double centroidY;
    double minX;
    double minY;
    double maxX;
    double maxY;
    int pixelCount;
} AeroMaskStats;

AeroMaskStats aero_mask_stats(
    const uint8_t *mask,
    int width,
    int height,
    int bytesPerRow,
    uint8_t targetLabel
);

#ifdef __cplusplus
}
#endif

#endif /* AERO_CORE_H */
