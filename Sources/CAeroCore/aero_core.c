#include "aero_core.h"

#include <math.h>
#include <stdlib.h>
#include <string.h>
#include <dispatch/dispatch.h>

#ifndef M_PI
#define M_PI 3.14159265358979323846
#endif

// ============================================================================
// 1. Separable 10-bit / 12-bit / 8-bit Pure-Translation + Scale Resampler
// ============================================================================

#define MAX_TAPS 6

typedef struct {
    int startIdx;
    float w[MAX_TAPS];
} TapEntry;

static inline float catmull_rom(float x) {
    float ax = fabsf(x);
    if (ax < 1.0f) {
        return (1.5f * ax - 2.5f) * ax * ax + 1.0f;
    } else if (ax < 2.0f) {
        return ((-0.5f * ax + 2.5f) * ax - 4.0f) * ax + 2.0f;
    }
    return 0.0f;
}

static inline float lanczos3(float x) {
    float ax = fabsf(x);
    if (ax < 1e-6f) return 1.0f;
    if (ax >= 3.0f) return 0.0f;
    float px = (float)M_PI * ax;
    float px3 = px / 3.0f;
    return (sinf(px) / px) * (sinf(px3) / px3);
}

static void build_tap_table(
    TapEntry *table,
    int outSize,
    double shift,
    double scale,
    AeroFilterMode mode,
    int *outMinIdx,
    int *outMaxIdx
) {
    int radius = (mode == AERO_FILTER_LANCZOS3) ? 3 : 2;
    int taps = radius * 2;
    double half = 0.5 * (double)outSize;
    double invScale = 1.0 / (scale > 1e-6 ? scale : 1.0);

    int minIdx = outSize;
    int maxIdx = -1;

    for (int o = 0; o < outSize; o++) {
        // Continuous center-aligned coordinate mapping:
        // s_cont = W/2 + ((o + 0.5) - W/2) / scale - shift
        double s = half + (((double)o + 0.5) - half) * invScale - shift - 0.5;
        int base = (int)floor(s) - (radius - 1);
        table[o].startIdx = base;

        float sum = 0.0f;
        for (int k = 0; k < taps; k++) {
            float dist = (float)((double)(base + k) - s);
            float w = (mode == AERO_FILTER_LANCZOS3) ? lanczos3(dist) : catmull_rom(dist);
            table[o].w[k] = w;
            sum += w;
        }
        if (fabsf(sum) > 1e-6f) {
            float invSum = 1.0f / sum;
            for (int k = 0; k < taps; k++) {
                table[o].w[k] *= invSum;
            }
        }
        for (int k = taps; k < MAX_TAPS; k++) {
            table[o].w[k] = 0.0f;
        }

        if (base < minIdx) minIdx = base;
        if (base + taps - 1 > maxIdx) maxIdx = base + taps - 1;
    }

    if (outMinIdx) *outMinIdx = minIdx;
    if (outMaxIdx) *outMaxIdx = maxIdx;
}

static inline uint32_t splitmix32(uint32_t x) {
    x += 0x9e3779b9u;
    x = (x ^ (x >> 16)) * 0x85ebca6bu;
    x = (x ^ (x >> 13)) * 0xc2b2ae35u;
    return x ^ (x >> 16);
}

static inline float tpdf_dither(uint32_t seed, int x, int y) {
    uint32_t h1 = splitmix32(seed ^ ((uint32_t)x * 374761393u) ^ ((uint32_t)y * 668265263u));
    uint32_t h2 = splitmix32(h1 ^ 0x27d4eb2du);
    float u1 = (float)(h1 & 0xFFFFu) * (1.0f / 65536.0f);
    float u2 = (float)(h2 & 0xFFFFu) * (1.0f / 65536.0f);
    // Triangular distribution in [-0.45, +0.45] LSB
    return (u1 - u2) * 0.45f;
}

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
) {
    if (!src || !dst || !scratch || width <= 0 || height <= 0) return;

    // Bit-exact identity fast path
    if (fabs(dx) < 1e-6 && fabs(dy) < 1e-6 && fabs(scale - 1.0) < 1e-6) {
        memcpy(dst, src, (size_t)width * (size_t)height * sizeof(uint16_t));
        return;
    }

    int taps = (filterMode == AERO_FILTER_LANCZOS3) ? 6 : 4;
    float maxVal = (float)((1 << bitDepth) - 1);
    float neutralF = (float)neutralVal;

    TapEntry *xTable = (TapEntry *)malloc((size_t)width * sizeof(TapEntry));
    TapEntry *yTable = (TapEntry *)malloc((size_t)height * sizeof(TapEntry));
    if (!xTable || !yTable) {
        free(xTable);
        free(yTable);
        return;
    }

    int minY = 0, maxY = height - 1;
    build_tap_table(xTable, width, dx, scale, filterMode, NULL, NULL);
    build_tap_table(yTable, height, dy, scale, filterMode, &minY, &maxY);

    int clampedMinY = (minY < 0) ? 0 : minY;
    int clampedMaxY = (maxY >= height) ? (height - 1) : maxY;
    int activeRows = (clampedMaxY >= clampedMinY) ? (clampedMaxY - clampedMinY + 1) : 0;

    dispatch_queue_t q = dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0);

    // Pass 1: Horizontal resampling for all needed source rows
    if (activeRows > 0) {
        dispatch_apply((size_t)activeRows, q, ^(size_t idx) {
            int y = clampedMinY + (int)idx;
            const uint16_t *srcRow = src + (size_t)y * (size_t)width;
            float *tmpRow = scratch + (size_t)y * (size_t)width;

            for (int ox = 0; ox < width; ox++) {
                const TapEntry *t = &xTable[ox];
                int base = t->startIdx;
                float acc = 0.0f;

                if (base >= 0 && base + taps <= width) {
                    // Fast interior loop (no bounds checks)
                    if (taps == 4) {
                        acc = (float)srcRow[base]     * t->w[0]
                            + (float)srcRow[base + 1] * t->w[1]
                            + (float)srcRow[base + 2] * t->w[2]
                            + (float)srcRow[base + 3] * t->w[3];
                    } else {
                        acc = (float)srcRow[base]     * t->w[0]
                            + (float)srcRow[base + 1] * t->w[1]
                            + (float)srcRow[base + 2] * t->w[2]
                            + (float)srcRow[base + 3] * t->w[3]
                            + (float)srcRow[base + 4] * t->w[4]
                            + (float)srcRow[base + 5] * t->w[5];
                    }
                } else {
                    for (int k = 0; k < taps; k++) {
                        int sx = base + k;
                        float sVal;
                        if (sx < 0 || sx >= width) {
                            if (borderMode == AERO_BORDER_BLACK) {
                                sVal = neutralF;
                            } else {
                                int csx = (sx < 0) ? 0 : (width - 1);
                                sVal = (float)srcRow[csx];
                            }
                        } else {
                            sVal = (float)srcRow[sx];
                        }
                        acc += sVal * t->w[k];
                    }
                }
                tmpRow[ox] = acc;
            }
        });
    }

    // Pass 2: Vertical resampling into destination 10-bit/12-bit plane
    bool useDither = (ditherSeed != 0);
    dispatch_apply((size_t)height, q, ^(size_t idx) {
        int oy = (int)idx;
        const TapEntry *ty = &yTable[oy];
        int base = ty->startIdx;
        uint16_t *dstRow = dst + (size_t)oy * (size_t)width;

        const float *rowPtrs[MAX_TAPS];
        bool isBlack[MAX_TAPS];
        for (int k = 0; k < taps; k++) {
            int sy = base + k;
            if (sy < 0 || sy >= height) {
                if (borderMode == AERO_BORDER_BLACK) {
                    rowPtrs[k] = NULL;
                    isBlack[k] = true;
                } else {
                    int csy = (sy < 0) ? 0 : (height - 1);
                    rowPtrs[k] = scratch + (size_t)csy * (size_t)width;
                    isBlack[k] = false;
                }
            } else {
                rowPtrs[k] = scratch + (size_t)sy * (size_t)width;
                isBlack[k] = false;
            }
        }

        bool allValid = true;
        for (int k = 0; k < taps; k++) {
            if (isBlack[k]) { allValid = false; break; }
        }

        if (allValid && taps == 4) {
            const float *r0 = rowPtrs[0], *r1 = rowPtrs[1], *r2 = rowPtrs[2], *r3 = rowPtrs[3];
            float w0 = ty->w[0], w1 = ty->w[1], w2 = ty->w[2], w3 = ty->w[3];
            for (int ox = 0; ox < width; ox++) {
                float v = r0[ox] * w0 + r1[ox] * w1 + r2[ox] * w2 + r3[ox] * w3;
                if (useDither) v += tpdf_dither(ditherSeed, ox, oy);
                if (v < 0.0f) v = 0.0f;
                else if (v > maxVal) v = maxVal;
                dstRow[ox] = (uint16_t)(v + 0.5f);
            }
        } else if (allValid && taps == 6) {
            const float *r0 = rowPtrs[0], *r1 = rowPtrs[1], *r2 = rowPtrs[2];
            const float *r3 = rowPtrs[3], *r4 = rowPtrs[4], *r5 = rowPtrs[5];
            float w0 = ty->w[0], w1 = ty->w[1], w2 = ty->w[2];
            float w3 = ty->w[3], w4 = ty->w[4], w5 = ty->w[5];
            for (int ox = 0; ox < width; ox++) {
                float v = r0[ox] * w0 + r1[ox] * w1 + r2[ox] * w2
                        + r3[ox] * w3 + r4[ox] * w4 + r5[ox] * w5;
                if (useDither) v += tpdf_dither(ditherSeed, ox, oy);
                if (v < 0.0f) v = 0.0f;
                else if (v > maxVal) v = maxVal;
                dstRow[ox] = (uint16_t)(v + 0.5f);
            }
        } else {
            for (int ox = 0; ox < width; ox++) {
                float v = 0.0f;
                for (int k = 0; k < taps; k++) {
                    float sVal = isBlack[k] ? neutralF : rowPtrs[k][ox];
                    v += sVal * ty->w[k];
                }
                if (useDither) v += tpdf_dither(ditherSeed, ox, oy);
                if (v < 0.0f) v = 0.0f;
                else if (v > maxVal) v = maxVal;
                dstRow[ox] = (uint16_t)(v + 0.5f);
            }
        }
    });

    free(xTable);
    free(yTable);
}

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
) {
    if (!src || !dst || !scratch || width <= 0 || height <= 0) return;

    if (fabs(dx) < 1e-6 && fabs(dy) < 1e-6 && fabs(scale - 1.0) < 1e-6) {
        memcpy(dst, src, (size_t)width * (size_t)height);
        return;
    }

    int taps = (filterMode == AERO_FILTER_LANCZOS3) ? 6 : 4;
    float neutralF = (float)neutralVal;

    TapEntry *xTable = (TapEntry *)malloc((size_t)width * sizeof(TapEntry));
    TapEntry *yTable = (TapEntry *)malloc((size_t)height * sizeof(TapEntry));
    if (!xTable || !yTable) {
        free(xTable);
        free(yTable);
        return;
    }

    int minY = 0, maxY = height - 1;
    build_tap_table(xTable, width, dx, scale, filterMode, NULL, NULL);
    build_tap_table(yTable, height, dy, scale, filterMode, &minY, &maxY);

    int clampedMinY = (minY < 0) ? 0 : minY;
    int clampedMaxY = (maxY >= height) ? (height - 1) : maxY;
    int activeRows = (clampedMaxY >= clampedMinY) ? (clampedMaxY - clampedMinY + 1) : 0;

    dispatch_queue_t q = dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0);

    if (activeRows > 0) {
        dispatch_apply((size_t)activeRows, q, ^(size_t idx) {
            int y = clampedMinY + (int)idx;
            const uint8_t *srcRow = src + (size_t)y * (size_t)width;
            float *tmpRow = scratch + (size_t)y * (size_t)width;
            for (int ox = 0; ox < width; ox++) {
                const TapEntry *t = &xTable[ox];
                int base = t->startIdx;
                float acc = 0.0f;
                for (int k = 0; k < taps; k++) {
                    int sx = base + k;
                    float sVal;
                    if (sx < 0 || sx >= width) {
                        sVal = (borderMode == AERO_BORDER_BLACK) ? neutralF : (float)srcRow[sx < 0 ? 0 : (width - 1)];
                    } else {
                        sVal = (float)srcRow[sx];
                    }
                    acc += sVal * t->w[k];
                }
                tmpRow[ox] = acc;
            }
        });
    }

    dispatch_apply((size_t)height, q, ^(size_t idx) {
        int oy = (int)idx;
        const TapEntry *ty = &yTable[oy];
        int base = ty->startIdx;
        uint8_t *dstRow = dst + (size_t)oy * (size_t)width;
        for (int ox = 0; ox < width; ox++) {
            float v = 0.0f;
            for (int k = 0; k < taps; k++) {
                int sy = base + k;
                float sVal;
                if (sy < 0 || sy >= height) {
                    if (borderMode == AERO_BORDER_BLACK) {
                        sVal = neutralF;
                    } else {
                        int csy = (sy < 0) ? 0 : (height - 1);
                        sVal = scratch[(size_t)csy * (size_t)width + ox];
                    }
                } else {
                    sVal = scratch[(size_t)sy * (size_t)width + ox];
                }
                v += sVal * ty->w[k];
            }
            if (v < 0.0f) v = 0.0f;
            else if (v > 255.0f) v = 255.0f;
            dstRow[ox] = (uint8_t)(v + 0.5f);
        }
    });

    free(xTable);
    free(yTable);
}

// ============================================================================
// 2. Sky-Adaptive Foreground Silhouette Tracker (Roll & Formation Resistant)
// ============================================================================

AeroSilhouetteResult aero_sky_silhouette_track(
    const uint8_t *rgba,
    int roiW,
    int roiH,
    double predX,
    double predY,
    double prevArea,
    const uint8_t *exclusionMask,
    uint8_t *maskOut
) {
    AeroSilhouetteResult res;
    memset(&res, 0, sizeof(res));
    if (!rgba || roiW < 16 || roiH < 16) return res;

    int total = roiW * roiH;
    if (maskOut) memset(maskOut, 0, (size_t)total);

    // Step 1: Robustly estimate local sky/cloud background statistics from ROI border ring
    int border = roiW / 12;
    if (border < 3) border = 3;
    if (border > 10) border = 10;

    double sumR = 0, sumG = 0, sumB = 0;
    int bCount = 0;
    for (int y = 0; y < roiH; y++) {
        for (int x = 0; x < roiW; x++) {
            if (x >= border && x < roiW - border && y >= border && y < roiH - border) continue;
            int idx = y * roiW + x;
            if (exclusionMask && exclusionMask[idx] != 0) continue;
            const uint8_t *p = rgba + idx * 4;
            sumR += p[0]; sumG += p[1]; sumB += p[2];
            bCount++;
        }
    }
    if (bCount < 16) return res;
    double meanR = sumR / bCount, meanG = sumG / bCount, meanB = sumB / bCount;

    // Pass 2: Trimmed mean + variance to reject a wingman intersecting the ROI border
    double varSum = 0;
    for (int y = 0; y < roiH; y++) {
        for (int x = 0; x < roiW; x++) {
            if (x >= border && x < roiW - border && y >= border && y < roiH - border) continue;
            int idx = y * roiW + x;
            if (exclusionMask && exclusionMask[idx] != 0) continue;
            const uint8_t *p = rgba + idx * 4;
            double d = (p[0] - meanR) * (p[0] - meanR) + (p[1] - meanG) * (p[1] - meanG) + (p[2] - meanB) * (p[2] - meanB);
            varSum += d;
        }
    }
    double stdDist = sqrt(varSum / bCount + 16.0);
    double rejectThresh = fmax(2.0 * stdDist, 18.0);

    double tSumR = 0, tSumG = 0, tSumB = 0;
    double tSqR = 0, tSqG = 0, tSqB = 0;
    int tCount = 0;
    for (int y = 0; y < roiH; y++) {
        for (int x = 0; x < roiW; x++) {
            if (x >= border && x < roiW - border && y >= border && y < roiH - border) continue;
            int idx = y * roiW + x;
            if (exclusionMask && exclusionMask[idx] != 0) continue;
            const uint8_t *p = rgba + idx * 4;
            double dist = sqrt((p[0] - meanR)*(p[0] - meanR) + (p[1] - meanG)*(p[1] - meanG) + (p[2] - meanB)*(p[2] - meanB));
            if (dist <= rejectThresh) {
                tSumR += p[0]; tSumG += p[1]; tSumB += p[2];
                tSqR += (double)p[0]*p[0]; tSqG += (double)p[1]*p[1]; tSqB += (double)p[2]*p[2];
                tCount++;
            }
        }
    }
    if (tCount >= 16) {
        meanR = tSumR / tCount;
        meanG = tSumG / tCount;
        meanB = tSumB / tCount;
    } else {
        tCount = bCount;
        tSqR = meanR * meanR * bCount;
        tSqG = meanG * meanG * bCount;
        tSqB = meanB * meanB * bCount;
    }

    double stdR = sqrt(fmax(tSqR / tCount - meanR * meanR, 12.0));
    double stdG = sqrt(fmax(tSqG / tCount - meanG * meanG, 12.0));
    double stdB = sqrt(fmax(tSqB / tCount - meanB * meanB, 12.0));
    // Floor standard deviation so uniform blue sky doesn't explode sensor noise
    if (stdR < 5.0) stdR = 5.0;
    if (stdG < 5.0) stdG = 5.0;
    if (stdB < 5.0) stdB = 5.0;

    // Step 2: Compute Mahalanobis color distance map
    float *distMap = (float *)malloc((size_t)total * sizeof(float));
    uint8_t *fgMap = (uint8_t *)calloc((size_t)total, 1);
    int *queue = (int *)malloc((size_t)total * sizeof(int));
    if (!distMap || !fgMap || !queue) {
        free(distMap); free(fgMap); free(queue);
        return res;
    }

    // Find max foreground contrast near the predicted center to set an adaptive threshold
    int pxi = (int)llround(predX);
    int pyi = (int)llround(predY);
    if (pxi < 0) pxi = 0; if (pxi >= roiW) pxi = roiW - 1;
    if (pyi < 0) pyi = 0; if (pyi >= roiH) pyi = roiH - 1;

    int seedRadius = (int)fmax(12.0, fmin(roiW, roiH) * 0.22);
    float peakLocalDist = 0.0f;

    for (int y = 0; y < roiH; y++) {
        for (int x = 0; x < roiW; x++) {
            int idx = y * roiW + x;
            if (exclusionMask && exclusionMask[idx] != 0) {
                distMap[idx] = 0.0f;
                continue;
            }
            const uint8_t *p = rgba + idx * 4;
            double dr = ((double)p[0] - meanR) / stdR;
            double dg = ((double)p[1] - meanG) / stdG;
            double db = ((double)p[2] - meanB) / stdB;
            float d = (float)sqrt((dr*dr + dg*dg + db*db) / 3.0);
            distMap[idx] = d;

            int dxp = x - pxi, dyp = y - pyi;
            if (dxp * dxp + dyp * dyp <= seedRadius * seedRadius) {
                if (d > peakLocalDist) peakLocalDist = d;
            }
        }
    }

    if (peakLocalDist < 2.2f) {
        // Insufficient contrast against local sky
        free(distMap); free(fgMap); free(queue);
        return res;
    }

    // Adaptive hysteresis threshold: strong core vs silhouette boundary
    float lowThresh = fmaxf(2.0f, fminf(peakLocalDist * 0.32f, 5.5f));
    float highThresh = fmaxf(2.6f, peakLocalDist * 0.48f);

    for (int i = 0; i < total; i++) {
        if (distMap[i] >= lowThresh) fgMap[i] = 1;
    }

    // Step 3: Find best seed pixel near (predX, predY) with strong contrast
    int bestSeed = -1;
    double bestSeedScore = -1e9;
    for (int y = pyi - seedRadius; y <= pyi + seedRadius; y++) {
        if (y < 1 || y >= roiH - 1) continue;
        for (int x = pxi - seedRadius; x <= pxi + seedRadius; x++) {
            if (x < 1 || x >= roiW - 1) continue;
            int idx = y * roiW + x;
            if (distMap[idx] < highThresh) continue;
            double r2 = (double)(x - pxi) * (x - pxi) + (double)(y - pyi) * (y - pyi);
            if (r2 > (double)seedRadius * seedRadius) continue;
            // Favor closest strong foreground pixel to predicted center (prevents jumping to wingman)
            double score = (double)distMap[idx] * 2.5 - sqrt(r2) * 0.45;
            if (score > bestSeedScore) {
                bestSeedScore = score;
                bestSeed = idx;
            }
        }
    }

    if (bestSeed < 0) {
        free(distMap); free(fgMap); free(queue);
        return res;
    }

    // Step 4: 8-connected BFS flood fill ONLY on the target aircraft's connected component
    int head = 0, tail = 0;
    queue[tail++] = bestSeed;
    fgMap[bestSeed] = 2; // visited

    double wSum = 0, wxSum = 0, wySum = 0, distSum = 0;
    int minX = roiW, minY = roiH, maxX = -1, maxY = -1;
    int count = 0;
    // Cap component size so clouds/horizon never flood the whole ROI
    int maxAllowed = (int)(total * 0.55);

    static const int dx8[8] = {-1, 0, 1, -1, 1, -1, 0, 1};
    static const int dy8[8] = {-1, -1, -1, 0, 0, 1, 1, 1};

    while (head < tail && count < maxAllowed) {
        int cur = queue[head++];
        int cx = cur % roiW;
        int cy = cur / roiW;
        float d = distMap[cur];

        // Cap weight so afterburner speculars don't skew centroid away from fuselage
        double w = fmin((double)d, 8.0);
        wSum += w;
        wxSum += w * (double)cx;
        wySum += w * (double)cy;
        distSum += (double)d;
        count++;

        if (cx < minX) minX = cx;
        if (cx > maxX) maxX = cx;
        if (cy < minY) minY = cy;
        if (cy > maxY) maxY = cy;

        if (maskOut) maskOut[cur] = 255;

        for (int k = 0; k < 8; k++) {
            int nx = cx + dx8[k];
            int ny = cy + dy8[k];
            if (nx < 0 || nx >= roiW || ny < 0 || ny >= roiH) continue;
            int nidx = ny * roiW + nx;
            if (fgMap[nidx] == 1) {
                fgMap[nidx] = 2;
                queue[tail++] = nidx;
            }
        }
    }

    free(distMap);
    free(fgMap);
    free(queue);

    if (count < 12 || count >= maxAllowed || wSum <= 0) {
        if (maskOut) memset(maskOut, 0, (size_t)total);
        return res;
    }

    res.found = true;
    res.centroidX = wxSum / wSum;
    res.centroidY = wySum / wSum;
    res.bboxMinX = (double)minX;
    res.bboxMinY = (double)minY;
    res.bboxMaxX = (double)maxX;
    res.bboxMaxY = (double)maxY;
    res.pixelCount = count;
    res.meanContrast = distSum / (double)count;

    // Confidence factors: contrast quality + area consistency (flags merging with crossing jet!)
    double contrastConf = fmin(1.0, (res.meanContrast - 1.5) / 5.0);
    if (contrastConf < 0.0) contrastConf = 0.0;

    double areaConf = 1.0;
    if (prevArea > 20.0) {
        double ratio = (double)count / prevArea;
        // prevArea passed by tracker is the max clean single-jet reference area.
        // Rolling shrinks area smoothly down to ~0.22x; touching/merging a wingman jumps >1.38x.
        if (ratio > 1.38 || ratio < 0.14) {
            areaConf = 0.12;
        } else if (ratio > 1.25) {
            areaConf = 0.55;
        }
    }

    // Check if touching ROI border excessively (likely cloud/horizon bleed)
    double touchesBorder = (minX == 0 || minY == 0 || maxX == roiW - 1 || maxY == roiH - 1) ? 0.72 : 1.0;

    res.confidence = contrastConf * areaConf * touchesBorder;
    return res;
}

// ============================================================================
// 3. Sub-Pixel Normalized Cross-Correlation (ZNCC) Core Matcher
// ============================================================================

static float compute_zncc_at(
    const float *searchImg,
    int searchW,
    const float *tmplZeroMean,
    float tmplNorm,
    int tmplW,
    int tmplH,
    int topLeftX,
    int topLeftY
) {
    int n = tmplW * tmplH;
    float sum = 0.0f;
    for (int y = 0; y < tmplH; y++) {
        const float *sRow = searchImg + (topLeftY + y) * searchW + topLeftX;
        for (int x = 0; x < tmplW; x++) {
            sum += sRow[x];
        }
    }
    float mean = sum / (float)n;

    float dot = 0.0f;
    float sVar = 0.0f;
    for (int y = 0; y < tmplH; y++) {
        const float *sRow = searchImg + (topLeftY + y) * searchW + topLeftX;
        const float *tRow = tmplZeroMean + y * tmplW;
        for (int x = 0; x < tmplW; x++) {
            float ds = sRow[x] - mean;
            dot += ds * tRow[x];
            sVar += ds * ds;
        }
    }
    float denom = sqrtf(sVar) * tmplNorm;
    if (denom < 1e-5f) return 0.0f;
    return dot / denom;
}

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
) {
    AeroNCCResult res;
    memset(&res, 0, sizeof(res));

    if (!searchImg || !tmplImg || tmplW < 8 || tmplH < 8 || searchW < tmplW + 4 || searchH < tmplH + 4) {
        return res;
    }

    int n = tmplW * tmplH;
    float *tmplZM = (float *)malloc((size_t)n * sizeof(float));
    if (!tmplZM) return res;

    float tSum = 0.0f;
    for (int i = 0; i < n; i++) tSum += tmplImg[i];
    float tMean = tSum / (float)n;
    float tVar = 0.0f;
    for (int i = 0; i < n; i++) {
        float d = tmplImg[i] - tMean;
        tmplZM[i] = d;
        tVar += d * d;
    }
    float tNorm = sqrtf(tVar);
    if (tNorm < 1e-4f) {
        free(tmplZM);
        return res;
    }

    int halfW = tmplW / 2;
    int halfH = tmplH / 2;
    int centerTopX = (int)llround(predX) - halfW;
    int centerTopY = (int)llround(predY) - halfH;

    int minX = centerTopX - maxRadius;
    int maxX = centerTopX + maxRadius;
    int minY = centerTopY - maxRadius;
    int maxY = centerTopY + maxRadius;

    if (minX < 1) minX = 1;
    if (minY < 1) minY = 1;
    if (maxX > searchW - tmplW - 2) maxX = searchW - tmplW - 2;
    if (maxY > searchH - tmplH - 2) maxY = searchH - tmplH - 2;

    if (minX > maxX || minY > maxY) {
        free(tmplZM);
        return res;
    }

    // Coarse search (step 2)
    int bestX = minX, bestY = minY;
    float bestScore = -2.0f;
    float secondBest = -2.0f;

    for (int y = minY; y <= maxY; y += 2) {
        for (int x = minX; x <= maxX; x += 2) {
            float sc = compute_zncc_at(searchImg, searchW, tmplZM, tNorm, tmplW, tmplH, x, y);
            if (sc > bestScore) {
                bestScore = sc;
                bestX = x;
                bestY = y;
            }
        }
    }

    // Fine 1-pixel search around coarse winner
    int fMinX = (bestX - 3 > minX) ? bestX - 3 : minX;
    int fMaxX = (bestX + 3 < maxX) ? bestX + 3 : maxX;
    int fMinY = (bestY - 3 > minY) ? bestY - 3 : minY;
    int fMaxY = (bestY + 3 < maxY) ? bestY + 3 : maxY;

    int fineX = bestX, fineY = bestY;
    float fineBest = -2.0f;
    for (int y = fMinY; y <= fMaxY; y++) {
        for (int x = fMinX; x <= fMaxX; x++) {
            float sc = compute_zncc_at(searchImg, searchW, tmplZM, tNorm, tmplW, tmplH, x, y);
            if (sc > fineBest) {
                fineBest = sc;
                fineX = x;
                fineY = y;
            }
        }
    }

    // Check secondary peak far from winner for sharpness / ambiguity estimate
    for (int y = minY; y <= maxY; y += 4) {
        for (int x = minX; x <= maxX; x += 4) {
            if (abs(x - fineX) <= 6 && abs(y - fineY) <= 6) continue;
            float sc = compute_zncc_at(searchImg, searchW, tmplZM, tNorm, tmplW, tmplH, x, y);
            if (sc > secondBest) secondBest = sc;
        }
    }

    // Sub-pixel 1D parabolic interpolation along X and Y around (fineX, fineY)
    double subX = (double)fineX;
    double subY = (double)fineY;

    if (fineX > 0 && fineX < searchW - tmplW - 1) {
        float sL = compute_zncc_at(searchImg, searchW, tmplZM, tNorm, tmplW, tmplH, fineX - 1, fineY);
        float sR = compute_zncc_at(searchImg, searchW, tmplZM, tNorm, tmplW, tmplH, fineX + 1, fineY);
        float denom = 2.0f * (sL - 2.0f * fineBest + sR);
        if (fabsf(denom) > 1e-6f) {
            double delta = (double)(sL - sR) / (double)denom;
            if (delta > -0.5 && delta < 0.5) subX += delta;
        }
    }

    if (fineY > 0 && fineY < searchH - tmplH - 1) {
        float sU = compute_zncc_at(searchImg, searchW, tmplZM, tNorm, tmplW, tmplH, fineX, fineY - 1);
        float sD = compute_zncc_at(searchImg, searchW, tmplZM, tNorm, tmplW, tmplH, fineX, fineY + 1);
        float denom = 2.0f * (sU - 2.0f * fineBest + sD);
        if (fabsf(denom) > 1e-6f) {
            double delta = (double)(sU - sD) / (double)denom;
            if (delta > -0.5 && delta < 0.5) subY += delta;
        }
    }

    free(tmplZM);

    res.valid = (fineBest > 0.25f);
    res.bestX = subX + (double)halfW;
    res.bestY = subY + (double)halfH;
    res.score = (double)fineBest;
    res.sharpness = (double)(fineBest - (secondBest > -1.0f ? secondBest : 0.0f));
    return res;
}

// ============================================================================
// 4. Preview-Only Log Display Monitoring Assist (NEVER used in Export!)
// ============================================================================

static inline uint8_t clamp_u8(float v) {
    if (v < 0.0f) return 0;
    if (v > 255.0f) return 255;
    return (uint8_t)(v + 0.5f);
}

void aero_apply_log_preview_rgba(
    uint8_t *rgba,
    int width,
    int height,
    int mode
) {
    if (!rgba || width <= 0 || height <= 0 || mode <= 0) return;

    // Build 256-entry tone curve LUT tuned for monitoring flat Log footage
    float lut[256];
    float satBoost = 1.0f;

    if (mode == 1) {
        // S-Log3 Monitoring Assist (lifted black ~0.093, middle gray ~0.41, soft highlight rolloff)
        satBoost = 1.42f;
        for (int i = 0; i < 256; i++) {
            float x = (float)i / 255.0f;
            float n = (x - 0.09f) / (0.86f - 0.09f);
            if (n < 0.0f) n = 0.0f;
            if (n > 1.0f) n = 1.0f;
            // Smooth filmic S-curve
            float s = n * n * (3.0f - 2.0f * n);
            float y = 0.28f * n + 0.72f * s;
            lut[i] = powf(fmaxf(0.0f, y), 0.92f) * 255.0f;
        }
    } else if (mode == 2) {
        // Nikon N-Log Monitoring Assist (black ~0.12, high latitude rolloff)
        satBoost = 1.38f;
        for (int i = 0; i < 256; i++) {
            float x = (float)i / 255.0f;
            float n = (x - 0.11f) / (0.88f - 0.11f);
            if (n < 0.0f) n = 0.0f;
            if (n > 1.0f) n = 1.0f;
            float s = n * n * (3.0f - 2.0f * n);
            float y = 0.30f * n + 0.70f * s;
            lut[i] = powf(fmaxf(0.0f, y), 0.90f) * 255.0f;
        }
    } else {
        // Generic Log / Apple Log / V-Log / C-Log Monitoring Contrast Boost
        satBoost = 1.35f;
        for (int i = 0; i < 256; i++) {
            float x = (float)i / 255.0f;
            float n = (x - 0.07f) / (0.90f - 0.07f);
            if (n < 0.0f) n = 0.0f;
            if (n > 1.0f) n = 1.0f;
            float s = n * n * (3.0f - 2.0f * n);
            lut[i] = (0.35f * n + 0.65f * s) * 255.0f;
        }
    }

    int total = width * height;
    for (int i = 0; i < total; i++) {
        uint8_t *p = rgba + i * 4;
        float r = lut[p[0]];
        float g = lut[p[1]];
        float b = lut[p[2]];
        float luma = 0.2126f * r + 0.7152f * g + 0.0722f * b;
        r = luma + (r - luma) * satBoost;
        g = luma + (g - luma) * satBoost;
        b = luma + (b - luma) * satBoost;
        p[0] = clamp_u8(r);
        p[1] = clamp_u8(g);
        p[2] = clamp_u8(b);
    }
}

// ============================================================================
// 5. Sub-Pixel Pyramid Weighted-ZNCC + Robust IRLS Gauss-Newton (Lucas-Kanade)
// ============================================================================

void aero_rgba_to_track_luma(
    const uint8_t *rgba,
    float *lumaOut,
    int width,
    int height
) {
    if (!rgba || !lumaOut || width <= 0 || height <= 0) return;
    int total = width * height;
    for (int i = 0; i < total; i++) {
        const uint8_t *p = rgba + (size_t)i * 4;
        lumaOut[i] = 0.299f * (float)p[0] + 0.587f * (float)p[1] + 0.114f * (float)p[2];
    }
}

static inline float sample_bilinear_f(const float *img, int w, int h, double x, double y) {
    if (x < 0.0) x = 0.0;
    else if (x > (double)(w - 1)) x = (double)(w - 1);
    if (y < 0.0) y = 0.0;
    else if (y > (double)(h - 1)) y = (double)(h - 1);

    int x0 = (int)floor(x);
    int y0 = (int)floor(y);
    int x1 = (x0 + 1 < w) ? (x0 + 1) : (w - 1);
    int y1 = (y0 + 1 < h) ? (y0 + 1) : (h - 1);
    float fx = (float)(x - (double)x0);
    float fy = (float)(y - (double)y0);

    const float *r0 = img + (size_t)y0 * (size_t)w;
    const float *r1 = img + (size_t)y1 * (size_t)w;
    float top = r0[x0] + (r0[x1] - r0[x0]) * fx;
    float bot = r1[x0] + (r1[x1] - r1[x0]) * fx;
    return top + (bot - top) * fy;
}

void aero_extract_subpixel_patch(
    const float *gray,
    int imgW,
    int imgH,
    double cx,
    double cy,
    int patchW,
    int patchH,
    float *patchOut
) {
    if (!gray || !patchOut || patchW <= 0 || patchH <= 0) return;
    double halfW = 0.5 * (double)(patchW - 1);
    double halfH = 0.5 * (double)(patchH - 1);
    for (int iy = 0; iy < patchH; iy++) {
        double sy = cy + ((double)iy - halfH);
        float *row = patchOut + iy * patchW;
        for (int ix = 0; ix < patchW; ix++) {
            double sx = cx + ((double)ix - halfW);
            row[ix] = sample_bilinear_f(gray, imgW, imgH, sx, sy);
        }
    }
}

/// Builds a smooth radial spatial weight window emphasizing the inner rigid aircraft core
/// and gently tapering corners so background clouds/sky cannot steer the translation lock.
static void build_spatial_weights(float *wOut, int pw, int ph) {
    float hx = 0.5f * (float)(pw - 1);
    float hy = 0.5f * (float)(ph - 1);
    float invHx = (hx > 1e-4f) ? (1.0f / hx) : 1.0f;
    float invHy = (hy > 1e-4f) ? (1.0f / hy) : 1.0f;
    for (int y = 0; y < ph; y++) {
        float ny = ((float)y - hy) * invHy;
        for (int x = 0; x < pw; x++) {
            float nx = ((float)x - hx) * invHx;
            float r2 = nx * nx + ny * ny;
            // Smooth Tukey/Gaussian-like window: 1.0 at fuselage center, ~0.22 at box corners
            wOut[y * pw + x] = expf(-0.75f * r2);
        }
    }
}

/// 2x box downsample for fast pyramid construction.
static void downsample2x_f(const float *src, int sw, int sh, float *dst, int dw, int dh) {
    for (int y = 0; y < dh; y++) {
        int sy0 = y * 2;
        int sy1 = (sy0 + 1 < sh) ? (sy0 + 1) : (sh - 1);
        const float *r0 = src + (size_t)sy0 * (size_t)sw;
        const float *r1 = src + (size_t)sy1 * (size_t)sw;
        float *outRow = dst + (size_t)y * (size_t)dw;
        for (int x = 0; x < dw; x++) {
            int sx0 = x * 2;
            int sx1 = (sx0 + 1 < sw) ? (sx0 + 1) : (sw - 1);
            outRow[x] = 0.25f * (r0[sx0] + r0[sx1] + r1[sx0] + r1[sx1]);
        }
    }
}

/// Weighted Zero-Mean Normalized Cross-Correlation between pre-zero-meaned template & ROI window.
static float weighted_zncc_at(
    const float *roi,
    int roiW,
    const float *tmplZM,
    const float *weights,
    float wSum,
    float tmplWNorm,
    int tw,
    int th,
    int ox,
    int oy
) {
    float meanSum = 0.0f;
    for (int y = 0; y < th; y++) {
        const float *sRow = roi + (size_t)(oy + y) * (size_t)roiW + ox;
        const float *wRow = weights + y * tw;
        for (int x = 0; x < tw; x++) {
            meanSum += wRow[x] * sRow[x];
        }
    }
    float sMean = meanSum / wSum;

    float dot = 0.0f;
    float sVar = 0.0f;
    for (int y = 0; y < th; y++) {
        const float *sRow = roi + (size_t)(oy + y) * (size_t)roiW + ox;
        const float *tRow = tmplZM + y * tw;
        const float *wRow = weights + y * tw;
        for (int x = 0; x < tw; x++) {
            float ds = sRow[x] - sMean;
            float w = wRow[x];
            dot += w * ds * tRow[x];
            sVar += w * ds * ds;
        }
    }
    float denom = sqrtf(sVar) * tmplWNorm;
    if (denom < 1e-4f) return 0.0f;
    return dot / denom;
}

/// Runs Robust IRLS Huber Inverse-Compositional Gauss-Newton pure 2-DOF translation alignment
/// of template `tmpl` (size pw x ph) onto `targetImg` starting at (*ioX, *ioY).
/// Returns final weighted ZNCC score and writes inlierRatio.
static double run_irls_lk_refinement(
    const float *tmpl,
    const float *spatialW,
    int pw,
    int ph,
    const float *targetImg,
    int imgW,
    int imgH,
    const uint8_t *exclMask,
    double *ioX,
    double *ioY,
    int maxIters,
    double *outInlierRatio
) {
    int n = pw * ph;
    float *gx = (float *)malloc((size_t)n * sizeof(float));
    float *gy = (float *)malloc((size_t)n * sizeof(float));
    float *tZM = (float *)malloc((size_t)n * sizeof(float));
    float *currPatch = (float *)malloc((size_t)n * sizeof(float));
    float *residuals = (float *)malloc((size_t)n * sizeof(float));
    if (!gx || !gy || !tZM || !currPatch || !residuals) {
        free(gx); free(gy); free(tZM); free(currPatch); free(residuals);
        if (outInlierRatio) *outInlierRatio = 0.0;
        return 0.0;
    }

    // Weighted template mean & gradients
    float wSum = 0.0f, tMeanAcc = 0.0f;
    for (int i = 0; i < n; i++) {
        wSum += spatialW[i];
        tMeanAcc += spatialW[i] * tmpl[i];
    }
    float tMean = tMeanAcc / fmaxf(wSum, 1e-5f);
    float tVar = 0.0f;
    for (int i = 0; i < n; i++) {
        float d = tmpl[i] - tMean;
        tZM[i] = d;
        tVar += spatialW[i] * d * d;
    }
    float tNorm = sqrtf(tVar);

    // Central difference template gradients (zero at 1px border)
    for (int y = 0; y < ph; y++) {
        int ym = (y > 0) ? (y - 1) : 0;
        int yp = (y + 1 < ph) ? (y + 1) : (ph - 1);
        for (int x = 0; x < pw; x++) {
            int xm = (x > 0) ? (x - 1) : 0;
            int xp = (x + 1 < pw) ? (x + 1) : (pw - 1);
            int idx = y * pw + x;
            gx[idx] = 0.5f * (tmpl[y * pw + xp] - tmpl[y * pw + xm]);
            gy[idx] = 0.5f * (tmpl[yp * pw + x] - tmpl[ym * pw + x]);
        }
    }

    double cx = *ioX;
    double cy = *ioY;
    double halfW = 0.5 * (double)(pw - 1);
    double halfH = 0.5 * (double)(ph - 1);

    float lastDelta = 6.0f;

    for (int iter = 0; iter < maxIters; iter++) {
        // Bilinear sample targetImg around (cx, cy)
        float cMeanAcc = 0.0f, effWSum = 0.0f;
        for (int y = 0; y < ph; y++) {
            double sy = cy + ((double)y - halfH);
            int syi = (int)llround(sy);
            for (int x = 0; x < pw; x++) {
                double sx = cx + ((double)x - halfW);
                int idx = y * pw + x;
                float val = sample_bilinear_f(targetImg, imgW, imgH, sx, sy);
                currPatch[idx] = val;
                float w = spatialW[idx];
                if (exclMask && syi >= 0 && syi < imgH) {
                    int sxi = (int)llround(sx);
                    if (sxi >= 0 && sxi < imgW && exclMask[syi * imgW + sxi] != 0) {
                        w = 0.0f;
                    }
                }
                cMeanAcc += w * val;
                effWSum += w;
            }
        }
        if (effWSum < 1e-4f) break;
        float cMean = cMeanAcc / effWSum;

        // Compute residuals and robust scale (mean absolute deviation)
        float absSum = 0.0f;
        for (int i = 0; i < n; i++) {
            float r = (currPatch[i] - cMean) - tZM[i];
            residuals[i] = r;
            absSum += spatialW[i] * fabsf(r);
        }
        float mad = absSum / fmaxf(wSum, 1e-5f);
        // Huber threshold: gently rejects heat haze, vapor, & passing cloud edges
        float delta = fmaxf(3.0f, 1.65f * mad);
        lastDelta = delta;

        // Assemble 2x2 Gauss-Newton Hessian H and RHS b
        double h00 = 1e-3, h01 = 0.0, h11 = 1e-3;
        double b0 = 0.0, b1 = 0.0;

        for (int y = 1; y < ph - 1; y++) {
            double sy = cy + ((double)y - halfH);
            int syi = (int)llround(sy);
            for (int x = 1; x < pw - 1; x++) {
                int idx = y * pw + x;
                float w = spatialW[idx];
                if (exclMask && syi >= 0 && syi < imgH) {
                    int sxi = (int)llround(cx + ((double)x - halfW));
                    if (sxi >= 0 && sxi < imgW && exclMask[syi * imgW + sxi] != 0) continue;
                }
                float r = residuals[idx];
                float ar = fabsf(r);
                float huberW = (ar <= delta) ? 1.0f : (delta / ar);
                double wt = (double)(w * huberW);
                double ix = (double)gx[idx];
                double iy = (double)gy[idx];
                h00 += wt * ix * ix;
                h01 += wt * ix * iy;
                h11 += wt * iy * iy;
                // Note: I(x + d) - T(x) ~ grad(T) * d + (I(x) - T(x)) = 0 => H * d = -grad(T) * r
                b0 -= wt * ix * (double)r;
                b1 -= wt * iy * (double)r;
            }
        }

        double det = h00 * h11 - h01 * h01;
        if (fabs(det) < 1e-7) break;

        double stepX = (h11 * b0 - h01 * b1) / det;
        double stepY = (-h01 * b0 + h00 * b1) / det;

        // Clamp step per iteration to maintain stability
        if (stepX > 2.5) stepX = 2.5; else if (stepX < -2.5) stepX = -2.5;
        if (stepY > 2.5) stepY = 2.5; else if (stepY < -2.5) stepY = -2.5;

        cx += stepX;
        cy += stepY;

        if (cx < 2.0) cx = 2.0; else if (cx > (double)(imgW - 3)) cx = (double)(imgW - 3);
        if (cy < 2.0) cy = 2.0; else if (cy > (double)(imgH - 3)) cy = (double)(imgH - 3);

        if (stepX * stepX + stepY * stepY < 2.5e-5) {
            break; // Converged to < 0.005 px!
        }
    }

    // Final exact Weighted-ZNCC and inlier ratio at converged (cx, cy)
    float cMeanAcc = 0.0f;
    for (int y = 0; y < ph; y++) {
        double sy = cy + ((double)y - halfH);
        for (int x = 0; x < pw; x++) {
            double sx = cx + ((double)x - halfW);
            int idx = y * pw + x;
            float val = sample_bilinear_f(targetImg, imgW, imgH, sx, sy);
            currPatch[idx] = val;
            cMeanAcc += spatialW[idx] * val;
        }
    }
    float cMean = cMeanAcc / fmaxf(wSum, 1e-5f);
    float dot = 0.0f, cVar = 0.0f;
    int inliers = 0;
    float inlierThresh = fmaxf(6.0f, 2.4f * lastDelta);
    for (int i = 0; i < n; i++) {
        float dc = currPatch[i] - cMean;
        float w = spatialW[i];
        dot += w * dc * tZM[i];
        cVar += w * dc * dc;
        if (fabsf(dc - tZM[i]) <= inlierThresh) inliers++;
    }
    float denom = sqrtf(cVar) * tNorm;
    double zncc = (denom > 1e-4f) ? (double)(dot / denom) : 0.0;

    *ioX = cx;
    *ioY = cy;
    if (outInlierRatio) *outInlierRatio = (double)inliers / (double)n;

    free(gx); free(gy); free(tZM); free(currPatch); free(residuals);
    return zncc;
}

/// 3-level coarse-to-fine Weighted-ZNCC global search for a given template patch inside currGray.
static void pyramid_coarse_search(
    const float *tmplL0,
    const float *wL0,
    int pw,
    int ph,
    const float *currGray,
    int imgW,
    int imgH,
    double initX,
    double initY,
    int maxRadius,
    double *outBestX,
    double *outBestY,
    double *outCoarseScore
) {
    // Extract local search ROI around (initX, initY) from currGray
    int halfW = pw / 2;
    int halfH = ph / 2;
    int padX = maxRadius + halfW + 4;
    int padY = maxRadius + halfH + 4;

    int rx0 = (int)llround(initX) - padX;
    int ry0 = (int)llround(initY) - padY;
    int rx1 = (int)llround(initX) + padX;
    int ry1 = (int)llround(initY) + padY;
    if (rx0 < 0) rx0 = 0;
    if (ry0 < 0) ry0 = 0;
    if (rx1 > imgW - 1) rx1 = imgW - 1;
    if (ry1 > imgH - 1) ry1 = imgH - 1;

    int roiW = rx1 - rx0 + 1;
    int roiH = ry1 - ry0 + 1;
    if (roiW < pw + 2 || roiH < ph + 2) {
        *outBestX = initX;
        *outBestY = initY;
        *outCoarseScore = 0.0;
        return;
    }

    float *roiL0 = (float *)malloc((size_t)roiW * (size_t)roiH * sizeof(float));
    if (!roiL0) {
        *outBestX = initX; *outBestY = initY; *outCoarseScore = 0.0;
        return;
    }
    for (int y = 0; y < roiH; y++) {
        memcpy(roiL0 + (size_t)y * (size_t)roiW, currGray + (size_t)(ry0 + y) * (size_t)imgW + rx0, (size_t)roiW * sizeof(float));
    }

    // Build Level 1 (1/2) & Level 2 (1/4) pyramids when patch is big enough (>= 24px)
    int bestOxL0 = (int)llround(initX) - rx0 - halfW;
    int bestOyL0 = (int)llround(initY) - ry0 - halfH;
    int maxOxL0 = roiW - pw;
    int maxOyL0 = roiH - ph;
    if (bestOxL0 < 0) bestOxL0 = 0; if (bestOxL0 > maxOxL0) bestOxL0 = maxOxL0;
    if (bestOyL0 < 0) bestOyL0 = 0; if (bestOyL0 > maxOyL0) bestOyL0 = maxOyL0;

    float bestScore = -2.0f;

    if (pw >= 24 && ph >= 24 && roiW >= pw + 12 && roiH >= ph + 12) {
        int pw1 = pw / 2, ph1 = ph / 2;
        int rw1 = roiW / 2, rh1 = roiH / 2;
        int pw2 = pw1 / 2, ph2 = ph1 / 2;
        int rw2 = rw1 / 2, rh2 = rh1 / 2;

        float *t1 = (float *)malloc((size_t)(pw1 * ph1) * sizeof(float));
        float *w1 = (float *)malloc((size_t)(pw1 * ph1) * sizeof(float));
        float *r1 = (float *)malloc((size_t)(rw1 * rh1) * sizeof(float));
        downsample2x_f(tmplL0, pw, ph, t1, pw1, ph1);
        downsample2x_f(wL0, pw, ph, w1, pw1, ph1);
        downsample2x_f(roiL0, roiW, roiH, r1, rw1, rh1);

        int estOx1 = bestOxL0 / 2;
        int estOy1 = bestOyL0 / 2;

        // Level 2 search (1/4 scale — covers full +-maxRadius super fast!)
        if (pw2 >= 6 && ph2 >= 6 && rw2 > pw2 + 2 && rh2 > ph2 + 2) {
            float *t2 = (float *)malloc((size_t)(pw2 * ph2) * sizeof(float));
            float *w2 = (float *)malloc((size_t)(pw2 * ph2) * sizeof(float));
            float *r2 = (float *)malloc((size_t)(rw2 * rh2) * sizeof(float));
            downsample2x_f(t1, pw1, ph1, t2, pw2, ph2);
            downsample2x_f(w1, pw1, ph1, w2, pw2, ph2);
            downsample2x_f(r1, rw1, rh1, r2, rw2, rh2);

            int n2 = pw2 * ph2;
            float wSum2 = 0, tMean2 = 0, tVar2 = 0;
            for (int i = 0; i < n2; i++) { wSum2 += w2[i]; tMean2 += w2[i] * t2[i]; }
            tMean2 /= fmaxf(wSum2, 1e-5f);
            for (int i = 0; i < n2; i++) { t2[i] -= tMean2; tVar2 += w2[i] * t2[i] * t2[i]; }
            float tNorm2 = sqrtf(tVar2);

            int b2x = estOx1 / 2, b2y = estOy1 / 2;
            float b2s = -2.0f;
            int limX2 = rw2 - pw2;
            int limY2 = rh2 - ph2;
            for (int oy = 0; oy <= limY2; oy++) {
                for (int ox = 0; ox <= limX2; ox++) {
                    float sc = weighted_zncc_at(r2, rw2, t2, w2, wSum2, tNorm2, pw2, ph2, ox, oy);
                    if (sc > b2s) { b2s = sc; b2x = ox; b2y = oy; }
                }
            }
            estOx1 = b2x * 2;
            estOy1 = b2y * 2;
            free(t2); free(w2); free(r2);
        }

        // Level 1 refinement (+-4 px at 1/2 scale)
        int n1 = pw1 * ph1;
        float wSum1 = 0, tMean1 = 0, tVar1 = 0;
        for (int i = 0; i < n1; i++) { wSum1 += w1[i]; tMean1 += w1[i] * t1[i]; }
        tMean1 /= fmaxf(wSum1, 1e-5f);
        for (int i = 0; i < n1; i++) { t1[i] -= tMean1; tVar1 += w1[i] * t1[i] * t1[i]; }
        float tNorm1 = sqrtf(tVar1);

        int rad1 = (pw2 >= 6 && ph2 >= 6) ? 4 : (maxRadius / 2 + 2);
        int x1Min = estOx1 - rad1; if (x1Min < 0) x1Min = 0;
        int x1Max = estOx1 + rad1; if (x1Max > rw1 - pw1) x1Max = rw1 - pw1;
        int y1Min = estOy1 - rad1; if (y1Min < 0) y1Min = 0;
        int y1Max = estOy1 + rad1; if (y1Max > rh1 - ph1) y1Max = rh1 - ph1;

        int b1x = x1Min, b1y = y1Min;
        float b1s = -2.0f;
        for (int oy = y1Min; oy <= y1Max; oy++) {
            for (int ox = x1Min; ox <= x1Max; ox++) {
                float sc = weighted_zncc_at(r1, rw1, t1, w1, wSum1, tNorm1, pw1, ph1, ox, oy);
                if (sc > b1s) { b1s = sc; b1x = ox; b1y = oy; }
            }
        }
        bestOxL0 = b1x * 2;
        bestOyL0 = b1y * 2;
        free(t1); free(w1); free(r1);
    }

    // Level 0 integer peak refinement (+-3 px around pyramid estimate)
    int n0 = pw * ph;
    float *t0ZM = (float *)malloc((size_t)n0 * sizeof(float));
    float wSum0 = 0, tMean0 = 0, tVar0 = 0;
    for (int i = 0; i < n0; i++) { wSum0 += wL0[i]; tMean0 += wL0[i] * tmplL0[i]; }
    tMean0 /= fmaxf(wSum0, 1e-5f);
    for (int i = 0; i < n0; i++) { float d = tmplL0[i] - tMean0; t0ZM[i] = d; tVar0 += wL0[i] * d * d; }
    float tNorm0 = sqrtf(tVar0);

    int rad0 = (pw >= 24 && ph >= 24) ? 3 : maxRadius;
    int x0Min = bestOxL0 - rad0; if (x0Min < 0) x0Min = 0;
    int x0Max = bestOxL0 + rad0; if (x0Max > maxOxL0) x0Max = maxOxL0;
    int y0Min = bestOyL0 - rad0; if (y0Min < 0) y0Min = 0;
    int y0Max = bestOyL0 + rad0; if (y0Max > maxOyL0) y0Max = maxOyL0;

    int winX = bestOxL0, winY = bestOyL0;
    bestScore = -2.0f;
    for (int oy = y0Min; oy <= y0Max; oy++) {
        for (int ox = x0Min; ox <= x0Max; ox++) {
            float sc = weighted_zncc_at(roiL0, roiW, t0ZM, wL0, wSum0, tNorm0, pw, ph, ox, oy);
            if (sc > bestScore) { bestScore = sc; winX = ox; winY = oy; }
        }
    }

    *outBestX = (double)(rx0 + winX) + 0.5 * (double)(pw - 1);
    *outBestY = (double)(ry0 + winY) + 0.5 * (double)(ph - 1);
    *outCoarseScore = (double)bestScore;

    free(t0ZM);
    free(roiL0);
}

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
    const uint8_t *exclusionMaskFull
) {
    AeroLKTrackResult res;
    memset(&res, 0, sizeof(res));
    if (!prevGray || !currGray || imgW < 32 || imgH < 32) return res;

    int pw = (patchW < 16) ? 16 : ((patchW > 96) ? 96 : patchW);
    int ph = (patchH < 16) ? 16 : ((patchH > 96) ? 96 : patchH);
    int rad = (maxSearchRadius < 12) ? 12 : ((maxSearchRadius > 120) ? 120 : maxSearchRadius);

    int n = pw * ph;
    float *tmpl = (float *)malloc((size_t)n * sizeof(float));
    float *wSp = (float *)malloc((size_t)n * sizeof(float));
    float *currT = (float *)malloc((size_t)n * sizeof(float));
    if (!tmpl || !wSp || !currT) {
        free(tmpl); free(wSp); free(currT);
        return res;
    }

    // 1. Exact sub-pixel template extraction at floating-point (prevX, prevY) — ZERO rounding jitter!
    aero_extract_subpixel_patch(prevGray, imgW, imgH, prevX, prevY, pw, ph, tmpl);
    build_spatial_weights(wSp, pw, ph);

    // 2. Coarse-to-fine 3-level Weighted-ZNCC global search around (initX, initY)
    double curX = initX, curY = initY, coarseScore = 0.0;
    pyramid_coarse_search(tmpl, wSp, pw, ph, currGray, imgW, imgH, initX, initY, rad, &curX, &curY, &coarseScore);

    // 3. Robust IRLS Huber Inverse-Compositional Gauss-Newton refinement (0.02px precision!)
    double inlierRatio = 0.0;
    double zncc = run_irls_lk_refinement(tmpl, wSp, pw, ph, currGray, imgW, imgH, exclusionMaskFull, &curX, &curY, 12, &inlierRatio);

    // 4. Forward-Backward Consistency Check (curr -> prev) to reliably flag occlusions!
    aero_extract_subpixel_patch(currGray, imgW, imgH, curX, curY, pw, ph, currT);
    double backX = prevX, backY = prevY;
    double backInlier = 0.0;
    run_irls_lk_refinement(currT, wSp, pw, ph, prevGray, imgW, imgH, NULL, &backX, &backY, 8, &backInlier);
    double fbErr = hypot(backX - prevX, backY - prevY);

    res.valid = (zncc >= 0.42 && fbErr <= 4.5);
    res.newX = curX;
    res.newY = curY;
    res.znccScore = zncc;
    res.fbError = fbErr;
    res.inlierRatio = inlierRatio;

    free(tmpl);
    free(wSp);
    free(currT);
    return res;
}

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
) {
    AeroLKTrackResult res;
    memset(&res, 0, sizeof(res));
    if (!refPatch || !currGray || patchW < 12 || patchH < 12) return res;

    int n = patchW * patchH;
    float *wSp = (float *)malloc((size_t)n * sizeof(float));
    if (!wSp) return res;
    build_spatial_weights(wSp, patchW, patchH);

    double curX = predX, curY = predY, coarseScore = 0.0;
    pyramid_coarse_search(refPatch, wSp, patchW, patchH, currGray, imgW, imgH, predX, predY, maxSearchRadius, &curX, &curY, &coarseScore);

    double inlierRatio = 0.0;
    double zncc = run_irls_lk_refinement(refPatch, wSp, patchW, patchH, currGray, imgW, imgH, NULL, &curX, &curY, 10, &inlierRatio);

    res.valid = (zncc >= 0.55);
    res.newX = curX;
    res.newY = curY;
    res.znccScore = zncc;
    res.fbError = 0.0;
    res.inlierRatio = inlierRatio;

    free(wSp);
    return res;
}

// ============================================================================
// 6. Fast Instance Mask Stats Extractor
// ============================================================================

AeroMaskStats aero_mask_stats(
    const uint8_t *mask,
    int width,
    int height,
    int bytesPerRow,
    uint8_t targetLabel
) {
    AeroMaskStats st;
    memset(&st, 0, sizeof(st));
    if (!mask || width <= 0 || height <= 0) return st;

    double sx = 0, sy = 0;
    int count = 0;
    int minX = width, minY = height, maxX = -1, maxY = -1;

    for (int y = 0; y < height; y++) {
        const uint8_t *row = mask + (size_t)y * (size_t)bytesPerRow;
        for (int x = 0; x < width; x++) {
            uint8_t v = row[x];
            bool hit = (targetLabel == 0) ? (v != 0) : (v == targetLabel);
            if (hit) {
                sx += (double)x;
                sy += (double)y;
                count++;
                if (x < minX) minX = x;
                if (x > maxX) maxX = x;
                if (y < minY) minY = y;
                if (y > maxY) maxY = y;
            }
        }
    }

    if (count > 0) {
        st.found = true;
        st.centroidX = sx / (double)count;
        st.centroidY = sy / (double)count;
        st.minX = (double)minX;
        st.minY = (double)minY;
        st.maxX = (double)maxX;
        st.maxY = (double)maxY;
        st.pixelCount = count;
    }
    return st;
}
