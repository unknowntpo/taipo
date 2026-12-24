import Foundation

/// The keyboard caches one layout and retains one Rust calibrator for the lifetime of the keyboard model.
public final class RustSpatialPipeline {
    public struct Frame {
        public let x, y, width, height: Double

        public init(x: Double, y: Double, width: Double, height: Double) {
            self.x = x
            self.y = y
            self.width = width
            self.height = height
        }
    }

    public struct Tap {
        public let index: Int
        public let candidates: [(index: Int, probability: Float)]
    }

    #if canImport(taipo_core_ffiFFI)
    private let calibration: TaipoSpatialCalibrator
    private var layout: TaipoKeyLayout?
    #endif

    public init?(snapshot: Data) {
        #if canImport(taipo_core_ffiFFI)
        calibration = TaipoSpatialCalibrator(config: hsbDefaultConfig(), snapshotJson: String(decoding: snapshot, as: UTF8.self))
        #else
        return nil
        #endif
    }

    @discardableResult
    public func setLayout(_ frames: [Frame], gridWidth: Double) -> Bool {
        #if canImport(taipo_core_ffiFFI)
        layout = try? TaipoKeyLayout(frames: frames.map {
            KeyRect(x: $0.x, y: $0.y, width: $0.width, height: $0.height)
        }, gridWidth: gridWidth)
        return layout != nil
        #else
        return false
        #endif
    }

    public typealias TwoZoneSnapshot = (
        left: (dx: Double, dy: Double, count: UInt64),
        right: (dx: Double, dy: Double, count: UInt64)
    )

    public func resolve(x: Double, y: Double, calibrated: Bool, twoZone: TwoZoneSnapshot? = nil,
                        softKeys: Bool, secure: Bool) -> Tap? {
        #if canImport(taipo_core_ffiFFI)
        let snapshot = twoZone.map {
            SpatialTwoZoneSnapshot(leftDx: $0.left.dx, leftDy: $0.left.dy, leftCount: $0.left.count,
                                   rightDx: $0.right.dx, rightDy: $0.right.dy, rightCount: $0.right.count)
        }
        guard let layout, let tap = spatialPipelineResolve(x: x, y: y, layout: layout,
            calibrator: calibrated ? calibration : nil, twoZone: snapshot, softKeys: softKeys, secure: secure) else { return nil }
        return Tap(index: Int(tap.index), candidates: tap.candidates.map { (Int($0.index), $0.probability) })
        #else
        return nil
        #endif
    }

    public func seed(left: (dx: Double, dy: Double, count: Int), right: (dx: Double, dy: Double, count: Int)) -> Bool {
        #if canImport(taipo_core_ffiFFI)
        guard let layout else { return false }
        return calibration.seedTwoZone(layout: layout, left: HsbOffset(dx: left.dx, dy: left.dy),
                                       right: HsbOffset(dx: right.dx, dy: right.dy),
                                       leftCount: Int64(left.count), rightCount: Int64(right.count))
        #else
        return false
        #endif
    }

    public func recordTap(x: Double, y: Double, centerX: Double, centerY: Double, secure: Bool) -> Bool {
        #if canImport(taipo_core_ffiFFI)
        guard !secure else { return calibration.recordTap(observation: nil, isSecureInput: true) }
        let observation = layout.flatMap { layout in
            layout.keyIndex(centerX: centerX, centerY: centerY).flatMap { index in
                calibration.observation(rawX: x, rawY: y, keyIndex: index, layout: layout, isSecureInput: false)
            }
        }
        return calibration.recordTap(observation: observation, isSecureInput: false)
        #else
        return false
        #endif
    }

    public func cancelPendingTap() {
        #if canImport(taipo_core_ffiFFI)
        calibration.cancelPendingTap()
        #endif
    }

    public func confirmPendingTap(secure: Bool) -> Bool {
        #if canImport(taipo_core_ffiFFI)
        return calibration.confirmPendingTap(isSecureInput: secure)
        #else
        return false
        #endif
    }

    public func reset() {
        #if canImport(taipo_core_ffiFFI)
        calibration.reset()
        #endif
    }

    public var snapshot: Data {
        #if canImport(taipo_core_ffiFFI)
        return Data(calibration.memorySnapshotJson().utf8)
        #else
        return Data()
        #endif
    }
}
