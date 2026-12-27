#include <metal_stdlib>
using namespace metal;

/// Mirrors GlobeUniforms in GlobeSurface.swift, field for field.
struct GlobeUniforms {
    float4 glow;         // atmosphere colour, straight alpha
    float4 ocean;        // surface colour until the map texture arrives
    float4 sun;          // xyz: unit vector towards the light, Earth-fixed (x: 0°E, y: 90°E, z: north)
    float4 night;        // rgb: what the night side keeps of the map's colours; a: 1 day and night, 0 always day
    float4 outBasis;     // xyz: outward unit vector at view centre; w: sin(latitude)
    float4 eastBasis;    // xyz: east unit vector at view centre; w: cos(latitude)
    float4 northBasis;   // xyz: north unit vector at view centre
    float2 center;       // globe centre, in drawable pixels
    float2 drawableSize; // drawable dimensions, in pixels
    float radius;        // in drawable pixels
    float longitude;     // point in the middle of the view, radians
    float hasTexture;
    float patchCount;    // sharper pieces of the map laid over the texture
};

/// A sharper piece of the map (GlobeDetail). Mirrors GlobePatchUniforms in GlobeSurface.swift.
struct GlobePatch {
    float2 corner;      // north-west: longitude from the middle of the view, and Mercator height, radians
    float2 size;        // radians
    float opacity;
};

struct GlobeVertex {
    float4 position [[position]];
};

/// Tight bounding quad around the globe and its atmosphere halo (alpha < 0.06/255 past 1.40× radius).
vertex GlobeVertex globeVertex(uint id [[vertex_id]],
                               constant GlobeUniforms &u [[buffer(0)]]) {
    float reach = u.radius * 1.40 + 2.0;
    float2 minPx = clamp(u.center - reach, float2(0.0), u.drawableSize);
    float2 maxPx = clamp(u.center + reach, float2(0.0), u.drawableSize);
    float2 px = float2((id & 1) ? maxPx.x : minPx.x, (id & 2) ? maxPx.y : minPx.y);
    float2 ndc = float2(px.x / u.drawableSize.x * 2.0 - 1.0,
                        1.0 - px.y / u.drawableSize.y * 2.0);
    GlobeVertex out;
    out.position = float4(ndc, 0.0, 1.0);
    return out;
}

/// The map's colour at `uv`; `dx` and `dy`: how far `uv` moves from one pixel to the next.
/// Where the map is about at its own size or magnified, a Catmull-Rom filter keeps the labels crisp (plain linear
/// filtering smears them). Where it is shrunk, slanting away towards the rim, the mipmaps keep it from flickering.
static half3 globeMap(texture2d<half> map, float2 uv, float2 dx, float2 dy) {
    constexpr sampler s(s_address::repeat, t_address::clamp_to_edge,
                        mag_filter::linear, min_filter::linear, mip_filter::linear, max_anisotropy(8));
    float2 size = float2(map.get_width(), map.get_height());
    float shrink = max(length(dx * size), length(dy * size));   // texels under a pixel
    float smooth = smoothstep(1.2, 1.8, shrink);
    half3 color = half3(0.0h);
    if (smooth > 0.0) {
        color += half(smooth) * map.sample(s, uv, gradient2d(dx, dy)).rgb;
    }
    if (smooth < 1.0) {
        // 16 texels in 9 linear reads.
        float2 p = uv * size;
        float2 c = floor(p - 0.5) + 0.5;
        float2 f = p - c;
        float2 w0 = f * (-0.5 + f * (1.0 - 0.5 * f));
        float2 w1 = 1.0 + f * f * (1.5 * f - 2.5);
        float2 w2 = f * (0.5 + f * (2.0 - 1.5 * f));
        float2 w3 = f * f * (0.5 * f - 0.5);
        float2 w12 = w1 + w2;
        float2 at[3] = { (c - 1.0) / size, (c + w2 / w12) / size, (c + 2.0) / size };
        float2 weight[3] = { w0, w12, w3 };
        half3 sharp = half3(0.0h);
        for (int y = 0; y < 3; ++y) {
            for (int x = 0; x < 3; ++x) {
                sharp += half(weight[x].x * weight[y].y) * map.sample(s, float2(at[x].x, at[y].y), level(0.0)).rgb;
            }
        }
        color += half(1.0 - smooth) * saturate(sharp);
    }
    return color;
}

/// Orthographic globe: each pixel of the disc goes back to its latitude and longitude and reads the Mercator
/// Plan texture there, or a sharper piece of the same map. Same projection as GlobeProjection in GeoMath.swift.
/// Lit by the real sun when the day-night cycle is on (day side, a warm dusk along the terminator, a dim
/// blue night); otherwise by a fixed light, in the Plan's colours everywhere.
fragment half4 globeFragment(GlobeVertex in [[stage_in]],
                             constant GlobeUniforms &u [[buffer(0)]],
                             constant GlobePatch *patches [[buffer(1)]],
                             texture2d<half> earth [[texture(0)]],
                             array<texture2d<half>, 4> details [[texture(1)]]) {
    float2 d = (in.position.xy - u.center) / u.radius;
    d.y = -d.y;
    float rho = length(d);
    if (rho > 1.40) {
        return half4(0.0);
    }
    float pixel = 1.0 / u.radius;

    float sinLat = u.outBasis.w, cosLat = u.eastBasis.w;
    float3 out = u.outBasis.xyz;
    float3 east = u.eastBasis.xyz;
    float3 north = u.northBasis.xyz;
    float3 sun = u.sun.xyz;

    // Atmosphere: a thin halo fading out from the rim, bright where the sun shines on it.
    half4 color = half4(0.0);
    if (rho > 1.0 - pixel) {
        float3 rim = normalize(d.x * east + d.y * north + 1e-6 * out);
        float sunlit = mix(1.0, smoothstep(-0.35, 0.45, dot(rim, sun)), u.night.a);
        float a = u.glow.a * (0.25 + 0.75 * sunlit) * exp(-max(rho - 1.0, 0.0) / 0.05);
        color = half4(half3(u.glow.rgb) * half(a), half(a));
    }
    if (rho >= 1.0 + pixel) {
        return color;
    }

    float z = sqrt(max(0.0, 1.0 - rho * rho));
    float3 w = d.x * east + d.y * north + z * out;

    // The place on the Mercator map, in radians: longitude from the middle of the view, and height, southwards.
    float ahead = cosLat * z - sinLat * d.y;
    float sine = clamp(cosLat * d.y + sinLat * z, -0.99999, 0.99999);
    float2 place = float2(atan2(d.x, ahead), -atanh(sine));
    // How far it moves from one pixel to the next, right and down.
    float2 slope = d / max(z, 0.02);
    float2 perPixel = float2(pixel / max(1.0 - sine * sine, 1e-5));
    float2 dx = perPixel * float2(ahead + d.x * cosLat * slope.x, sinLat * slope.x);
    float2 dy = perPixel * float2(-d.x * (cosLat * slope.y + sinLat), cosLat - sinLat * slope.y);
    float turn = 2.0 * M_PI_F;

    // The sharper pieces, the newest on top, then the world texture under what they leave.
    half3 surface = half3(0.0h);
    half left = 1.0h;
    for (int i = int(u.patchCount) - 1; i >= 0 && left > 0.004h; --i) {
        GlobePatch patch = patches[i];
        float2 at = place - float2(patch.corner.x, -patch.corner.y);
        at.x -= turn * floor(at.x / turn);
        float2 uv = at / patch.size;
        // Fading over the last pixels, where MapKit cuts the labels.
        float2 border = min(uv, 1.0 - uv) * float2(details[i].get_width(), details[i].get_height()) / 48.0;
        half share = left * half(patch.opacity * saturate(min(border.x, border.y)));
        if (share > 0.0h) {
            surface += share * globeMap(details[i], uv, dx / patch.size, dy / patch.size);
            left -= share;
        }
    }
    if (left > 0.004h) {
        half3 far = half3(u.ocean.rgb);
        if (u.hasTexture > 0.5) {
            float2 uv = float2((place.x + u.longitude) / turn + 0.5, clamp(place.y / turn + 0.5, 0.0, 1.0));
            far = globeMap(earth, uv, dx / turn, dy / turn);
        }
        surface += left * far;
    }

    // Sunlight: brightest under the sun, a soft terminator about 6° wide, a warm band at dusk.
    float elevation = dot(w, sun);
    float day = mix(1.0, smoothstep(-0.10, 0.06, elevation), u.night.a);
    half3 lit = surface * half(0.80 + 0.22 * clamp(elevation, 0.0, 1.0));
    float dusk = (1.0 - smoothstep(0.0, 0.14, abs(elevation + 0.01))) * u.night.a;
    lit = mix(lit, lit * half3(1.06, 0.88, 0.74), half(0.35 * dusk));
    half3 shaded = mix(surface * half3(u.night.rgb), lit, half(day));

    // A darker rim: the disc reads as a sphere on the night side too.
    shaded *= half(1.0 - 0.10 * pow(1.0 - z, 3.0));
    float edge = clamp((1.0 - rho) / pixel + 0.5, 0.0, 1.0);
    half4 globe = half4(shaded, 1.0) * half(edge);
    return globe + color * (1.0h - globe.a);
}
