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

    static inline float3 sampleBilinear(texture2d<float, access::read> source, float2 uv) {
        uint2 size = uint2(source.get_width(), source.get_height());
        float2 position = clamp(uv, 0.0f, 1.0f) * float2(max(uint2(1), size) - 1);
        uint2 low = uint2(floor(position));
        uint2 high = min(low + 1, size - 1);
        float2 fraction = fract(position);
        float3 top = mix(source.read(uint2(high.x, low.y)).rgb, source.read(low).rgb, 1.0f - fraction.x);
        float3 bottom = mix(source.read(high).rgb, source.read(uint2(low.x, high.y)).rgb, 1.0f - fraction.x);
        return mix(top, bottom, fraction.y);
    }

    static inline float2 lensSourceUV(float2 uv, float aspect, constant FilmUniforms& u) {
        float2 center = float2(0.5f);
        float2 centered = uv - center;
        float2 opticalOffset = centered * float2(aspect, 1.0f);
        float focalScale = min(1.0f, 35.0f / max(35.0f, u.apertureParams.x));
        opticalOffset *= focalScale;
        float r2 = dot(opticalOffset, opticalOffset);
        if (u.flags0.x > 0.5f) {
            float scale = 1.0f + u.lensDistort.x * r2 + u.lensDistort.y * r2 * r2;
            opticalOffset *= scale;
        }
        return clamp(center + opticalOffset * float2(1.0f / aspect, 1.0f), 0.0f, 1.0f);
    }

    static inline float3 sampleLensRGB(
        texture2d<float, access::read> source,
        float2 uv,
        constant FilmUniforms& u
    ) {
        float2 center = float2(0.5f);
        float2 centered = uv - center;
        float aspect = float(source.get_width()) / float(source.get_height());
        float radius = length(centered * float2(aspect, 1.0f));
        float r2 = dot(centered * float2(aspect, 1.0f), centered * float2(aspect, 1.0f));
        float2 mappedUV = lensSourceUV(uv, aspect, u);
        float3 rgb = sampleBilinear(source, mappedUV);

        if (u.flags0.w > 0.5f) {
            float ca = u.lensDistort.w * r2;
            float2 mappedCenter = lensSourceUV(center, aspect, u);
            float2 mappedOffset = mappedUV - mappedCenter;
            float red = sampleBilinear(source, mappedCenter + mappedOffset * (1.0f + ca)).r;
            float blue = sampleBilinear(source, mappedCenter + mappedOffset * (1.0f - ca)).b;
            rgb = float3(red, rgb.g, blue);
        }

        if (u.flags0.y > 0.5f) {
            float wideOpen = clamp(u.lensVignette.w / max(u.lensVignette.w, u.lensVignette.z), 0.0f, 1.0f);
            float blur = clamp(radius * u.lensDistort.z * (0.35f + 0.65f * wideOpen), 0.0f, 0.28f);
            if (blur > 0.0f) {
                float2 texel = 1.0f / float2(source.get_width(), source.get_height());
                float3 neighbors = sampleBilinear(source, mappedUV + float2(texel.x, 0.0f));
                neighbors += sampleBilinear(source, mappedUV - float2(texel.x, 0.0f));
                neighbors += sampleBilinear(source, mappedUV + float2(0.0f, texel.y));
                neighbors += sampleBilinear(source, mappedUV - float2(0.0f, texel.y));
                rgb = mix(rgb, neighbors * 0.25f, blur);
            }
        }
        return max(float3(0.0f), rgb);
    }

    static inline float3 lensOpticsRGB(
        texture2d<float, access::read> source,
        float2 uv,
        constant FilmUniforms& u
    ) {
        float3 rgb = sampleLensRGB(source, uv, u);
        float2 centered = uv - float2(0.5f);
        float aspect = float(source.get_width()) / float(source.get_height());
        float radius = length(centered * float2(aspect, 1.0f)) / max(0.0001f, length(float2(aspect * 0.5f, 0.5f)));

        if (u.flags0.z > 0.5f) {
            float stopRatio = clamp(u.lensVignette.w / max(u.lensVignette.w, u.lensVignette.z), 0.0f, 1.0f);
            float strength = u.lensVignette.x * (0.35f + 0.65f * stopRatio);
            float falloff = pow(clamp(radius, 0.0f, 1.5f), max(1.0f, u.lensVignette.y));
            rgb *= max(0.08f, 1.0f - strength * min(1.2f, falloff));
        }

        if (u.flags1.x > 0.5f) {
            float2 texel = 1.0f / float2(source.get_width(), source.get_height());
            float bloomEnergy = 0.0f;
            bloomEnergy += max(0.0f, dot(sampleLensRGB(source, uv + texel * float2(2.0f, 0.0f), u), float3(0.2126f, 0.7152f, 0.0722f)) - u.lensBloom.y);
            bloomEnergy += max(0.0f, dot(sampleLensRGB(source, uv - texel * float2(2.0f, 0.0f), u), float3(0.2126f, 0.7152f, 0.0722f)) - u.lensBloom.y);
            bloomEnergy += max(0.0f, dot(sampleLensRGB(source, uv + texel * float2(0.0f, 2.0f), u), float3(0.2126f, 0.7152f, 0.0722f)) - u.lensBloom.y);
            bloomEnergy += max(0.0f, dot(sampleLensRGB(source, uv - texel * float2(0.0f, 2.0f), u), float3(0.2126f, 0.7152f, 0.0722f)) - u.lensBloom.y);
            bloomEnergy = bloomEnergy * 0.25f / (1.0f + bloomEnergy * 0.0625f);
            rgb += float3(bloomEnergy * u.lensBloom.x);

            float ghostEnergy = 0.0f;
            int ghostCount = int(clamp(u.lensBloom.z, 0.0f, 8.0f));
            for (int ghost = 0; ghost < ghostCount; ++ghost) {
                float scale = 0.25f + 0.18f * float(ghost);
                float3 sourceGhost = sampleLensRGB(source, float2(0.5f) - centered * scale, u);
                float luminance = dot(sourceGhost, float3(0.2126f, 0.7152f, 0.0722f));
                float excess = max(0.0f, luminance - u.lensBloom.y);
                ghostEnergy += excess / (1.0f + excess * 0.25f);
            }
            rgb += u.lensFlare.xyz * ghostEnergy * u.lensFlare.w * 0.035f;
            rgb *= float3(1.0f + u.lensBloom.w, 1.0f, 1.0f - u.lensBloom.w);
        }
        return max(float3(0.0f), rgb);
    }

    static inline float3 apertureOpticsRGB(
        texture2d<float, access::read> source,
        texture2d<float, access::read> depthMap,
        float2 uv,
        constant FilmUniforms& u
    ) {
        float3 rgb = lensOpticsRGB(source, uv, u);
        uint2 depthSize = uint2(depthMap.get_width(), depthMap.get_height());
        int bladeCount = int(clamp(u.apertureParams.z, 3.0f, 12.0f));

        if (u.flags1.y > 0.5f) {
            uint2 depthCoordinate = uint2(clamp(uv, 0.0f, 1.0f) * float2(max(uint2(1), depthSize) - 1));
            float depthM = max(u.apertureParams.x * 0.0011f, depthMap.read(depthCoordinate).r);
            float focalMM = max(1.0f, u.apertureParams.x);
            float focusMM = max(focalMM * 1.1f, u.apertureParams.y * 1000.0f);
            float depthMM = depthM * 1000.0f;
            float aperture = max(1.0f, u.lensVignette.z);
            float cocMM = focalMM * focalMM * abs(depthMM - focusMM)
                / (aperture * max(1.0f, focusMM - focalMM) * depthMM);
            float radiusPixels = min(12.0f, cocMM * float(source.get_width()) / 36.0f);
            if (radiusPixels >= 0.75f) {
                float sector = 6.28318530718f / float(bladeCount);
                float3 bokeh = float3(0.0f);
                for (int sampleIndex = 0; sampleIndex < 8; ++sampleIndex) {
                    float angle = (float(sampleIndex) + 0.5f) * (6.28318530718f / 8.0f);
                    float localAngle = fmod(angle + sector * 0.5f, sector) - sector * 0.5f;
                    float polygonRadius = cos(3.14159265359f / float(bladeCount)) / max(0.25f, cos(localAngle));
                    float2 pixelOffset = float2(cos(angle), sin(angle)) * (radiusPixels * polygonRadius);
                    float2 sampleUV = uv + pixelOffset / float2(float(source.get_width()), float(source.get_height()));
                    bokeh += sampleLensRGB(source, sampleUV, u);
                }
                rgb = bokeh / 8.0f;
            }
        }

        return max(float3(0.0f), rgb);
    }

    static inline float3 starburstRGB(
        texture2d<float, access::read> source,
        float2 uv,
        float3 rgb,
        constant FilmUniforms& u
    ) {
        if (u.flags1.z <= 0.5f || u.apertureParams.w <= 0.0f) return rgb;

        uint2 size = uint2(source.get_width(), source.get_height());
        int bladeCount = int(clamp(u.apertureParams.z, 3.0f, 12.0f));
        int spikeCount = (bladeCount % 2 == 0) ? bladeCount : bladeCount * 2;
        int lineCount = min(spikeCount / 2, 4);
        float threshold = max(0.25f, u.lensBloom.y * 0.35f);
        float3 streakColor = float3(0.0f);
        for (int line = 0; line < lineCount; ++line) {
            float angle = 3.14159265359f * float(line) / float(lineCount)
                + 3.14159265359f / (2.0f * float(bladeCount));
            float2 direction = float2(cos(angle), sin(angle));
            for (int sampleIndex = 0; sampleIndex < 6; ++sampleIndex) {
                float distance = 4.0f + 6.0f * float(sampleIndex);
                for (int side = -1; side <= 1; side += 2) {
                    float2 sampleUV = uv + direction * (distance * float(side)) / float2(size);
                    float3 sampleRGB = sampleBilinear(source, sampleUV);
                    float luminance = dot(sampleRGB, float3(0.2126f, 0.7152f, 0.0722f));
                    float excess = max(0.0f, luminance - threshold);
                    streakColor += sampleRGB * (excess / max(0.001f, luminance)) / (1.0f + distance * 0.045f);
                }
            }
        }
        return max(float3(0.0f), rgb + streakColor * (u.apertureParams.w * 0.25f));
    }

    static inline float3 exposedFilmRGB(float3 source, constant FilmUniforms& u) {
        float3 exposed = max(float3(0.0f), source);
        if (u.flags2.x > 0.5f) {
            exposed *= u.shutterParams.x;
            exposed = max(float3(0.0001f), mulMat3(u.spectralRow0, u.spectralRow1, u.spectralRow2, exposed));
        }
        return exposed;
    }

    static inline float deterministicNoise(uint2 position, uint seed, uint channel) {
        uint value = position.x * 374761393u + position.y * 668265263u + seed * 2246822519u + channel * 3266489917u;
        value = (value ^ (value >> 13)) * 1274126177u;
        value ^= value >> 16;
        return float(value & 0x00ffffffu) * (2.0f / 16777215.0f) - 1.0f;
    }

    static inline float grainAmplitude(float normalizedDensity, constant FilmUniforms& u) {
        float isoScale = pow(max(50.0f, u.grainExtra.y) / 400.0f, 0.42f);
        float distanceFromPeak = normalizedDensity - u.grainParams.w;
        float width = max(0.08f, u.grainExtra.x);
        float envelope = exp(-(distanceFromPeak * distanceFromPeak) / (2.0f * width * width));
        return u.grainParams.x * isoScale * (0.28f + 0.72f * envelope);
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
        texture2d<float, access::read> depthTex [[texture(2)]],
        constant FilmUniforms& u [[buffer(0)]],
        uint2 gid [[thread_position_in_grid]]
    ) {
        if (gid.x >= outTex.get_width() || gid.y >= outTex.get_height()) {
            return;
        }

        float2 dimensions = float2(inTex.get_width(), inTex.get_height());
        float2 uv = float2(gid) / max(float2(1.0f), dimensions - 1.0f);
        float3 rgb = apertureOpticsRGB(inTex, depthTex, uv, u);
        rgb = starburstRGB(inTex, uv, rgb, u);

        if (u.flags3.w > 0.5f) {
            float3 display = linearToSRGB(rgb / (1.0f + rgb));
            outTex.write(float4(display, 1.0f), gid);
            return;
        }

        // 4. Film exposure + per-layer spectral response
        rgb = exposedFilmRGB(rgb, u);

        // 5. Halation: bright exposed light scatters back through the film base.
        if (u.flags2.y > 0.5f && u.halationParams.z > 0.5f) {
            float radius = max(1.0f, u.halationParams.y * float(min(outTex.get_width(), outTex.get_height())));
            int2 maxCoord = int2(outTex.get_width() - 1, outTex.get_height() - 1);
            float haloEnergy = 0.0f;
            for (int oy = -1; oy <= 1; ++oy) {
                for (int ox = -1; ox <= 1; ++ox) {
                    if (ox == 0 && oy == 0) continue;
                    int2 sampleCoord = clamp(int2(gid) + int2(round(float2(ox, oy) * radius)), int2(0), maxCoord);
                    float2 sampleUV = float2(sampleCoord) / max(float2(1.0f), dimensions - 1.0f);
                    float3 sampleRGB = exposedFilmRGB(apertureOpticsRGB(inTex, depthTex, sampleUV, u), u);
                    float luminance = dot(sampleRGB, float3(0.2126f, 0.7152f, 0.0722f));
                    float excess = max(0.0f, luminance - u.halationParams.x);
                    haloEnergy += excess / (1.0f + excess * 0.25f);
                }
            }
            haloEnergy *= 0.125f * u.halationTint.w;
            rgb += u.halationTint.xyz * haloEnergy;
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

        // 7. Density-dependent silver-halide grain, before negative inversion/scan.
        if (u.flags3.y > 0.5f && u.flags2.z > 0.5f) {
            float3 spans = max(float3(0.1f), float3(
                u.redCurve.dMax - u.redCurve.dMin,
                u.greenCurve.dMax - u.greenCurve.dMin,
                u.blueCurve.dMax - u.blueCurve.dMin
            ));
            float3 minima = float3(u.redCurve.dMin, u.greenCurve.dMin, u.blueCurve.dMin);
            float3 normalizedDensity = clamp((density - minima) / spans, 0.0f, 1.0f);
            float2 grainPoint = float2(gid) / max(0.2f, u.grainParams.y);
            uint2 grainPosition = uint2(grainPoint);
            uint seed = uint(max(0.0f, u.grainExtra.z));
            float commonNoise = deterministicNoise(grainPosition, seed, 0u);
            float variation = clamp(u.grainParams.z, 0.0f, 1.0f);
            float3 noise = float3(
                mix(commonNoise, deterministicNoise(grainPosition, seed, 1u), variation),
                mix(commonNoise, deterministicNoise(grainPosition, seed, 2u), variation),
                mix(commonNoise, deterministicNoise(grainPosition, seed, 3u), variation)
            );
            if (u.grainExtra.w > 0.5f) noise = float3(commonNoise);
            float3 amplitude = float3(
                grainAmplitude(normalizedDensity.r, u),
                grainAmplitude(normalizedDensity.g, u),
                grainAmplitude(normalizedDensity.b, u)
            );
            density = max(minima, density + noise * amplitude);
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
