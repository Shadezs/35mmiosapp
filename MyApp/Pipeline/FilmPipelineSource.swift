import Foundation

/// Metal Shading Language source compiled at runtime via `MTLDevice.makeLibrary(source:options:)`.
/// Using runtime compilation guarantees the real Metal compute pipeline builds and executes
/// cleanly even on machines without the optional offline MetalToolchain Xcode component.
nonisolated enum FilmPipelineShaderSource {
    static let metalSource = """
    #include <metal_stdlib>
    using namespace metal;

    struct FilmCurveGPU {
        float dMin;
        float dMax;
        float gamma;
        float toe;
        float shoulder;
        float exposureOffset;
        float pad0;
        float pad1;
    };

    struct FilmUniforms {
        float4 spectralRow0;
        float4 spectralRow1;
        float4 spectralRow2;

        float4 crosstalkRow0;
        float4 crosstalkRow1;
        float4 crosstalkRow2;

        float4 scannerRow0;
        float4 scannerRow1;
        float4 scannerRow2;

        FilmCurveGPU redCurve;
        FilmCurveGPU greenCurve;
        FilmCurveGPU blueCurve;

        float4 orangeMask;        // xyz
        float4 halationTint;      // xyz, w = strength
        float4 halationParams;    // x = threshold, y = radius, z = enabled, w = unused
        float4 reciprocityShift;  // xyz = color shift, w = exposure stop loss
        float4 grainParams;       // x = baseAmount, y = size, z = colorVar, w = densityPeak
        float4 grainExtra;        // x = densityWidth, y = iso, z = frameSeed, w = isMono

        float4 lensDistort;       // x = k1, y = k2, z = cornerSoftness, w = chromaticAberration
        float4 lensVignette;      // x = strength, y = power, z = aperture, w = maxAperture
        float4 lensFlare;         // xyz = tint, w = intensity
        float4 lensBloom;         // x = strength, y = threshold, z = ghostCount, w = coatingWarmth

        float4 apertureParams;    // x = focalLengthMM, y = focusDistanceM, z = bladeCount, w = starburstStrength
        float4 shutterParams;     // x = exposureGain, y = pushPullStops, z = isSlide, w = scannerContrast
        float4 motionAndScan;     // xy = motionVector, z = scannerWarmth, w = unused

        float4 flags0;            // x = lensDistort, y = cornerSoft, z = vignette, w = ca
        float4 flags1;            // x = flareBloom, y = dof, z = starburst, w = motionBlur
        float4 flags2;            // x = filmExposure, y = halation, z = filmResponse, w = reciprocity
        float4 flags3;            // x = crosstalk, y = grain, z = devAndScan, w = isRawLinearOnly
    };

    static inline float3 mulMat3(float4 r0, float4 r1, float4 r2, float3 v) {
        return float3(dot(r0.xyz, v), dot(r1.xyz, v), dot(r2.xyz, v));
    }

    static inline float linearToSRGBChannel(float c) {
        float x = clamp(c, 0.0f, 1.0f);
        return (x <= 0.0031308f) ? (x * 12.92f) : (1.055f * pow(x, 1.0f / 2.4f) - 0.055f);
    }

    static inline float3 linearToSRGB(float3 rgb) {
        return float3(
            linearToSRGBChannel(rgb.r),
            linearToSRGBChannel(rgb.g),
            linearToSRGBChannel(rgb.b)
        );
    }

    static inline float evaluateHD(float linearE, FilmCurveGPU c, float pushPullStops) {
        float safeE = max(1e-5f, linearE);
        float logH = log10(safeE / 0.18f) + c.exposureOffset * 0.30103f + pushPullStops * 0.30103f;
        float effectiveGamma = max(0.25f, c.gamma * (1.0f + pushPullStops * 0.09f));
        float span = max(0.1f, c.dMax - c.dMin);
        float scaled = (logH * effectiveGamma * 2.15f) / span;
        float toeShape = max(0.12f, c.toe);
        float shoulderShape = max(0.12f, c.shoulder);
        float asym = (scaled < 0.0f) ? (scaled / (0.65f + toeShape)) : (scaled / (0.65f + shoulderShape));
        float t = 1.0f / (1.0f + exp(-(asym - 0.15f) * 2.2f));
        return c.dMin + span * t;
    }

    static inline float scanDensity(float d, FilmCurveGPU c, bool isSlide, float orangeMask, float contrast) {
        float span = max(0.1f, c.dMax - c.dMin);
        float normD;
        if (isSlide) {
            normD = 1.0f - clamp((d - c.dMin) / span, 0.0f, 1.0f);
        } else {
            float cleanD = d - c.dMin - orangeMask * 0.25f;
            normD = clamp(cleanD / span, 0.0f, 1.0f);
        }
        float contrasted = clamp(0.45f + (normD - 0.45f) * contrast, 0.0f, 1.0f);
        return pow(contrasted, 2.2f);
    }

    // Stage 1 kernel: Film exposure + characteristic curve + inversion/scan + display encode.
    kernel void filmStage1Develop(
        texture2d<float, access::read> inTex [[texture(0)]],
        texture2d<float, access::write> outTex [[texture(1)]],
        constant FilmUniforms& u [[buffer(0)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        if (gid.x >= outTex.get_width() || gid.y >= outTex.get_height()) {
            return;
        }

        float3 rgb = max(float3(0.0f), inTex.read(gid).rgb);

        if (u.flags3.w > 0.5f) {
            float3 display = linearToSRGB(rgb / (1.0f + rgb));
            outTex.write(float4(display, 1.0f), gid);
            return;
        }

        // 4. Film exposure + per-layer spectral response
        if (u.flags2.x > 0.5f) {
            rgb *= u.shutterParams.x;
            rgb = max(float3(0.0001f), mulMat3(u.spectralRow0, u.spectralRow1, u.spectralRow2, rgb));
        }

        // 6. Film response: reciprocity + H&D curve + crosstalk
        float3 density = rgb;
        if (u.flags2.z > 0.5f) {
            float3 expInput = rgb;
            if (u.flags2.w > 0.5f) {
                float lossScale = pow(2.0f, u.reciprocityShift.w);
                expInput *= lossScale;
                expInput *= pow(float3(2.0f), u.reciprocityShift.xyz);
            }
            float pushPull = u.shutterParams.y;
            density.r = evaluateHD(expInput.r, u.redCurve, pushPull);
            density.g = evaluateHD(expInput.g, u.greenCurve, pushPull);
            density.b = evaluateHD(expInput.b, u.blueCurve, pushPull);

            if (u.flags3.x > 0.5f) {
                density = mulMat3(u.crosstalkRow0, u.crosstalkRow1, u.crosstalkRow2, density);
            }
        }

        // 8. Development & scan
        float3 outLinear = rgb;
        if (u.flags3.z > 0.5f) {
            bool isSlide = u.shutterParams.z > 0.5f;
            float contrast = u.shutterParams.w;
            if (u.flags2.z > 0.5f) {
                outLinear.r = scanDensity(density.r, u.redCurve, isSlide, u.orangeMask.x, contrast);
                outLinear.g = scanDensity(density.g, u.greenCurve, isSlide, u.orangeMask.y, contrast);
                outLinear.b = scanDensity(density.b, u.blueCurve, isSlide, u.orangeMask.z, contrast);
            } else {
                outLinear = clamp(rgb, 0.0f, 1.0f);
            }

            outLinear = max(float3(0.0f), mulMat3(u.scannerRow0, u.scannerRow1, u.scannerRow2, outLinear));
            float warmth = u.motionAndScan.z;
            outLinear *= float3(1.0f + warmth * 0.45f, 1.0f, 1.0f - warmth * 0.45f);
            if (u.grainExtra.w > 0.5f) {
                float l = dot(outLinear, float3(0.2126f, 0.7152f, 0.0722f));
                outLinear = float3(l);
            }
        } else {
            outLinear = outLinear / (1.0f + outLinear);
        }

        float3 srgb = linearToSRGB(clamp(outLinear, 0.0f, 1.0f));
        outTex.write(float4(srgb, 1.0f), gid);
    }
    """
}
