#include <metal_stdlib>
using namespace metal;
using namespace raytracing;

// The character renderer. It runs inside ARView's post-process step, on top of the finished camera frame:
//   1. shadow maps of the character, one per light found in the probe
//   2. the character mirrored in the floor (for its reflection), into an offscreen texture
//   3. full screen: camera frame x (light with the character / light without it) on the real surfaces, + the reflection
//   4. the character, lit by the probe: spherical-harmonic fill + the found lights (shadowed) + panorama reflections
// All lighting is in probe units (linear 0 EV probe pixel values), so no engine light units are involved.
// Layouts must match ProbeRenderer.swift (everything is float4 / float4x4, packed by hand there).

#define MAX_LIGHTS 4
#define MAX_SPHERES 24

struct LightData {
    float4x4 viewProj;    // world -> shadow map clip space
    float4 eye;           // xyz: shadow camera position, w: 1 = local source (distance falloff), 0 = distant
    float4 forward;       // xyz: shadow camera forward axis, w: tan(angular radius of the source)
    float4 irradiance;    // rgb: irradiance at the probe on a surface facing the light, w: probe-to-light distance (local)
    float4 position;      // xyz: light position (local) or unit direction to the light (distant), w: shadow map world width (distant) or width per metre of depth (local)
};

struct FrameUniforms {
    float4x4 viewProj;
    float4x4 view;
    float4x4 invView;
    float4 projInfo;      // P00, P11, P20, P21 of the camera projection
    float4 camPos;        // xyz
    float4 floorInfo;     // floor height, character x, character z, influence radius
    float4 params;        // exposure scale, 1 = target stores linear values (sRGB / float format), floor roughness, reflection strength
    float4 params2;       // sphere count, light count, shadow strength, contact (ambient occlusion) strength
    float4 targetSize;    // width, height, 1/width, 1/height
    float4 misc;          // environment mip count, environment width, character height, debug view
    float4 depthInfo;     // P32, P22 of the camera projection (view distance = P32 / (depth + P22)), camera black level, character saturation
    float4 sh[9];         // fill irradiance, spherical harmonics (pre-convolved)
    LightData lights[MAX_LIGHTS];
    float4 spheres[MAX_SPHERES];   // occluder proxies: xyz centre (world), w radius
    float4 shChar[9];     // fill radiance, spherical harmonics in character space (not convolved), for the ray-traced occlusion
    float4x4 worldToChar;
    float4 bake;          // half-size of the baked floor square (character space), 1 = ray-traced bake available, grain, frame counter
    // ARKit's LiDAR depth image, in the camera image's own layout. These rows map between the two layouts:
    // image uv = (dot(row0.xy, view uv) + row0.z, dot(row1.xy, view uv) + row1.z), and the reverse.
    float4 viewToImage0;
    float4 viewToImage1;
    float4 imageToView0;
    float4 imageToView1;
    float4 arInfo;        // depth image width, height, 1 = depth available this frame, 1 = real objects hide the character
};

struct PassUniforms {
    float4x4 viewProj;
    float4 eye;           // xyz: viewer position (camera, mirrored camera, or shadow camera)
    float4 forward;       // xyz: shadow camera forward axis
    float4 mirror;        // x: floor height, y: 1 = mirror the geometry in the floor, z: 1 = write linear radiance (offscreen)
    float4 pad;
};

struct DrawUniforms {
    float4x4 model;
    float4x4 normalMatrix;
    float4 baseColor;     // rgb, w: 1 = multiply by the vertex colour
    float4 material;      // roughness, metallic, 1 = has a base colour texture
};

struct VertexIn {
    float3 position [[attribute(0)]];
    float3 normal [[attribute(1)]];
    float2 uv [[attribute(2)]];
    float3 color [[attribute(3)]];
    // Ray-traced bake (per vertex): how much of each spherical-harmonic band of the fill light the body blocks
    // here (9 values), and the visible fraction of each light.
    float4 occ0 [[attribute(4)]];
    float4 occ1 [[attribute(5)]];
    float4 occ2 [[attribute(6)]];
    float4 lightVis [[attribute(7)]];
};

struct VertexOut {
    float4 position [[position]];
    float3 worldPos;
    float3 normal;
    float2 uv;
    float3 color;
    float viewDepth;
    float4 occ0;
    float4 occ1;
    float occ2;
    float4 lightVis;
};

constexpr sampler pointClamp(coord::normalized, address::clamp_to_edge, filter::nearest);
constexpr sampler linearClamp(coord::normalized, address::clamp_to_edge, filter::linear, mip_filter::linear);
constexpr sampler envSampler(coord::normalized, s_address::repeat, t_address::clamp_to_edge, filter::linear, mip_filter::linear);
constexpr sampler texSampler(coord::normalized, address::repeat, filter::linear, mip_filter::linear);

constant float2 kPoisson[16] = {
    float2(-0.94201624, -0.39906216), float2(0.94558609, -0.76890725), float2(-0.094184101, -0.92938870), float2(0.34495938, 0.29387760),
    float2(-0.91588581, 0.45771432), float2(-0.81544232, -0.87912464), float2(-0.38277543, 0.27676845), float2(0.97484398, 0.75648379),
    float2(0.44323325, -0.97511554), float2(0.53742981, -0.47373420), float2(-0.26496911, -0.41893023), float2(0.79197514, 0.19090188),
    float2(-0.24188840, 0.99706507), float2(-0.81409955, 0.91437590), float2(0.19984126, 0.78641367), float2(0.14383161, -0.14100790)
};

/// View-space distance of a RealityKit depth-buffer value.
static float sceneDistance(constant FrameUniforms &u, float d) {
    return u.depthInfo.x / (d + u.depthInfo.y);
}

// MARK: colour

static float3 srgbToLinear(float3 c) {
    return mix(c / 12.92, pow((c + 0.055) / 1.055, float3(2.4)), step(float3(0.04045), c));
}

static float3 linearToSrgb(float3 c) {
    return mix(c * 12.92, 1.055 * pow(c, float3(1.0 / 2.4)) - 0.055, step(float3(0.0031308), c));
}

// The probe images were linearised with a 2.2 power, so the camera frame is handled the same way:
// "camera linear" = (display value)^2.2, which is probe units x exposure scale.
static float3 cameraLinear(float3 stored, float linearStorage) {
    float3 enc = linearStorage > 0.5 ? linearToSrgb(saturate(stored)) : saturate(stored);
    return pow(enc, float3(2.2));
}

static float3 toTarget(float3 lin, float linearStorage) {
    float3 enc = pow(saturate(lin), float3(1.0 / 2.2));
    return linearStorage > 0.5 ? srgbToLinear(enc) : enc;
}

static float noise(float2 p) {
    return fract(52.9829189 * fract(dot(p, float2(0.06711056, 0.00583715))));
}

// MARK: real-world depth (ARKit LiDAR)
//
// The depth image is small (256 wide), so one depth pixel covers a patch of screen pixels. To get edges that
// follow the real object rather than the depth grid, each of the 9 depth pixels around a screen pixel is weighted
// by how close it is and by how similar the camera colour there is to the colour at this pixel (joint bilateral
// upsampling). The question asked of each depth pixel is yes/no ("is this in front of the character?", "is this
// something standing on the floor?"), and the answers are averaged, so depths are never blended across an edge.

struct RealSample {
    float hidden;        // 0...1: how much of this pixel shows a real object in front of `compareDepth`
    float object;        // 0...1: how much of this pixel shows something standing above the floor
    float objectDepth;   // view depth of that object (metres)
    float nearest;       // view depth at the nearest depth pixel (0 = none)
    float confidence;    // ARKit confidence there: 0 low, 1 medium, 2 high
};

static float2 mapUV(float4 r0, float4 r1, float2 p) {
    return float2(dot(r0.xy, p) + r0.z, dot(r1.xy, p) + r1.z);
}

static float3 guideColor(float3 stored, float linearStorage) {
    return linearStorage > 0.5 ? sqrt(saturate(stored)) : saturate(stored);
}

static RealSample realSample(constant FrameUniforms &u, float2 uv, float compareDepth,
                             texture2d<float> arDepth, texture2d<float> arConfidence, texture2d<float> source) {
    RealSample r;
    r.hidden = 0.0; r.object = 0.0; r.objectDepth = 0.0; r.nearest = 0.0; r.confidence = 0.0;
    if (u.arInfo.z < 0.5) return r;
    float2 size = u.arInfo.xy;
    float2 iuv = mapUV(u.viewToImage0, u.viewToImage1, uv);
    if (iuv.x < 0.0 || iuv.y < 0.0 || iuv.x > 1.0 || iuv.y > 1.0) return r;
    float2 t = iuv * size - 0.5;            // continuous position, in depth pixels
    float2 base = floor(t + 0.5);           // nearest depth pixel
    float3 guide = guideColor(source.sample(linearClamp, uv, level(0.0)).rgb, u.params.y);
    float floorY = u.floorInfo.x;
    // The margin grows with distance, like the LiDAR's error.
    float bias = 0.03 + 0.02 * compareDepth;
    float soft = 0.02 + 0.015 * compareDepth;
    float wsum = 0.0, hidden = 0.0, object = 0.0, objectDepth = 0.0;
    for (int dy = -1; dy <= 1; dy++) {
        for (int dx = -1; dx <= 1; dx++) {
            float2 c = clamp(base + float2(dx, dy), float2(0.0), size - 1.0);
            float d = arDepth.read(uint2(c)).r;
            if (!(d > 0.05 && d < 50.0)) continue;
            float conf = arConfidence.read(uint2(c)).r * 255.0;
            if (dx == 0 && dy == 0) { r.nearest = d; r.confidence = conf; }
            float2 cuv = mapUV(u.imageToView0, u.imageToView1, (c + 0.5) / size);
            float3 dg = guideColor(source.sample(linearClamp, cuv, level(0.0)).rgb, u.params.y) - guide;
            float2 off = c - t;
            float w = exp(-dot(off, off) / 0.98) * (exp(-dot(dg, dg) / 0.0128) + 0.02) * (0.3 + 0.35 * conf);
            // Height of the real point above the floor. The floor itself never hides a character standing on it.
            float2 ndc = float2(cuv.x * 2.0 - 1.0, 1.0 - cuv.y * 2.0);
            float3 dirV = float3((ndc.x + u.projInfo.z) / u.projInfo.x, (ndc.y + u.projInfo.w) / u.projInfo.y, -1.0);
            float h = u.camPos.y + (u.invView * float4(dirV, 0.0)).y * d - floorY;
            float above = smoothstep(0.04, 0.07, h);
            hidden += w * above * (1.0 - smoothstep(compareDepth - bias - soft, compareDepth - bias, d));
            object += w * above;
            objectDepth += w * above * d;
            wsum += w;
        }
    }
    if (wsum > 1e-6) {
        r.hidden = hidden / wsum;
        r.objectDepth = object > 1e-6 ? objectDepth / object : 0.0;
        r.object = object / wsum;
    }
    return r;
}

// MARK: lighting

static float3 shIrradiance(constant FrameUniforms &u, float3 n) {
    float x = n.x, y = n.y, z = n.z;
    float3 e = u.sh[0].rgb * 0.282095
             + u.sh[1].rgb * (0.488603 * y) + u.sh[2].rgb * (0.488603 * z) + u.sh[3].rgb * (0.488603 * x)
             + u.sh[4].rgb * (1.092548 * x * y) + u.sh[5].rgb * (1.092548 * y * z)
             + u.sh[6].rgb * (0.315392 * (3.0 * z * z - 1.0)) + u.sh[7].rgb * (1.092548 * x * z)
             + u.sh[8].rgb * (0.546274 * (x * x - y * y));
    return max(e, float3(0.0));
}

/// How much of the fill light the character's body blocks at P (1 = nothing blocked). The body is a set of spheres;
/// each blocks (r/d)^2 x cos of the hemisphere above the surface.
static float sphereOcclusion(constant FrameUniforms &u, float3 P, float3 n) {
    float open = 1.0;
    int count = int(u.params2.x);
    for (int i = 0; i < count; i++) {
        float3 d = u.spheres[i].xyz - P;
        float r = u.spheres[i].w;
        float l2 = max(dot(d, d), r * r);
        float cosT = dot(n, d) * rsqrt(l2);
        open *= 1.0 - saturate(cosT) * (r * r / l2);
    }
    return open;
}

/// Irradiance from one light at P (unshadowed) and the direction to it.
static float3 lightIrradiance(LightData L, float3 P, float3 n, thread float3 &l) {
    if (L.eye.w > 0.5) {
        float3 d = L.position.xyz - P;
        float r = max(length(d), 0.3 * L.irradiance.w);
        l = normalize(d);
        float fall = L.irradiance.w / r;
        return L.irradiance.rgb * min(fall * fall, 6.0) * saturate(dot(n, l));
    }
    l = L.position.xyz;
    return L.irradiance.rgb * saturate(dot(n, l));
}

/// Fraction of a light that reaches P past the character: 0 in full shadow, 1 unshadowed. The penumbra widens with
/// the distance between the occluder and P and with the size of the source (percentage-closer soft shadows).
static float shadowVisibility(LightData L, uint slice, float3 P, float rnd, texture2d_array<float> maps) {
    float4 c = L.viewProj * float4(P, 1.0);
    if (c.w <= 0.0) return 1.0;
    float2 ndc = c.xy / c.w;
    float2 uv = float2(ndc.x * 0.5 + 0.5, 0.5 - ndc.y * 0.5);
    if (uv.x < 0.002 || uv.y < 0.002 || uv.x > 0.998 || uv.y > 0.998) return 1.0;
    float dRecv = dot(P - L.eye.xyz, L.forward.xyz);
    float size = float(maps.get_width());
    float mapWorld = L.eye.w > 0.5 ? L.position.w * max(dRecv, 0.05) : L.position.w;
    float tanR = L.forward.w;
    float bias = 0.012;
    float ca = cos(rnd * 6.2831853), sa = sin(rnd * 6.2831853);

    float searchWorld = L.eye.w > 0.5 ? L.irradiance.w * tanR : 0.5 * tanR;
    float searchUV = clamp(searchWorld / mapWorld, 2.0 / size, 0.05);
    float sum = 0.0, cnt = 0.0;
    for (int k = 0; k < 16; k++) {
        float2 o = float2(kPoisson[k].x * ca - kPoisson[k].y * sa, kPoisson[k].x * sa + kPoisson[k].y * ca);
        float d = maps.sample(pointClamp, uv + o * searchUV, slice).r;
        if (d < dRecv - bias) { sum += d; cnt += 1.0; }
    }
    if (cnt < 0.5) return 1.0;
    float dBlock = sum / cnt;
    float penumbra = L.eye.w > 0.5 ? (dRecv - dBlock) / max(dBlock, 0.05) * (2.0 * L.irradiance.w * tanR)
                                   : (dRecv - dBlock) * 2.0 * tanR;
    float filterUV = clamp(0.5 * penumbra / mapWorld, 1.5 / size, 0.08);
    float vis = 0.0;
    for (int k = 0; k < 16; k++) {
        float2 o = float2(kPoisson[k].x * ca - kPoisson[k].y * sa, kPoisson[k].x * sa + kPoisson[k].y * ca);
        float d = maps.sample(pointClamp, uv + o * filterUV, slice).r;
        vis += d < dRecv - bias ? 0.0 : 1.0;
    }
    return vis / 16.0;
}

/// Fill light blocked by the body: occlusion transfer (9 SH values) x fill radiance SH, both in character space.
static float3 blockedFill(constant FrameUniforms &u, float4 o0, float4 o1, float o2) {
    return u.shChar[0].rgb * o0.x + u.shChar[1].rgb * o0.y + u.shChar[2].rgb * o0.z + u.shChar[3].rgb * o0.w
         + u.shChar[4].rgb * o1.x + u.shChar[5].rgb * o1.y + u.shChar[6].rgb * o1.z + u.shChar[7].rgb * o1.w
         + u.shChar[8].rgb * o2;
}

static float2 equirectUV(float3 d) {
    return float2(atan2(d.x, -d.z) / 6.2831853 + 0.5, 0.5 - asin(clamp(d.y, -1.0, 1.0)) / 3.14159265);
}

// MARK: character

vertex VertexOut characterVertex(VertexIn in [[stage_in]],
                                 constant PassUniforms &pass [[buffer(1)]],
                                 constant DrawUniforms &draw [[buffer(2)]]) {
    VertexOut out;
    float4 world = draw.model * float4(in.position, 1.0);
    out.worldPos = world.xyz;
    out.normal = (draw.normalMatrix * float4(in.normal, 0.0)).xyz;
    float4 p = world;
    if (pass.mirror.y > 0.5) p.y = 2.0 * pass.mirror.x - p.y;
    out.position = pass.viewProj * p;
    out.viewDepth = out.position.w;
    out.uv = in.uv;
    out.color = in.color;
    out.occ0 = in.occ0;
    out.occ1 = in.occ1;
    out.occ2 = in.occ2.x;
    out.lightVis = in.lightVis;
    return out;
}

/// Shadow map: distance from the shadow camera along its axis, in metres.
fragment float4 shadowFragment(VertexOut in [[stage_in]], constant PassUniforms &pass [[buffer(1)]]) {
    return float4(dot(in.worldPos - pass.eye.xyz, pass.forward.xyz), 0.0, 0.0, 1.0);
}

fragment float4 characterFragment(VertexOut in [[stage_in]],
                                  constant FrameUniforms &u [[buffer(0)]],
                                  constant PassUniforms &pass [[buffer(1)]],
                                  constant DrawUniforms &draw [[buffer(2)]],
                                  texture2d<float> env [[texture(0)]],
                                  texture2d_array<float> shadowMaps [[texture(1)]],
                                  depth2d<float> sceneDepth [[texture(2)]],
                                  texture2d<float> baseTexture [[texture(3)]],
                                  texture2d<float> arDepth [[texture(4)]],
                                  texture2d<float> arConfidence [[texture(5)]],
                                  texture2d<float> cameraColor [[texture(6)]]) {
    bool mirrored = pass.mirror.y > 0.5;
    float visible = 1.0;
    if (!mirrored) {
        // Real objects in front of the character (the LiDAR mesh RealityKit draws as an occluder) hide it.
        float2 duv = in.position.xy * u.targetSize.zw;
        uint2 dpix = uint2(duv * float2(sceneDepth.get_width(), sceneDepth.get_height()));
        float ds = sceneDepth.read(dpix);
        if (ds > 1e-6 && ds < 0.999999) {
            float sceneDist = sceneDistance(u, ds);
            if (sceneDist < in.viewDepth - 0.06) discard_fragment();
        }
        // Anything the LiDAR sees in front of the character this frame (people, furniture, a hand) hides it too.
        if (u.arInfo.w > 0.5) {
            visible = 1.0 - realSample(u, duv, in.viewDepth, arDepth, arConfidence, cameraColor).hidden;
            if (visible < 0.004) discard_fragment();
        }
    } else if (in.worldPos.y < pass.mirror.x - 0.002) {
        discard_fragment();
    }

    float3 P = in.worldPos;
    float3 V = normalize(pass.eye.xyz - (mirrored ? float3(P.x, 2.0 * pass.mirror.x - P.y, P.z) : P));
    if (mirrored) V.y = -V.y;                 // view direction as seen at the real (unmirrored) point
    float3 N = normalize(in.normal);
    if (dot(N, V) < 0.0) N = -N;

    float3 albedo = draw.baseColor.rgb;
    if (draw.baseColor.w > 0.5) albedo *= in.color;
    if (draw.material.z > 0.5) albedo *= baseTexture.sample(texSampler, in.uv).rgb;
    float rough = clamp(draw.material.x, 0.03, 1.0);
    float metal = saturate(draw.material.y);
    float NoV = saturate(dot(N, V));

    // Diffuse: fill light (less what the body itself blocks) + each found light, shadowed by the body.
    bool baked = u.bake.y > 0.5;
    float contact = saturate(u.params2.w);
    float ao;
    float3 E = shIrradiance(u, N);
    if (baked) {
        // Ray traced: the open fraction of the sky (band 0), and the fill light the body actually blocks.
        ao = saturate(1.0 - in.occ0.x / 0.886227);
        E = max(E - blockedFill(u, in.occ0, in.occ1, in.occ2) * contact, E * 0.03);
    } else {
        ao = sphereOcclusion(u, P + N * 0.004, N);
        E *= mix(1.0, ao, contact);
    }
    float rnd = noise(in.position.xy);
    int lightCount = int(u.params2.y);
    for (int i = 0; i < lightCount; i++) {
        LightData L = u.lights[i];
        float3 l;
        float3 Ek = lightIrradiance(L, P, N, l);
        if (Ek.x + Ek.y + Ek.z > 0.0) {
            if (baked) {
                E += Ek * saturate(in.lightVis[i]);
            } else {
                float slope = saturate(1.0 - dot(N, l));
                E += Ek * shadowVisibility(L, uint(i), P + N * (0.006 + 0.02 * slope), rnd, shadowMaps);
            }
        }
    }
    float3 diffuse = albedo * (1.0 - metal) * E / 3.14159265;

    // Specular: the probe panorama, blurred by roughness (the lights are in it, so no separate highlights).
    float3 F0 = mix(float3(0.04), albedo, metal);
    float3 R = reflect(-V, N);
    float texelDeg = 360.0 / max(u.misc.y, 1.0);
    float lod = clamp(log2(max(90.0 * rough * rough / texelDeg, 1.0)), 0.0, u.misc.x - 1.0);
    float3 Lr = env.sample(envSampler, equirectUV(R), level(lod)).rgb;
    float4 r4 = rough * float4(-1.0, -0.0275, -0.572, 0.022) + float4(1.0, 0.0425, 1.04, -0.04);
    float a004 = min(r4.x * r4.x, exp2(-9.28 * NoV)) * r4.x + r4.y;
    float2 AB = float2(-1.04, 1.04) * a004 + r4.zw;
    float specOcc = saturate(pow(NoV + ao, exp2(-16.0 * rough - 1.0)) - 1.0 + ao);
    float3 specular = Lr * (F0 * AB.x + AB.y) * specOcc;

    float3 radiance = (diffuse + specular) * u.params.x;
    if (u.misc.w > 0.5 && u.misc.w < 1.5) radiance = E / 3.14159265 * u.params.x;      // debug: white clay
    // Linear radiance x exposure, premultiplied by how much of it real objects leave visible; the full-screen
    // pass composites and encodes it.
    return float4(radiance * visible, visible);
}

// MARK: full screen (real surfaces)

struct ScreenOut {
    float4 position [[position]];
};

vertex ScreenOut screenVertex(uint vid [[vertex_id]]) {
    ScreenOut out;
    float2 p = float2((vid << 1) & 2, vid & 2);
    out.position = float4(p * 2.0 - 1.0, 0.0, 1.0);
    return out;
}

/// Light reaching a real surface point with the character there / without it (the surface's own colour cancels
/// out of that ratio). `fade` comes back 0 where the character has no influence.
static float3 receiverRatio(constant FrameUniforms &u, float3 P, float3 N, bool onFloor, float rnd,
                            texture2d_array<float> shadowMaps, texture2d_array<float> floorBake, thread float &fade) {
    float floorY = u.floorInfo.x;
    float2 toChar = P.xz - u.floorInfo.yz;
    float reach = u.floorInfo.w;
    float dist = length(toChar);
    fade = 0.0;
    if (dist > reach || P.y > floorY + u.misc.z * 2.5 + 0.5 || P.y < floorY - 0.3) return float3(1.0);
    fade = 1.0 - smoothstep(0.75 * reach, reach, dist);
    float contact = u.params2.w;

    // Light with the character / light without it. The real surface's own colour cancels out.
    float3 fill = shIrradiance(u, N) + float3(1e-5);
    float3 with = fill;
    float3 without = fill;
    float open = 1.0;
    float4 bakedVis = float4(1.0);
    bool baked = false;
    if (u.bake.y > 0.5 && onFloor) {
        // Ray-traced bake on the floor around the character (character space).
        float3 Pc = (u.worldToChar * float4(P, 1.0)).xyz;
        float S = u.bake.x;
        if (abs(Pc.x) < S && abs(Pc.z) < S) {
            baked = true;
            float2 buv = Pc.xz / (2.0 * S) + 0.5;
            float4 o0 = floorBake.sample(linearClamp, buv, 0);
            float4 o1 = floorBake.sample(linearClamp, buv, 1);
            float4 o2 = floorBake.sample(linearClamp, buv, 2);
            bakedVis = floorBake.sample(linearClamp, buv, 3);
            float edge = 1.0 - smoothstep(0.85 * S, S, max(abs(Pc.x), abs(Pc.z)));
            open = 1.0 - saturate(o0.x / 0.886227) * edge;
            bakedVis = mix(float4(1.0), bakedVis, edge);
            with = max(fill - blockedFill(u, o0, o1, o2.x) * edge * saturate(contact), fill * 0.02);
        }
    }
    if (!baked) {
        // The body only blocks a noticeable part of the sky close to it.
        float3 bodyCentre = float3(u.floorInfo.y, floorY + 0.5 * u.misc.z, u.floorInfo.z);
        open = distance(P, bodyCentre) < 3.0 * u.misc.z ? sphereOcclusion(u, P + N * 0.003, N) : 1.0;
        with = fill * mix(1.0, open, saturate(contact));
    }
    int lightCount = int(u.params2.y);
    for (int i = 0; i < lightCount; i++) {
        LightData L = u.lights[i];
        float3 l;
        float3 Ek = lightIrradiance(L, P, N, l);
        if (Ek.x + Ek.y + Ek.z > 0.0) {
            float vis = baked ? saturate(bakedVis[i]) : shadowVisibility(L, uint(i), P + N * 0.004, rnd, shadowMaps);
            with += Ek * vis;
            without += Ek;
        }
    }
    float3 ratio = clamp(with / without, 0.0, 1.0);
    ratio = pow(ratio, float3(max(u.params2.z, 0.0)));
    // Past 1x, Contact deepens the shadow beyond the physical estimate.
    ratio *= mix(1.0, open, saturate(contact - 1.0));
    return ratio;
}

/// The camera pixel (camera-linear) with the character's effect on the real surface it shows: light with the
/// character / light without it, plus the character's reflection in the floor.
static float3 surfaceLight(ScreenOut in, constant FrameUniforms &u, float2 uv, float3 lin,
                           depth2d<float> sceneDepth, texture2d_array<float> shadowMaps,
                           texture2d<float> mirrorTex, texture2d_array<float> floorBake,
                           texture2d<float> source, texture2d<float> arDepth, texture2d<float> arConfidence) {
    if (u.floorInfo.w <= 0.0) return lin;

    // View ray through this pixel (per metre of view depth).
    float2 ndc = float2(uv.x * 2.0 - 1.0, 1.0 - uv.y * 2.0);
    float3 dirV = float3((ndc.x + u.projInfo.z) / u.projInfo.x, (ndc.y + u.projInfo.w) / u.projInfo.y, -1.0);
    float3 dirW = (u.invView * float4(dirV, 0.0)).xyz;
    float3 cam = u.camPos.xyz;
    float floorY = u.floorInfo.x;

    float2 dsize = float2(sceneDepth.get_width(), sceneDepth.get_height());
    uint2 dpix = uint2(min(uv * dsize, dsize - 1.0));
    float ds = sceneDepth.read(dpix);
    bool hasScene = ds > 1e-6 && ds < 0.999999;
    float tScene = hasScene ? sceneDistance(u, ds) : 1e9;
    float tPlane = dirW.y < -1e-4 ? (floorY - cam.y) / dirW.y : -1.0;

    // What the pixel shows: the floor plane, or (with a LiDAR mesh) something standing in front of it.
    float3 P;
    float3 N = float3(0.0, 1.0, 0.0);
    bool onFloor = false;
    if (tPlane > 0.0 && tScene > tPlane - 0.10) {
        P = cam + dirW * tPlane;
        onFloor = true;
    } else if (hasScene) {
        P = cam + dirW * tScene;
        float dx = sceneDepth.read(uint2(min(float2(dpix) + float2(1.0, 0.0), dsize - 1.0)));
        float dy = sceneDepth.read(uint2(min(float2(dpix) + float2(0.0, 1.0), dsize - 1.0)));
        if (dx > 1e-6 && dy > 1e-6) {
            float2 ux = (float2(dpix) + float2(1.5, 0.5)) / dsize, uy = (float2(dpix) + float2(0.5, 1.5)) / dsize;
            float3 dvx = float3((ux.x * 2.0 - 1.0 + u.projInfo.z) / u.projInfo.x, (1.0 - ux.y * 2.0 + u.projInfo.w) / u.projInfo.y, -1.0);
            float3 dvy = float3((uy.x * 2.0 - 1.0 + u.projInfo.z) / u.projInfo.x, (1.0 - uy.y * 2.0 + u.projInfo.w) / u.projInfo.y, -1.0);
            float3 Px = cam + (u.invView * float4(dvx, 0.0)).xyz * sceneDistance(u, dx);
            float3 Py = cam + (u.invView * float4(dvy, 0.0)).xyz * sceneDistance(u, dy);
            float3 g = cross(Py - P, Px - P);
            if (dot(g, g) > 1e-12) {
                N = normalize(g);
                if (dot(N, cam - P) < 0.0) N = -N;
            }
        }
    } else {
        return lin;
    }

    float fade;
    float rnd = noise(in.position.xy);
    float3 ratio = receiverRatio(u, P, N, onFloor, rnd, shadowMaps, floorBake, fade);
    if (fade <= 0.0) return lin;
    float3 k = mix(float3(1.0), ratio, fade);

    // The character's reflection in the floor: Fresnel x glossiness, blurred by roughness.
    float4 m = float4(0.0);
    float wReflect = 0.0;
    if (onFloor && u.params.w > 0.001) {
        float rough = u.params.z;
        float gloss = saturate(1.0 - rough / 0.7);
        if (gloss > 0.001) {
            m = mirrorTex.sample(linearClamp, uv, level(rough * 7.0));
            if (m.a > 0.003) {
                float cosT = saturate(-normalize(dirW).y);
                float F = 0.04 + 0.96 * pow(1.0 - cosT, 5.0);
                wReflect = min(saturate(u.params.w * F * gloss * gloss) * saturate(m.a * 1.5), 0.9) * fade;
            }
        }
    }

    // Something real standing on the floor here (a foot, a chair leg, a bag): the shadow and the reflection belong
    // to the floor behind it, not to it. It takes the shadow of the floor point under it instead, fading with its
    // height, and it covers the reflection. Only looked up where there is a shadow or reflection to correct.
    bool affected = min(k.x, min(k.y, k.z)) < 0.996 || wReflect > 0.002;
    if (onFloor && affected && u.arInfo.z > 0.5) {
        RealSample real = realSample(u, uv, 1e9, arDepth, arConfidence, source);
        if (real.object > 0.01) {
            float3 Po = cam + dirW * real.objectDepth;
            float h = max(Po.y - floorY, 0.0);
            float fo;
            float3 ro = receiverRatio(u, float3(Po.x, floorY, Po.z), float3(0.0, 1.0, 0.0), true, rnd, shadowMaps, floorBake, fo);
            float3 ko = mix(float3(1.0), ro, fo * exp(-h / 0.25));
            k = mix(k, ko, real.object);
            wReflect *= 1.0 - real.object;
        }
    }
    if (u.misc.w > 1.5 && u.misc.w < 2.5) return mix(lin, k * 0.5, fade);   // debug: shadow ratio
    lin *= k;
    if (wReflect > 0.0) lin = mix(lin, m.rgb / m.a, wReflect);
    return lin;
}

fragment float4 screenFragment(ScreenOut in [[stage_in]],
                               constant FrameUniforms &u [[buffer(0)]],
                               texture2d<float> source [[texture(0)]],
                               depth2d<float> sceneDepth [[texture(1)]],
                               texture2d_array<float> shadowMaps [[texture(2)]],
                               texture2d<float> mirrorTex [[texture(3)]],
                               texture2d_array<float> floorBake [[texture(4)]],
                               texture2d<float> characterTex [[texture(5)]],
                               texture2d<float> arDepth [[texture(6)]],
                               texture2d<float> arConfidence [[texture(7)]]) {
    float2 uv = in.position.xy * u.targetSize.zw;
    float2 srcSize = float2(source.get_width(), source.get_height());
    float4 src = source.read(uint2(min(uv * srcSize, srcSize - 1.0)));
    // The character (anti-aliased, premultiplied by coverage, linear radiance x exposure).
    float2 csize = float2(characterTex.get_width(), characterTex.get_height());
    float4 chr = characterTex.read(uint2(min(uv * csize, csize - 1.0)));
    float3 lin = cameraLinear(src.rgb, u.params.y);
    float3 surface = surfaceLight(in, u, uv, lin, sceneDepth, shadowMaps, mirrorTex, floorBake, source, arDepth, arConfidence);
    if (u.misc.w > 2.5 && u.misc.w < 3.5) {
        // Debug: the LiDAR depth laid over the camera (near = warm, far = cool, 25 cm bands; dim = low confidence).
        // Its edges should sit on the real objects' edges.
        RealSample real = realSample(u, uv, 1e9, arDepth, arConfidence, source);
        if (real.nearest > 0.0) {
            float tn = saturate(real.nearest / 4.0);
            float3 heat = mix(float3(1.0, 0.25, 0.05), float3(0.05, 0.35, 1.0), tn);
            heat *= 0.75 + 0.25 * step(0.5, fract(real.nearest * 4.0));
            heat *= 0.45 + 0.275 * real.confidence;
            surface = mix(surface, heat * 0.5, 0.6);
            surface = mix(surface, float3(0.6), 0.5 * real.object);
        }
    }
    // Camera look for the character: the saturation the phone gives real colours, and its black level.
    float chrLum = dot(chr.rgb, float3(0.2126, 0.7152, 0.0722));
    float3 chrRGB = max(mix(float3(chrLum), chr.rgb, u.depthInfo.w), float3(0.0)) + u.depthInfo.z * chr.a;
    float3 outLin = surface * (1.0 - chr.a) + chrRGB;
    float3 enc = pow(saturate(outLin), float3(1.0 / 2.2));
    // Sensor-like grain on the character, so it isn't cleaner than the footage around it.
    float g = noise(in.position.xy + float2(u.bake.w * 37.0, u.bake.w * 17.0)) - 0.5;
    enc += g * u.bake.z * chr.a * (0.4 + 0.6 * (1.0 - enc));
    enc = saturate(enc);
    return float4(u.params.y > 0.5 ? srgbToLinear(enc) : enc, src.a);
}

/// Plain copy, for frames with no character.
fragment float4 copyFragment(ScreenOut in [[stage_in]], texture2d<float> source [[texture(0)]]) {
    return source.read(uint2(in.position.xy));
}

// MARK: ray-traced bake (compute)
//
// Run once whenever the character, its placement or the lights change. For points on the character (its vertices)
// and on the floor around it, rays against the character's triangles measure:
//   - the part of the fill light the body blocks, as 9 spherical-harmonic values ("occlusion transfer"): the
//     integral over the hemisphere of Y_i(w) x cos x (1 if blocked), by cosine-weighted sampling;
//   - the visible fraction of each light's disc (area-light soft shadows).
// Everything is in character space, so turning or scaling the character needs no new transfer, only new lights.

struct BakeUniforms {
    float4 params;        // floor half-size, light count, fill samples, light samples
    float4 lightPos[4];   // xyz: position (local) or unit direction to the light (distant), w: 1 = local
    float4 lightSize[4];  // x: radius of the source in metres (local) or tan of its angular radius (distant)
};

struct BakeResult {
    float4 o0;
    float4 o1;
    float4 o2;
    float4 vis;
};

static uint hash32(uint x) {
    x ^= x >> 16; x *= 0x7feb352dU; x ^= x >> 15; x *= 0x846ca68bU; x ^= x >> 16;
    return x;
}

static void tangentFrame(float3 n, thread float3 &t, thread float3 &b) {
    float3 a = abs(n.y) < 0.99 ? float3(0.0, 1.0, 0.0) : float3(1.0, 0.0, 0.0);
    t = normalize(cross(a, n));
    b = cross(n, t);
}

static bool blocked(primitive_acceleration_structure accel, float3 origin, float3 direction, float maxDistance) {
    ray r;
    r.origin = origin;
    r.direction = direction;
    r.min_distance = 0.0;
    r.max_distance = maxDistance;
    intersector<triangle_data> isect;
    isect.accept_any_intersection(true);
    intersection_result<triangle_data> hit = isect.intersect(r, accel);
    return hit.type != intersection_type::none;
}

static BakeResult bakePoint(float3 P, float3 n, uint seed, primitive_acceleration_structure accel, constant BakeUniforms &u) {
    float3 t, b;
    tangentFrame(n, t, b);
    float2 rot = float2(float(hash32(seed)), float(hash32(seed ^ 0x9e3779b9U))) * 2.3283064365386963e-10;

    // Fill light: cosine-weighted directions over the hemisphere.
    int nf = max(1, int(u.params.z));
    float o0 = 0.0, o1 = 0.0, o2 = 0.0, o3 = 0.0, o4 = 0.0, o5 = 0.0, o6 = 0.0, o7 = 0.0, o8 = 0.0;
    for (int i = 0; i < nf; i++) {
        float2 h = fract(float2((float(i) + 0.5) / float(nf), float(reverse_bits(uint(i))) * 2.3283064365386963e-10) + rot);
        float rr = sqrt(h.x);
        float phi = 6.2831853 * h.y;
        float3 d = normalize(t * (rr * cos(phi)) + b * (rr * sin(phi)) + n * sqrt(max(0.0, 1.0 - h.x)));
        if (blocked(accel, P, d, 50.0)) {
            float x = d.x, y = d.y, z = d.z;
            o0 += 0.282095;
            o1 += 0.488603 * y; o2 += 0.488603 * z; o3 += 0.488603 * x;
            o4 += 1.092548 * x * y; o5 += 1.092548 * y * z; o6 += 0.315392 * (3.0 * z * z - 1.0);
            o7 += 1.092548 * x * z; o8 += 0.546274 * (x * x - y * y);
        }
    }
    float w = 3.14159265 / float(nf);

    // Lights: visible fraction of each source's disc, among the directions above this surface.
    int nl = max(1, int(u.params.w));
    int lightCount = min(4, int(u.params.y));
    float4 vis = float4(1.0);
    for (int k = 0; k < lightCount; k++) {
        bool local = u.lightPos[k].w > 0.5;
        float3 axis = local ? normalize(u.lightPos[k].xyz - P) : u.lightPos[k].xyz;
        float3 lt, lb;
        tangentFrame(axis, lt, lb);
        float2 rot2 = float2(float(hash32(seed + 0x51ed27U * uint(k + 1))), float(hash32(seed ^ (0x2545f491U * uint(k + 1))))) * 2.3283064365386963e-10;
        float hits = 0.0, count = 0.0;
        for (int i = 0; i < nl; i++) {
            float2 h = fract(float2((float(i) + 0.5) / float(nl), float(reverse_bits(uint(i))) * 2.3283064365386963e-10) + rot2);
            float rr = sqrt(h.x);
            float phi = 6.2831853 * h.y;
            float3 disc = (lt * cos(phi) + lb * sin(phi)) * rr;
            float3 d;
            float maxT = 50.0;
            if (local) {
                float3 q = u.lightPos[k].xyz + disc * u.lightSize[k].x;
                d = q - P;
                maxT = max(length(d) - 0.01, 0.0);
                d = normalize(d);
            } else {
                d = normalize(axis + disc * u.lightSize[k].x);
            }
            if (dot(d, n) <= 0.0) continue;
            count += 1.0;
            if (blocked(accel, P, d, maxT)) hits += 1.0;
        }
        vis[k] = count > 0.5 ? 1.0 - hits / count : 1.0;
    }

    BakeResult r;
    r.o0 = float4(o0, o1, o2, o3) * w;
    r.o1 = float4(o4, o5, o6, o7) * w;
    r.o2 = float4(o8 * w, 0.0, 0.0, 0.0);
    r.vis = vis;
    return r;
}

/// The floor around the character: a square of half-size params.x on the plane y = 0 (character space).
kernel void bakeFloor(texture2d_array<float, access::write> result [[texture(0)]],
                      primitive_acceleration_structure accel [[buffer(0)]],
                      constant BakeUniforms &u [[buffer(1)]],
                      uint2 gid [[thread_position_in_grid]]) {
    uint n = result.get_width();
    if (gid.x >= n || gid.y >= result.get_height()) return;
    float S = u.params.x;
    float2 xz = ((float2(gid) + 0.5) / float(n) * 2.0 - 1.0) * S;
    BakeResult r = bakePoint(float3(xz.x, 0.0015, xz.y), float3(0.0, 1.0, 0.0), gid.y * n + gid.x, accel, u);
    result.write(r.o0, gid, 0);
    result.write(r.o1, gid, 1);
    result.write(r.o2, gid, 2);
    result.write(r.vis, gid, 3);
}

/// The character's own vertices. `vertices`: position and normal (2 x float4) per vertex, character space.
/// `result`: 4 x float4 per vertex (the layout of vertex attributes 4-7).
kernel void bakeVertices(const device float4 *vertices [[buffer(2)]],
                         device float4 *result [[buffer(3)]],
                         primitive_acceleration_structure accel [[buffer(0)]],
                         constant BakeUniforms &u [[buffer(1)]],
                         uint vid [[thread_position_in_grid]]) {
    float3 P = vertices[vid * 2].xyz;
    float3 n = normalize(vertices[vid * 2 + 1].xyz);
    BakeResult r = bakePoint(P + n * 0.0025, n, vid * 7919U + 13U, accel, u);
    result[vid * 4] = r.o0;
    result[vid * 4 + 1] = r.o1;
    result[vid * 4 + 2] = r.o2;
    result[vid * 4 + 3] = r.vis;
}
