import Foundation
import simd

// MARK: - Probe analysis (light sources + floor material)

/// Finds the light sources in a merged probe panorama and estimates the floor's material from the same radiance.
/// All values are in probe units: linear pixel value of the 0 EV bracket at the probe's locked exposure.
enum SceneLightAnalysis {
    struct Source {
        /// Unit vector from the probe toward the light.
        var direction: simd_float3
        /// Irradiance (rgb) on a surface at the probe that faces the light: sum of radiance x solid angle.
        var irradiance: simd_float3
        var solidAngle: Float
        /// Brightest pixel of the source (probe units).
        var peak: Float
    }

    struct Result {
        var json: [String: Any]
        var sources: [Source]
        /// Pixels that belong to a found light (dilated by one pixel). The renderer treats them as black in the
        /// fill light, because their energy is carried by the explicit lights instead.
        var mask: [Bool]
    }

    /// Equirect pixel centre -> world direction (ARKit world, same mapping as ProbeHDRIProcessor.project).
    static func direction(x: Int, y: Int, width: Int, height: Int) -> simd_float3 {
        let lon = ((Float(x) + 0.5) / Float(width) - 0.5) * 2 * .pi
        let lat = (0.5 - (Float(y) + 0.5) / Float(height)) * .pi
        return simd_float3(cos(lat) * sin(lon), sin(lat), -cos(lat) * cos(lon))
    }

    static func pixel(for d: simd_float3, width: Int, height: Int) -> (x: Int, y: Int) {
        let n = simd_normalize(d)
        let lon = atan2(n.x, -n.z), lat = asin(max(-1, min(1, n.y)))
        let x = (Int((lon / (2 * .pi) + 0.5) * Float(width)) % width + width) % width
        let y = max(0, min(height - 1, Int((0.5 - lat / .pi) * Float(height))))
        return (x, y)
    }

    static func analyze(width: Int, height: Int, accum: [Double], weights: [Double]) -> Result {
        let n = width * height
        var rgb = [Float](repeating: 0, count: n * 3)
        for p in 0..<n {
            let w = max(weights[p], 1e-8)
            for c in 0..<3 { rgb[p * 3 + c] = Float(max(0, accum[p * 3 + c] / w)) }
        }
        return analyze(width: width, height: height, rgb: rgb)
    }

    /// `rgb`: 3 floats per pixel, top row first.
    static func analyze(width: Int, height: Int, rgb rad: [Float]) -> Result {
        let n = width * height
        var lum = [Float](repeating: 0, count: n)
        var dOmega = [Float](repeating: 0, count: height)
        var latOf = [Float](repeating: 0, count: height)
        for y in 0..<height {
            let lat = (0.5 - (Float(y) + 0.5) / Float(height)) * .pi
            latOf[y] = lat
            dOmega[y] = (2 * .pi / Float(width)) * (.pi / Float(height)) * cos(lat)
        }
        for p in 0..<n {
            lum[p] = 0.2126 * rad[p * 3] + 0.7152 * rad[p * 3 + 1] + 0.0722 * rad[p * 3 + 2]
        }

        // Light sources: pixels well above the room's typical radiance, grouped into connected blobs.
        // (Solid-angle-weighted median, so the stretched rows near the poles don't dominate.)
        var order = Array(0..<n)
        order.sort { lum[$0] < lum[$1] }
        var half: Float = 0
        for y in 0..<height { half += dOmega[y] * Float(width) }
        half *= 0.5
        var run: Float = 0
        var median: Float = 0
        for p in order {
            run += dOmega[p / width]
            if run >= half { median = lum[p]; break }
        }
        let threshold = max(median * 6, 1e-5)
        var total: Float = 0
        for p in 0..<n { total += lum[p] * dOmega[p / width] }

        struct Blob { var pixels: [Int] = []; var e = simd_float3(0, 0, 0); var eLum: Float = 0; var dirSum = simd_float3(0, 0, 0); var omega: Float = 0; var peak: Float = 0 }
        var label = [Int](repeating: -1, count: n)
        var blobs: [Blob] = []
        for start in 0..<n where lum[start] > threshold && label[start] < 0 {
            var b = Blob()
            var stack = [start]
            label[start] = blobs.count
            while let p = stack.popLast() {
                let x = p % width, y = p / width
                let dO = dOmega[y]
                b.pixels.append(p)
                b.e += simd_float3(rad[p * 3], rad[p * 3 + 1], rad[p * 3 + 2]) * dO
                b.eLum += lum[p] * dO
                b.dirSum += direction(x: x, y: y, width: width, height: height) * lum[p] * dO
                b.omega += dO
                b.peak = max(b.peak, lum[p])
                for oy in -1...1 { for ox in -1...1 where ox != 0 || oy != 0 {
                    let yy = y + oy
                    guard yy >= 0 && yy < height else { continue }
                    let q = yy * width + (x + ox + width) % width
                    if lum[q] > threshold && label[q] < 0 { label[q] = blobs.count; stack.append(q) }
                } }
            }
            blobs.append(b)
        }
        // Keep the sources that matter: at least 3% of all the light arriving at the probe, at most four.
        let kept = blobs.filter { total > 0 && $0.eLum >= 0.03 * total && simd_length($0.dirSum) > 0 }
            .sorted { $0.eLum > $1.eLum }
            .prefix(4)

        var mask = [Bool](repeating: false, count: n)
        for b in kept { for p in b.pixels {
            let x = p % width, y = p / width
            for oy in -1...1 { for ox in -1...1 {
                let yy = y + oy
                if yy >= 0 && yy < height { mask[yy * width + (x + ox + width) % width] = true }
            } }
        } }

        let sources = kept.map { Source(direction: simd_normalize($0.dirSum), irradiance: $0.e, solidAngle: $0.omega, peak: $0.peak) }
        let lights: [[String: Any]] = kept.map { b in
            let d = simd_normalize(b.dirSum)
            return [
                "dir": [d.x, d.y, d.z],
                "irradiance_rgb": [b.e.x, b.e.y, b.e.z],
                "irradiance": b.eLum,
                "solid_angle_sr": b.omega,
                "radiance_rgb": [b.e.x / b.omega, b.e.y / b.omega, b.e.z / b.omega],
                "peak": b.peak,
                "share": b.eLum / max(total, 1e-9),
            ]
        }

        // Floor albedo from the probe itself: a diffuse floor's radiance is albedo * E_down / pi, where E_down is
        // the irradiance from the upper hemisphere. Both come from the same panorama, so no calibration is needed.
        var eUp = simd_float3(0, 0, 0)
        var floorPixels: [Int] = []
        for y in 0..<height {
            let lat = latOf[y]
            for x in 0..<width {
                let p = y * width + x
                if lat > 0 {
                    eUp += simd_float3(rad[p * 3], rad[p * 3 + 1], rad[p * 3 + 2]) * sin(lat) * dOmega[y]
                } else if lat < -40 * .pi / 180 && lat > -75 * .pi / 180 && !mask[p] {
                    floorPixels.append(p)
                }
            }
        }
        var json: [String: Any] = [
            "version": 2,
            "units": "linear 0 EV probe pixel values; irradiance = sum(L * dOmega)",
            "lights": lights,
            "irradiance_up_rgb": [eUp.x, eUp.y, eUp.z],
            "total_irradiance": total,
            "threshold": threshold,
            "median": median,
        ]
        if floorPixels.count > 20 {
            let byLum = floorPixels.sorted { lum[$0] < lum[$1] }
            let mid = byLum[(byLum.count / 4)..<(byLum.count * 3 / 4)]
            var lf = simd_float3(0, 0, 0)
            for p in mid { lf += simd_float3(rad[p * 3], rad[p * 3 + 1], rad[p * 3 + 2]) }
            lf /= Float(mid.count)
            let albedo = simd_clamp(Float.pi * lf / simd_max(eUp, simd_float3(repeating: 1e-6)),
                                    simd_float3(repeating: 0.02), simd_float3(repeating: 0.95))
            json["floor_albedo_rgb"] = [albedo.x, albedo.y, albedo.z]
            json["floor_radiance_rgb"] = [lf.x, lf.y, lf.z]
            // Glossiness: compare the floor where it mirrors the key light against the floor's typical radiance.
            // A glossy floor shows a bright reflection there; a matte one doesn't.
            let floorMedian = lum[byLum[byLum.count / 2]]
            if let key = kept.first(where: { simd_normalize($0.dirSum).y > 0.05 }) {
                let d = simd_normalize(key.dirSum)
                let m = pixel(for: simd_float3(d.x, -d.y, d.z), width: width, height: height)
                var s: Float = 0, k: Float = 0
                for oy in -1...1 { for ox in -1...1 {
                    let yy = m.y + oy
                    guard yy >= 0 && yy < height else { continue }
                    s += lum[yy * width + (m.x + ox + width) % width]; k += 1
                } }
                let ratio = (s / max(k, 1)) / max(floorMedian, 1e-6)
                let rough = ratio <= 1 ? 0.9 : max(0.08, min(0.95, 0.9 - 0.25 * log2(ratio)))
                json["floor_spec_ratio"] = ratio
                json["floor_roughness"] = rough
            } else {
                json["floor_roughness"] = 0.8
            }
            json["floor_metallic"] = 0
        }
        return Result(json: json, sources: sources, mask: mask)
    }
}

// MARK: - Probe metadata

struct ProbeInfo {
    let dir: URL
    let center: simd_float3
    let epoch: String?
    let alignedScan: String?
    /// Locked base exposure (duration x ISO) the probe's 0 EV bracket was shot at. 0 when unknown.
    let exposureProduct: Double
    /// White-balance gains (r, g, b) the probe was shot with, if recorded.
    let wbGains: [Double]?
    /// Darkest bracket the probe was shot with (e.g. -6).
    let minEV: Double

    init?(_ dir: URL) {
        // Probes write their metadata to probe.json (scans and takes use meta.json).
        guard let d = (try? Data(contentsOf: dir.appendingPathComponent("probe.json")))
                ?? (try? Data(contentsOf: dir.appendingPathComponent("meta.json"))),
              let m = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
              let c = m["probe_center"] as? [Double], c.count == 3 else { return nil }
        let fm = FileManager.default
        guard fm.fileExists(atPath: dir.appendingPathComponent("frames.jsonl").path) else { return nil }
        self.dir = dir
        center = simd_float3(Float(c[0]), Float(c[1]), Float(c[2]))
        let w = m["world"] as? [String: Any]
        epoch = w?["epoch"] as? String
        alignedScan = w?["aligned_scan"] as? String
        let e = m["exposure"] as? [String: Any]
        let dur = e?["base_duration"] as? Double ?? 0, iso = e?["base_iso"] as? Double ?? 0
        exposureProduct = dur * iso
        let g = e?["wb_gains_rgb"] as? [Double]
        wbGains = (g?.count == 3) ? g : nil
        minEV = (m["evs"] as? [Double])?.min() ?? -6
    }

    var hdrURL: URL { dir.appendingPathComponent("probe.hdr") }
}

// MARK: - Lighting the renderer uses

/// One light source found in the probe and placed in the room.
struct KeyLight {
    /// Unit vector from the probe toward the light.
    var direction: simd_float3
    /// Irradiance (rgb, probe units) on a surface at the probe that faces the light.
    var irradiance: simd_float3
    var solidAngle: Float
    /// Metres from the probe to the source when a ray into the room mesh found it; nil = distant (sun, sky, window).
    var distance: Float?
    /// World position for a local source.
    var position: simd_float3
    var label: String
    /// The source was still saturated in the probe's darkest bracket, so its true brightness is higher than measured.
    var clipped = false
    /// Angular radius of the source seen from the probe (radians).
    var angularRadius: Float { min(0.6, max(0.008, sqrt(solidAngle / .pi))) }
}

/// Everything the renderer needs from one probe, in probe units.
struct ProbeLighting {
    var name: String
    var width: Int
    var height: Int
    /// Full panorama (lights included), RGBA float, top row first. Used for reflections.
    var env: [Float]
    /// Fill light (panorama with the light sources removed) as 9 spherical-harmonic coefficients, already
    /// convolved with the cosine lobe: irradiance E(n) = sum of sh[i] * Y_i(n).
    var sh: [simd_float3]
    var lights: [KeyLight]
    var probeCenter: simd_float3
    var exposureProduct: Double
    var wbGains: [Double]?
    var floorRoughness: Float?
    var floorAlbedo: simd_float3?
    /// Radiance of the floor as the probe saw it (probe units). The live camera's view of the same floor,
    /// divided by this, is the exposure scale, measured rather than taken from metadata.
    var floorRadiance: simd_float3? = nil
    /// The fill light as a coarse set of samples: direction (world) and radiance x solid angle, 6 floats each.
    /// The ray-traced occlusion re-projects these into the character's own frame.
    var fillSamples: [Float] = []

    /// Irradiance on a surface with normal `n` at the probe (fill + lights), for the readout.
    func irradiance(_ n: simd_float3) -> simd_float3 {
        var e = ProbeLighting.evalSH(sh, n)
        for l in lights { e += l.irradiance * max(0, simd_dot(n, l.direction)) }
        return e
    }

    static func evalSH(_ sh: [simd_float3], _ n: simd_float3) -> simd_float3 {
        let b = basis(n)
        var e = simd_float3(0, 0, 0)
        for i in 0..<9 { e += sh[i] * b[i] }
        return simd_max(e, simd_float3(0, 0, 0))
    }

    /// Real spherical harmonics, bands 0-2. The shader (ProbeRenderer.metal, shIrradiance) uses the same order.
    static func basis(_ d: simd_float3) -> [Float] {
        let x = d.x, y = d.y, z = d.z
        return [0.282095,
                0.488603 * y, 0.488603 * z, 0.488603 * x,
                1.092548 * x * y, 1.092548 * y * z, 0.315392 * (3 * z * z - 1), 1.092548 * x * z, 0.546274 * (x * x - y * y)]
    }

    /// Builds the lighting for one probe. Rebuilds probe.hdr first when it is missing or from an older version.
    /// `model` is the room mesh the lights are placed in (nil = every light is treated as distant).
    static func build(probe: ProbeInfo, model: SceneModel?) throws -> ProbeLighting {
        var loaded = ProbeHDRIProcessor.hdrWidth(at: probe.hdrURL) == ProbeHDRIProcessor.panoramaWidth
            ? ProbeHDRIProcessor.loadHDRPixels(at: probe.hdrURL) : nil
        if loaded == nil {
            // Missing, from an older version, or unreadable: rebuild it from the probe's images.
            try ProbeHDRIProcessor.generate(in: probe.dir)
            loaded = ProbeHDRIProcessor.loadHDRPixels(at: probe.hdrURL)
        }
        guard let hdr = loaded else {
            throw NSError(domain: "ProbeLighting", code: 1, userInfo: [NSLocalizedDescriptionKey: "Couldn't read probe.hdr"])
        }
        let w = hdr.width, h = hdr.height, n = w * h
        var rgb = [Float](repeating: 0, count: n * 3)
        for p in 0..<n {
            rgb[p * 3] = hdr.rgba[p * 4]; rgb[p * 3 + 1] = hdr.rgba[p * 4 + 1]; rgb[p * 3 + 2] = hdr.rgba[p * 4 + 2]
        }
        let analysis = SceneLightAnalysis.analyze(width: w, height: h, rgb: rgb)

        // Fill light: project everything except the light sources onto spherical harmonics.
        var coeff = [simd_float3](repeating: simd_float3(0, 0, 0), count: 9)
        for y in 0..<h {
            let lat = (0.5 - (Float(y) + 0.5) / Float(h)) * .pi
            let dO = (2 * .pi / Float(w)) * (.pi / Float(h)) * cos(lat)
            for x in 0..<w {
                let p = y * w + x
                if analysis.mask[p] { continue }
                let b = basis(SceneLightAnalysis.direction(x: x, y: y, width: w, height: h))
                let c = simd_float3(rgb[p * 3], rgb[p * 3 + 1], rgb[p * 3 + 2]) * dO
                for i in 0..<9 { coeff[i] += c * b[i] }
            }
        }
        // The same fill light as coarse samples (4 x 4 pixel blocks).
        var fillSamples: [Float] = []
        let block = 4
        fillSamples.reserveCapacity((w / block) * (h / block) * 6)
        var by = 0
        while by + block <= h {
            var bx = 0
            while bx + block <= w {
                var sum = simd_float3(0, 0, 0)
                for yy in by..<(by + block) {
                    let lat = (0.5 - (Float(yy) + 0.5) / Float(h)) * .pi
                    let dO = (2 * .pi / Float(w)) * (.pi / Float(h)) * cos(lat)
                    for xx in bx..<(bx + block) {
                        let p = yy * w + xx
                        if analysis.mask[p] { continue }
                        sum += simd_float3(rgb[p * 3], rgb[p * 3 + 1], rgb[p * 3 + 2]) * dO
                    }
                }
                let d = SceneLightAnalysis.direction(x: bx + block / 2, y: by + block / 2, width: w, height: h)
                fillSamples += [d.x, d.y, d.z, sum.x, sum.y, sum.z]
                bx += block
            }
            by += block
        }
        let band: [Float] = [.pi, 2.094395, 2.094395, 2.094395, 0.785398, 0.785398, 0.785398, 0.785398, 0.785398]
        for i in 0..<9 { coeff[i] *= band[i] }

        // Place each source: a ray from the probe into the room mesh. A window, or nothing, means distant light;
        // any other surface is a local source at that distance.
        let lights: [KeyLight] = analysis.sources.map { s in
            var l = KeyLight(direction: s.direction, irradiance: s.irradiance, solidAngle: s.solidAngle, distance: nil,
                             position: probe.center + s.direction * 20,
                             label: s.direction.y > 0.6 ? "skylight" : "window / distant light")
            l.clipped = Double(s.peak) > 0.8 * pow(2, -probe.minEV)
            if let m = model, let hit = m.raycast(origin: probe.center, direction: s.direction, maxDistance: 8) {
                let cls = m.classes[hit.face]
                if cls == 6 {
                    l.label = "window"
                } else {
                    l.distance = hit.t
                    l.position = probe.center + s.direction * max(0.1, hit.t - 0.03)
                    l.label = cls == 3 ? "ceiling light" : "lamp"
                }
            }
            return l
        }

        let rough = (analysis.json["floor_roughness"] as? Float) ?? (analysis.json["floor_roughness"] as? Double).map { Float($0) }
        var albedo: simd_float3? = nil
        if let a = analysis.json["floor_albedo_rgb"] as? [Float], a.count == 3 { albedo = simd_float3(a[0], a[1], a[2]) }
        var floorRadiance: simd_float3? = nil
        if let f = analysis.json["floor_radiance_rgb"] as? [Float], f.count == 3 { floorRadiance = simd_float3(f[0], f[1], f[2]) }
        var result = ProbeLighting(name: probe.dir.lastPathComponent, width: w, height: h, env: hdr.rgba, sh: coeff, lights: lights,
                             probeCenter: probe.center, exposureProduct: probe.exposureProduct, wbGains: probe.wbGains,
                             floorRoughness: rough, floorAlbedo: albedo)
        result.floorRadiance = floorRadiance
        result.fillSamples = fillSamples
        return result
    }

    /// Short description for the readout.
    var summary: String {
        let up = irradiance(simd_float3(0, 1, 0))
        var parts: [String] = []
        if lights.isEmpty {
            parts.append("no strong light sources: soft fill only")
        } else {
            let total = max(0.2126 * up.x + 0.7152 * up.y + 0.0722 * up.z, 1e-6)
            for l in lights {
                let e = l.irradiance * max(0, l.direction.y)
                let share = (0.2126 * e.x + 0.7152 * e.y + 0.0722 * e.z) / total
                let place = l.distance.map { String(format: "%.1f m", $0) } ?? "distant"
                parts.append(String(format: "%@ (%@, %.0f%% of floor light%@)", l.label, place, share * 100,
                                    l.clipped ? ", clipped: re-probe with −9 EV for harder shadows" : ""))
            }
        }
        return parts.joined(separator: " · ")
    }
}

struct WorldLabel: Identifiable {
    let id = UUID()
    let text: String
    let position: simd_float3
}
