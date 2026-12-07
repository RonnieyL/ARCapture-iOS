import Foundation
import ARKit
import AVFoundation

/// Manual exposure / white balance on ARKit's own camera (iOS 16+ configurableCaptureDeviceForPrimaryCamera).
/// Every frame still reports its real exposure (ARCamera.exposureDuration), so captures are tagged with
/// what was actually used even if a change lands a few frames late.
final class ExposureControl {
    struct Locked {
        var duration: Double   // seconds
        var iso: Float
        var gains: AVCaptureDevice.WhiteBalanceGains
        var globalToneMapping: Bool
    }

    private(set) var locked: Locked?

    var device: AVCaptureDevice? { ARWorldTrackingConfiguration.configurableCaptureDeviceForPrimaryCamera }

    var currentISO: Float { device?.iso ?? 0 }
    var currentDuration: Double { device.map { CMTimeGetSeconds($0.exposureDuration) } ?? 0 }

    /// Freeze the current auto exposure, ISO and white balance.
    @discardableResult
    func lockCurrent(maxDuration: Double = 1.0 / 30.0, wbGains: [Double]? = nil) -> Locked? {
        guard let d = device else { return nil }
        do {
            try d.lockForConfiguration()
            defer { d.unlockForConfiguration() }
            let dur = min(CMTimeGetSeconds(d.exposureDuration), maxDuration)
            let iso = d.iso
            if d.isExposureModeSupported(.custom) {
                d.setExposureModeCustom(duration: CMTime(seconds: dur, preferredTimescale: 1_000_000), iso: iso, completionHandler: nil)
            }
            var gains = d.deviceWhiteBalanceGains
            // Match a probe's white balance when given, so colours are measured the same way it measured them.
            if let g = wbGains, g.count == 3, g.allSatisfy({ $0 >= 1 }) {
                gains = AVCaptureDevice.WhiteBalanceGains(redGain: Float(g[0]), greenGain: Float(g[1]), blueGain: Float(g[2]))
            }
            let maxG = d.maxWhiteBalanceGain
            gains.redGain = min(max(gains.redGain, 1), maxG)
            gains.greenGain = min(max(gains.greenGain, 1), maxG)
            gains.blueGain = min(max(gains.blueGain, 1), maxG)
            if d.isWhiteBalanceModeSupported(.locked) {
                d.setWhiteBalanceModeLocked(with: gains, completionHandler: nil)
            }
            // Local tone mapping makes the ISP brighten dark frames back up, so a -6 EV shutter change showed up as
            // only ~2-12x in the pixels. A single global tone curve keeps image brightness proportional to exposure,
            // which is what the HDR brackets need.
            var gtm = false
            if d.activeFormat.isGlobalToneMappingSupported {
                d.isGlobalToneMappingEnabled = true
                gtm = true
            }
            let l = Locked(duration: dur, iso: iso, gains: gains, globalToneMapping: gtm)
            locked = l
            return l
        } catch {
            return nil
        }
    }

    /// Exposure `ev` stops relative to the locked base, keeping white balance locked.
    /// Shortens the shutter first, then lowers ISO if the shutter hits its minimum.
    /// Returns the requested (duration, iso).
    @discardableResult
    func setEV(_ ev: Double) -> (Double, Float)? {
        guard let d = device, let base = locked else { return nil }
        let fmt = d.activeFormat
        let minD = CMTimeGetSeconds(fmt.minExposureDuration)
        let maxD = min(CMTimeGetSeconds(fmt.maxExposureDuration), 1.0 / 30.0)
        let product = base.duration * Double(base.iso) * pow(2.0, ev)
        var iso = base.iso
        var dur = product / Double(iso)
        if dur < minD {
            dur = minD
            iso = Float(max(Double(fmt.minISO), product / dur))
        }
        if dur > maxD {
            dur = maxD
            iso = Float(min(Double(fmt.maxISO), product / dur))
        }
        do {
            try d.lockForConfiguration()
            d.setExposureModeCustom(duration: CMTime(seconds: dur, preferredTimescale: 1_000_000), iso: iso, completionHandler: nil)
            d.unlockForConfiguration()
            return (dur, iso)
        } catch {
            return nil
        }
    }

    func unlock() {
        locked = nil
        guard let d = device else { return }
        do {
            try d.lockForConfiguration()
            if d.isExposureModeSupported(.continuousAutoExposure) { d.exposureMode = .continuousAutoExposure }
            if d.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) { d.whiteBalanceMode = .continuousAutoWhiteBalance }
            if d.activeFormat.isGlobalToneMappingSupported { d.isGlobalToneMappingEnabled = false }
            d.unlockForConfiguration()
        } catch {}
    }

    func meta() -> [String: Any] {
        guard let l = locked else { return ["locked": false] }
        return [
            "locked": true,
            "base_duration": l.duration,
            "base_iso": Double(l.iso),
            "wb_gains_rgb": [Double(l.gains.redGain), Double(l.gains.greenGain), Double(l.gains.blueGain)],
            "global_tone_mapping": l.globalToneMapping,
        ]
    }
}
