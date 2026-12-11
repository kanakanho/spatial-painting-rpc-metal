//
//  Shaders.metal
//  SpatialPaintingMetal
//
//  左右の目を vertex amplification で 1 パスで描く。
//

#include <metal_stdlib>
using namespace metal;

struct MeshVertex {
    float4 position;
    float4 normal;
};

struct StrokeVertex {
    float4 positionRadius;  // xyz: 位置, w: 半径
    float4 tangent;
};

struct DrawUniforms {
    float4x4 model;
    float4x4 normalMatrix;
    float4 color;
    float4 params;  // x: metallic, y: unlit
};

struct InstanceData {
    float4x4 model;
    float4 color;
    float4 params;
};

struct ViewUniforms {
    float4x4 viewProjection[2];
    float4 cameraPosition[2];
};

struct VertexOut {
    float4 position [[position]];
    float3 worldPosition;
    float3 normal;
    // ストロークの帯用: 帯の横方向と視線方向、帯の中での位置 (-1...1)
    float3 sideDirection;
    float3 viewDirection;
    float side;
    float isStroke [[flat]];
    uint eye [[flat]];
    float4 color [[flat]];
    float4 params [[flat]];  // x: metallic, y: unlit
};

/// 球・箱のインスタンス描画用（1 インスタンス = DrawUniforms 1 個）
static VertexOut meshVertexCommon(MeshVertex v, ushort amp, constant ViewUniforms &view,
                                  float4x4 model, float3 normal, float4 color, float4 params) {
    float4 world = model * float4(v.position.xyz, 1.0);
    VertexOut out;
    out.position = view.viewProjection[amp] * world;
    out.worldPosition = world.xyz;
    out.normal = normalize(normal + 1e-6);
    out.sideDirection = float3(0);
    out.viewDirection = float3(0);
    out.side = 0;
    out.isStroke = 0;
    out.eye = amp;
    out.color = color;
    out.params = params;
    return out;
}

vertex VertexOut meshVertex(uint vid [[vertex_id]],
                            ushort amp [[amplification_id]],
                            const device MeshVertex *vertices [[buffer(0)]],
                            constant ViewUniforms &view [[buffer(1)]],
                            constant DrawUniforms &draw [[buffer(2)]]) {
    MeshVertex v = vertices[vid];
    float3 n = (draw.normalMatrix * float4(v.normal.xyz, 0.0)).xyz;
    return meshVertexCommon(v, amp, view, draw.model, n, draw.color, draw.params);
}

/// 同じ形（球・箱）をまとめて 1 回の描画命令で描く。
/// 球・箱は等方的な拡大か光を当てない線なので、法線はモデル行列でそのまま回す。
vertex VertexOut meshInstancedVertex(uint vid [[vertex_id]],
                                     uint iid [[instance_id]],
                                     ushort amp [[amplification_id]],
                                     const device MeshVertex *vertices [[buffer(0)]],
                                     constant ViewUniforms &view [[buffer(1)]],
                                     const device InstanceData *instances [[buffer(4)]]) {
    MeshVertex v = vertices[vid];
    InstanceData d = instances[iid];
    float3 n = (d.model * float4(v.normal.xyz, 0.0)).xyz;
    return meshVertexCommon(v, amp, view, d.model, n, d.color, d.params);
}

struct StrokeInfo {
    float4x4 model;
    float4 color;
    uint4 points;        // x: 開始位置, y: 点の数, z: 不透明なら 1
    uint4 controlStart;  // ControlCategory の順
    uint4 controlCount;
    uint4 segments;      // x: ベジェ区間の開始位置, y: 区間の数, z: 最大半径（float のビット列）
};

/// ベジェ曲線の 1 区間（p0.w にストロークの番号）
struct BezierSegment {
    float4 p0;
    float4 p1;
    float4 p2;
    float4 p3;
};

/// ベジェ 1 区間を何点に分けるか（BezierStroke.curveResolution と同じ）
constant uint bezierResolution = 16;

struct PassParams {
    uint mode;       // 0: 不透明なストロークだけ, 1: すべて
    uint slotCount;
    uint category;   // 制御点の種類
    uint padding;
};

/// 描かない頂点（3 頂点とも同じ位置なので三角形が消える）
static VertexOut discardedVertex(ushort amp) {
    VertexOut out;
    out.position = float4(0, 0, -1, 1);
    out.worldPosition = float3(0);
    out.normal = float3(0, 1, 0);
    out.sideDirection = float3(0);
    out.viewDirection = float3(0);
    out.side = 0;
    out.isStroke = 0;
    out.eye = amp;
    out.color = float4(0);
    out.params = float4(0);
    return out;
}

/// 帯の 1 頂点（位置・半径・接線はローカル座標）
static VertexOut ribbonVertex(float3 localCenter, float localRadius, float3 localTangent, float side,
                              StrokeInfo info, constant ViewUniforms &view, ushort amp) {
    float3 center = (info.model * float4(localCenter, 1.0)).xyz;
    float scale = length(info.model[0].xyz);
    float radius = localRadius * scale;
    float3 tangent = (info.model * float4(localTangent, 0.0)).xyz;
    float3 toCamera = normalize(view.cameraPosition[amp].xyz - center);

    float3 sideDir = cross(tangent, toCamera);
    if (length(sideDir) < 1e-6) {
        sideDir = cross(float3(0, 1, 0), toCamera);
    }
    sideDir = normalize(sideDir);

    float3 world = center + sideDir * radius * side;
    VertexOut out;
    out.position = view.viewProjection[amp] * float4(world, 1.0);
    out.worldPosition = world;
    out.normal = toCamera;
    out.sideDirection = sideDir;
    out.viewDirection = toCamera;
    out.side = side;
    out.isStroke = 1;
    out.eye = amp;
    out.color = info.color;
    out.params = float4(0);
    return out;
}

/// ベジェ編集の制御点は、ストロークや部屋の物に隠れないよう手前に重ねる。
/// 深度（逆Z: 手前ほど 1）を [controlDepthMin, 1] に詰めて、どの物より手前にしつつ、
/// 制御点どうしの前後関係は保つ
constant float controlDepthMin = 0.9;

static float overlayDepth(float ndcDepth) {
    return controlDepthMin + (1.0 - controlDepthMin) * ndcDepth;
}

static float4 overlayClip(float4 clip) {
    clip.z = overlayDepth(clip.z / clip.w) * clip.w;
    return clip;
}

/// ストロークを視線に向いた帯として描く。
/// 全ストロークの点は 1 つの大きなバッファに並んでいて、点 p と p+1 の間の四角形（三角形 2 枚 = 6 頂点）を描く。
/// 点が持つストローク番号の表で、今のストロークの範囲に入っているかを確かめる
/// （手放した古い領域や、ストロークの境目は描かない）。
vertex VertexOut strokeVertex(uint vid [[vertex_id]],
                              ushort amp [[amplification_id]],
                              const device StrokeVertex *points [[buffer(0)]],
                              constant ViewUniforms &view [[buffer(1)]],
                              const device StrokeInfo *strokes [[buffer(5)]],
                              constant PassParams &pass [[buffer(6)]]) {
    uint p = vid / 6;
    uint corner = vid % 6;
    uint slot = as_type<uint>(points[p].tangent.w);
    if (slot >= pass.slotCount) { return discardedVertex(amp); }
    StrokeInfo info = strokes[slot];
    if (p < info.points.x || p + 1 >= info.points.x + info.points.y || (pass.mode == 0 && info.points.z == 0)) {
        return discardedVertex(amp);
    }
    // 四角形の角: 0 (p,-) 1 (p,+) 2 (p+1,-) / 3 (p+1,-) 4 (p,+) 5 (p+1,+)
    uint q = p + ((corner == 2 || corner == 3 || corner == 5) ? 1 : 0);
    float side = (corner == 1 || corner == 4 || corner == 5) ? 1.0 : -1.0;
    StrokeVertex v = points[q];
    return ribbonVertex(v.positionRadius.xyz, v.positionRadius.w, v.tangent.xyz, side, info, view, amp);
}

/// 区間の t での点
static float3 bezierPoint(BezierSegment b, float t) {
    float u = 1.0 - t;
    return u * u * u * b.p0.xyz + 3.0 * u * u * t * b.p1.xyz + 3.0 * u * t * t * b.p2.xyz + t * t * t * b.p3.xyz;
}

/// ストローク全体で i 番目の点（区間ごとに bezierResolution 点。区間の境目の点は共有する）
static float3 curveSample(const device BezierSegment *segments, uint start, uint count, int i) {
    uint steps = bezierResolution - 1;
    uint last = count * steps;
    uint j = uint(clamp(i, 0, int(last)));
    uint seg = min(j / steps, count - 1);
    float t = float(j - seg * steps) / float(steps);
    return bezierPoint(segments[start + seg], t);
}

/// ベジェのストロークを、制御点から曲線を復元しながら帯として描く。
/// 1 インスタンス = 1 区間で、区間内の bezierResolution - 1 個の四角形（6 頂点ずつ）を描く。
/// 太さと接線は CPU で点にしていたときと同じ式（前の点との距離で細くし、前後の点の差を接線にする）
vertex VertexOut bezierStrokeVertex(uint vid [[vertex_id]],
                                    uint iid [[instance_id]],
                                    ushort amp [[amplification_id]],
                                    constant ViewUniforms &view [[buffer(1)]],
                                    const device StrokeInfo *strokes [[buffer(5)]],
                                    constant PassParams &pass [[buffer(6)]],
                                    const device BezierSegment *segments [[buffer(8)]]) {
    uint slot = as_type<uint>(segments[iid].p0.w);
    if (slot >= pass.slotCount) { return discardedVertex(amp); }
    StrokeInfo info = strokes[slot];
    uint start = info.segments.x;
    uint count = info.segments.y;
    if (iid < start || iid >= start + count || (pass.mode == 0 && info.points.z == 0)) {
        return discardedVertex(amp);
    }
    uint quad = vid / 6;
    uint corner = vid % 6;
    // 四角形の角: 0 (q,-) 1 (q,+) 2 (q+1,-) / 3 (q+1,-) 4 (q,+) 5 (q+1,+)
    uint q = quad + ((corner == 2 || corner == 3 || corner == 5) ? 1 : 0);
    float side = (corner == 1 || corner == 4 || corner == 5) ? 1.0 : -1.0;
    int i = int((iid - start) * (bezierResolution - 1) + q);

    float3 p = curveSample(segments, start, count, i);
    float3 prev = curveSample(segments, start, count, i - 1);
    float3 next = curveSample(segments, start, count, i + 1);
    float maxRadius = as_type<float>(info.segments.z);
    float radius = 0.0;
    if (i > 0) {
        float len = length(p - prev);
        radius = len > 0.0 ? maxRadius * pow(clamp(maxRadius / len, 0.0, 1.0), 0.3) : maxRadius;
    }
    float3 tangent = next - prev;
    tangent = length(tangent) < 1e-7 ? float3(1, 0, 0) : normalize(tangent);
    return ribbonVertex(p, radius, tangent, side, info, view, amp);
}


struct ControlInstance {
    float4 centerSize;  // xyz: 中心, w: 大きさ（線なら太さ）
    float4 axisStyle;   // xyz: 線の向きと長さ, w: 色番号・フラグ・ストローク番号（uint のビット列）
};

/// ベジェ編集の制御点（端点の箱・ハンドルの球・ハンドルの線）。
/// 1 種類ごとに全ストローク分を 1 回の描画命令で描く。
vertex VertexOut controlVertex(uint vid [[vertex_id]],
                               uint iid [[instance_id]],
                               ushort amp [[amplification_id]],
                               const device MeshVertex *vertices [[buffer(0)]],
                               constant ViewUniforms &view [[buffer(1)]],
                               const device ControlInstance *instances [[buffer(4)]],
                               const device StrokeInfo *strokes [[buffer(5)]],
                               constant PassParams &pass [[buffer(6)]],
                               constant float4 *palette [[buffer(7)]]) {
    ControlInstance c = instances[iid];
    uint style = as_type<uint>(c.axisStyle.w);
    uint slot = style >> 16;
    if (slot >= pass.slotCount) { return discardedVertex(amp); }
    StrokeInfo info = strokes[slot];
    uint start = info.controlStart[pass.category];
    if (iid < start || iid >= start + info.controlCount[pass.category]) { return discardedVertex(amp); }

    MeshVertex v = vertices[vid];
    float3 axis = c.axisStyle.xyz;
    float size = c.centerSize.w;
    float3 world;
    float3 normal;
    float len = length(axis);
    if (len > 0) {
        // 線: 太さ size、長さ len の細い箱を axis の向きに置く
        float3 z = axis / len;
        float3 up = abs(z.y) < 0.99 ? float3(0, 1, 0) : float3(1, 0, 0);
        float3 x = normalize(cross(up, z));
        float3 y = cross(z, x);
        world = c.centerSize.xyz + x * (v.position.x * size) + y * (v.position.y * size) + z * (v.position.z * len);
        normal = x * v.normal.x + y * v.normal.y + z * v.normal.z;
    } else {
        world = c.centerSize.xyz + v.position.xyz * size;
        normal = v.normal.xyz;
    }
    float4 params = float4((style >> 8) & 1, (style >> 9) & 1, 0, 0);
    VertexOut out = meshVertexCommon(v, amp, view, float4x4(float4(1, 0, 0, 0), float4(0, 1, 0, 0), float4(0, 0, 1, 0), float4(world - v.position.xyz, 1)),
                                     normal, palette[style & 0xFF], params);
    out.position = overlayClip(out.position);
    return out;
}

// MARK: - 部屋の光（環境プローブ → 球面調和関数）

struct EnvironmentSHParams {
    float4x4 originFromProbe;
    float exposure;
    float3 padding;
};

/// 球面調和関数 L2 の基底（9 個）
static void shBasis(float3 d, thread float *y) {
    y[0] = 0.282095;
    y[1] = 0.488603 * d.y;
    y[2] = 0.488603 * d.z;
    y[3] = 0.488603 * d.x;
    y[4] = 1.092548 * d.x * d.y;
    y[5] = 1.092548 * d.y * d.z;
    y[6] = 0.315392 * (3.0 * d.z * d.z - 1.0);
    y[7] = 1.092548 * d.x * d.z;
    y[8] = 0.546274 * (d.x * d.x - d.y * d.y);
}

/// キューブマップを球面調和関数に射影し、拡散反射の放射照度（/π 済み）の係数として書き出す。
/// プローブが更新されたときだけ 1 スレッドで実行する（6 面 × 16 × 16 サンプル）。
kernel void projectEnvironmentSH(texturecube<float> env [[texture(0)]],
                                 sampler smp [[sampler(0)]],
                                 constant EnvironmentSHParams &params [[buffer(0)]],
                                 device float4 *outSH [[buffer(1)]]) {
    const int N = 16;
    float3 sh[9];
    for (int i = 0; i < 9; i++) { sh[i] = float3(0); }
    float weightSum = 0;
    float lod = clamp(log2(float(env.get_width()) / float(N)), 0.0, float(env.get_num_mip_levels() - 1));

    for (int face = 0; face < 6; face++) {
        for (int j = 0; j < N; j++) {
            for (int i = 0; i < N; i++) {
                float u = (float(i) + 0.5) / float(N) * 2.0 - 1.0;
                float v = (float(j) + 0.5) / float(N) * 2.0 - 1.0;
                float3 d;
                switch (face) {
                    case 0: d = float3(1, -v, -u); break;
                    case 1: d = float3(-1, -v, u); break;
                    case 2: d = float3(u, 1, v); break;
                    case 3: d = float3(u, -1, -v); break;
                    case 4: d = float3(u, -v, 1); break;
                    default: d = float3(-u, -v, -1); break;
                }
                float tmp = 1.0 + u * u + v * v;
                float w = 4.0 / (tmp * sqrt(tmp));  // 立体角（定数倍は最後に正規化）
                d = normalize(d);
                float3 radiance = env.sample(smp, d, level(lod)).rgb;
                float3 world = normalize((params.originFromProbe * float4(d, 0.0)).xyz);
                float y[9];
                shBasis(world, y);
                for (int k = 0; k < 9; k++) { sh[k] += radiance * y[k] * w; }
                weightSum += w;
            }
        }
    }
    // 立体角の合計を 4π に合わせ、コサインローブで畳み込んで /π する（A0 = π, A1 = 2π/3, A2 = π/4）
    float norm = 4.0 * M_PI_F / max(weightSum, 1e-6);
    float band[9] = { 1.0, 2.0 / 3.0, 2.0 / 3.0, 2.0 / 3.0, 0.25, 0.25, 0.25, 0.25, 0.25 };
    for (int k = 0; k < 9; k++) {
        outSH[k] = float4(sh[k] * norm * band[k], 0.0);
    }
    outSH[9] = float4(1.0, params.exposure, 0.0, 0.0);
}

/// 法線方向から届く拡散光（albedo に掛ければ出力の色になる）
static float3 evalSH(const device float4 *sh, float3 n) {
    float y[9];
    shBasis(n, y);
    float3 e = float3(0);
    for (int k = 0; k < 9; k++) { e += sh[k].rgb * y[k]; }
    return max(e, 0.0);
}

/// 法線 n の面の色（部屋の光または固定のライト + 金属のハイライト）。premultiplied で返す
static float4 shade(float3 n, float3 worldPosition, uint eye, float4 color4, float4 params,
                    constant ViewUniforms &view, const device float4 *environmentSH) {
    float3 V = normalize(view.cameraPosition[eye].xyz - worldPosition);
    float3 color;
    float3 L;
    float3 specularLight;
    if (environmentSH[9].x > 0.5) {
        // 部屋の明るさ・色に合わせる
        float exposure = environmentSH[9].y;
        float3 irradiance = evalSH(environmentSH, n) * exposure;
        color = color4.rgb * max(irradiance, float3(0.02));
        // ハイライトは部屋でいちばん明るい方向から（L1 の係数の向き）
        float3 lum = float3(0.2126, 0.7152, 0.0722);
        float3 dominant = float3(dot(environmentSH[3].rgb, lum), dot(environmentSH[1].rgb, lum), dot(environmentSH[2].rgb, lum));
        L = length(dominant) > 1e-5 ? normalize(dominant) : float3(0, 1, 0);
        specularLight = evalSH(environmentSH, L) * exposure;
    } else {
        // 環境プローブがないとき（シミュレーターなど）は固定のライト
        L = normalize(float3(0.3, 1.0, 0.4));
        float3 L2 = normalize(float3(-0.4, 0.3, -0.6));
        float diffuse = max(dot(n, L), 0.0) * 0.55 + max(dot(n, L2), 0.0) * 0.2 + 0.35;
        color = color4.rgb * diffuse;
        specularLight = float3(1.0);
    }
    if (params.x > 0.5) {
        float3 H = normalize(L + V);
        float spec = pow(max(dot(n, H), 0.0), 40.0);
        color = color * 0.8 + spec * 0.6 * specularLight;
    }
    return float4(color * color4.a, color4.a);  // premultiplied
}


fragment float4 litFragment(VertexOut in [[stage_in]],
                            constant ViewUniforms &view [[buffer(1)]],
                            const device float4 *environmentSH [[buffer(3)]]) {
    if (in.params.y > 0.5) {
        return float4(in.color.rgb * in.color.a, in.color.a);  // premultiplied
    }
    float3 n;
    if (in.isStroke > 0.5) {
        // 帯の横位置から円柱の法線を復元して、丸い線に見せる
        float s = clamp(in.side, -1.0, 1.0);
        n = normalize(normalize(in.sideDirection) * s + normalize(in.viewDirection) * sqrt(max(1.0 - s * s, 0.0)));
    } else {
        n = normalize(in.normal);
    }
    return shade(n, in.worldPosition, in.eye, in.color, in.params, view, environmentSH);
}

// MARK: - ベジェ編集のハンドルの球（インポスター）

/// 球を 2 枚の三角形（視線に向けた四角形）で描き、フラグメントで光線と球の交点から形・法線・深度を求める。
/// 本物の球のメッシュ（数百枚の三角形）を何万個も描くより GPU がずっと軽い。
struct ImpostorOut {
    float4 position [[position]];
    float3 worldPosition;
    float3 center [[flat]];
    float radius [[flat]];
    uint eye [[flat]];
    float4 color [[flat]];
    float4 params [[flat]];
};

vertex ImpostorOut controlSphereVertex(uint vid [[vertex_id]],
                                       uint iid [[instance_id]],
                                       ushort amp [[amplification_id]],
                                       constant ViewUniforms &view [[buffer(1)]],
                                       const device ControlInstance *instances [[buffer(4)]],
                                       const device StrokeInfo *strokes [[buffer(5)]],
                                       constant PassParams &pass [[buffer(6)]],
                                       constant float4 *palette [[buffer(7)]]) {
    ImpostorOut out;
    out.position = float4(0, 0, -1, 1);
    out.worldPosition = float3(0);
    out.center = float3(0);
    out.radius = 0;
    out.eye = amp;
    out.color = float4(0);
    out.params = float4(0);

    ControlInstance c = instances[iid];
    uint style = as_type<uint>(c.axisStyle.w);
    uint slot = style >> 16;
    if (slot >= pass.slotCount) { return out; }
    StrokeInfo info = strokes[slot];
    uint start = info.controlStart[pass.category];
    if (iid < start || iid >= start + info.controlCount[pass.category]) { return out; }

    float3 center = c.centerSize.xyz;
    float radius = c.centerSize.w;
    float3 toCamera = view.cameraPosition[amp].xyz - center;
    float dist = length(toCamera);
    if (dist <= radius * 1.01) { return out; }  // 球の中に目がある
    float3 forward = toCamera / dist;
    float3 up0 = abs(forward.y) < 0.99 ? float3(0, 1, 0) : float3(1, 0, 0);
    float3 right = normalize(cross(up0, forward));
    float3 up = cross(forward, right);
    // 透視で見える輪郭が四角形からはみ出さないよう少し大きくする
    float extent = radius * dist / sqrt(dist * dist - radius * radius);
    float2 corner = float2((vid & 1) ? 1.0 : -1.0, (vid & 2) ? 1.0 : -1.0);
    float3 world = center + (right * corner.x + up * corner.y) * extent;

    out.position = overlayClip(view.viewProjection[amp] * float4(world, 1.0));
    out.worldPosition = world;
    out.center = center;
    out.radius = radius;
    out.color = palette[style & 0xFF];
    out.params = float4((style >> 8) & 1, (style >> 9) & 1, 0, 0);
    return out;
}

struct ImpostorFragmentOut {
    float4 color [[color(0)]];
    float depth [[depth(any)]];
};

fragment ImpostorFragmentOut sphereImpostorFragment(ImpostorOut in [[stage_in]],
                                                    constant ViewUniforms &view [[buffer(1)]],
                                                    const device float4 *environmentSH [[buffer(3)]]) {
    float3 origin = view.cameraPosition[in.eye].xyz;
    float3 dir = normalize(in.worldPosition - origin);
    float3 oc = origin - in.center;
    float b = dot(oc, dir);
    float c = dot(oc, oc) - in.radius * in.radius;
    float h = b * b - c;
    if (h < 0) { discard_fragment(); }
    float t = -b - sqrt(h);
    float3 hit = origin + dir * t;
    float3 n = normalize(hit - in.center);
    float4 clip = view.viewProjection[in.eye] * float4(hit, 1.0);

    ImpostorFragmentOut out;
    out.depth = overlayDepth(clip.z / clip.w);
    out.color = shade(n, hit, in.eye, in.color, in.params, view, environmentSH);
    return out;
}
