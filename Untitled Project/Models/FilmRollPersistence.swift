import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

nonisolated struct RestoredFilmRoll: Sendable {
    let roll: FilmRoll
    let cameraID: String
    let lensID: String
    let savedFrameIDs: Set<UUID>
}

private nonisolated struct PersistedFrame: Codable, Sendable {
    let id: UUID
    let settings: CameraSettings
    let lens: LensProfile
    let meteredEV100: Float
    let grainSeed: Float
}

private nonisolated struct PersistedRoll: Codable, Sendable {
    let schemaVersion: Int
    let length: RollLength
    let filmID: String
    let cameraID: String
    let lensID: String
    let frames: [PersistedFrame]
    let isDeveloped: Bool
    let savedFrameIDs: Set<UUID>
}

actor FilmRollPersistence {
    private enum PersistenceError: Error {
        case missingApplicationSupport
        case invalidArchive
        case unsupportedVersion
        case invalidScene
        case imageEncodingFailed
        case imageDecodingFailed
    }

    private let fileManager = FileManager.default
    private let manifestName = "roll.json"
    private let sceneMagic = Data([0x48, 0x52, 0x53, 0x31])

    func save(
        roll: FilmRoll,
        cameraID: String,
        lensID: String,
        savedFrameIDs: Set<UUID>
    ) throws {
        guard !roll.latentFrames.isEmpty else { return }
        let directory = try rollDirectory(createIfNeeded: true)

        for frame in roll.latentFrames {
            let url = sceneURL(for: frame.id, in: directory)
            guard !fileManager.fileExists(atPath: url.path) else { continue }
            try Self.encodeScene(frame.scene).write(to: url, options: .atomic)
        }

        if let developedFrames = roll.developedFrames {
            for frame in developedFrames {
                let url = imageURL(for: frame.id, in: directory)
                guard !fileManager.fileExists(atPath: url.path) else { continue }
                try Self.jpegData(from: frame.image).write(to: url, options: .atomic)
            }
        }

        let archive = PersistedRoll(
            schemaVersion: 1,
            length: roll.length,
            filmID: roll.filmID,
            cameraID: cameraID,
            lensID: lensID,
            frames: roll.latentFrames.map {
                PersistedFrame(
                    id: $0.id,
                    settings: $0.settings,
                    lens: $0.lens,
                    meteredEV100: $0.meteredEV100,
                    grainSeed: $0.grainSeed
                )
            },
            isDeveloped: roll.isDeveloped,
            savedFrameIDs: savedFrameIDs
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(archive).write(to: directory.appendingPathComponent(manifestName), options: .atomic)
    }

    func saveRawDNG(_ data: Data, for frameID: UUID) throws {
        let directory = try rollDirectory(createIfNeeded: true)
        try data.write(to: rawFileURL(for: frameID, in: directory), options: .atomic)
    }

    func rawDNGURL(for frameID: UUID) throws -> URL? {
        let directory = try rollDirectory(createIfNeeded: false)
        let url = rawFileURL(for: frameID, in: directory)
        return fileManager.fileExists(atPath: url.path) ? url : nil
    }

    func prepareDevelopedFrameURL(for frameID: UUID) throws -> URL {
        let directory = try rollDirectory(createIfNeeded: true)
        return imageURL(for: frameID, in: directory)
    }

    func finalizeDevelopedFrame(frameID: UUID, frameNumber: Int) throws -> DevelopedFilmFrame {
        let directory = try rollDirectory(createIfNeeded: false)
        let url = imageURL(for: frameID, in: directory)
        guard let thumbnail = Self.thumbnail(at: url) else {
            throw PersistenceError.imageDecodingFailed
        }
        return DevelopedFilmFrame(
            id: frameID,
            image: thumbnail,
            frameNumber: frameNumber,
            fullResolutionFileURL: url
        )
    }

    func storeDevelopedFrame(
        _ image: CGImage,
        frameID: UUID,
        frameNumber: Int
    ) throws -> DevelopedFilmFrame {
        let url = try prepareDevelopedFrameURL(for: frameID)
        try Self.jpegData(from: image).write(to: url, options: .atomic)
        return try finalizeDevelopedFrame(frameID: frameID, frameNumber: frameNumber)
    }

    func restore() throws -> RestoredFilmRoll? {
        let directory = try rollDirectory(createIfNeeded: false)
        let manifestURL = directory.appendingPathComponent(manifestName)
        guard fileManager.fileExists(atPath: manifestURL.path) else { return nil }

        let archive = try JSONDecoder().decode(PersistedRoll.self, from: Data(contentsOf: manifestURL))
        guard archive.schemaVersion == 1 else { throw PersistenceError.unsupportedVersion }
        guard archive.frames.count <= archive.length.rawValue,
              Set(archive.frames.map(\.id)).count == archive.frames.count,
              !archive.isDeveloped || !archive.frames.isEmpty else {
            throw PersistenceError.invalidArchive
        }

        var roll = FilmRoll(length: archive.length, filmID: archive.filmID)
        for frame in archive.frames {
            let sceneData = try Data(contentsOf: sceneURL(for: frame.id, in: directory))
            let scene = try Self.decodeScene(sceneData)
            let latentFrame = LatentFilmFrame(
                id: frame.id,
                scene: scene,
                settings: frame.settings,
                lens: frame.lens,
                meteredEV100: frame.meteredEV100,
                grainSeed: frame.grainSeed
            )
            guard roll.append(latentFrame) else { throw PersistenceError.invalidArchive }
        }

        if archive.isDeveloped {
            var developedFrames: [DevelopedFilmFrame] = []
            developedFrames.reserveCapacity(archive.frames.count)
            for (index, frame) in archive.frames.enumerated() {
                let url = imageURL(for: frame.id, in: directory)
                guard let image = Self.thumbnail(at: url) else {
                    throw PersistenceError.imageDecodingFailed
                }
                developedFrames.append(
                    DevelopedFilmFrame(
                        id: frame.id,
                        image: image,
                        frameNumber: index + 1,
                        fullResolutionFileURL: url
                    )
                )
            }
            guard roll.installDevelopedFrames(developedFrames) else { throw PersistenceError.invalidArchive }
        }

        let validFrameIDs = Set(archive.frames.map(\.id))
        return RestoredFilmRoll(
            roll: roll,
            cameraID: archive.cameraID,
            lensID: archive.lensID,
            savedFrameIDs: archive.savedFrameIDs.intersection(validFrameIDs)
        )
    }

    func clear() throws {
        let directory = try rollDirectory(createIfNeeded: false)
        guard fileManager.fileExists(atPath: directory.path) else { return }
        try fileManager.removeItem(at: directory)
    }

    private func rollDirectory(createIfNeeded: Bool) throws -> URL {
        guard let applicationSupport = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else {
            throw PersistenceError.missingApplicationSupport
        }
        let directory = applicationSupport
            .appendingPathComponent("HalideRoll", isDirectory: true)
            .appendingPathComponent("ActiveRoll", isDirectory: true)
        if createIfNeeded {
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        return directory
    }

    private func sceneURL(for id: UUID, in directory: URL) -> URL {
        directory.appendingPathComponent("scene-\(id.uuidString).bin")
    }

    private func imageURL(for id: UUID, in directory: URL) -> URL {
        directory.appendingPathComponent("scan-\(id.uuidString).jpg")
    }

    private func rawFileURL(for id: UUID, in directory: URL) -> URL {
        directory.appendingPathComponent("raw-\(id.uuidString).dng")
    }

    private static func encodeScene(_ scene: SyntheticLinearScene) throws -> Data {
        let (pixelCount, overflow) = scene.width.multipliedReportingOverflow(by: scene.height)
        guard !overflow, scene.width > 0, scene.height > 0,
              scene.width <= Int(UInt32.max), scene.height <= Int(UInt32.max),
              pixelCount <= Int(UInt32.max),
              scene.rgbaFloat32.count == pixelCount * 4,
              scene.depthMeters.isEmpty || scene.depthMeters.count == pixelCount else {
            throw PersistenceError.invalidScene
        }

        var data = Data([0x48, 0x52, 0x53, 0x31])
        appendUInt32(UInt32(scene.width), to: &data)
        appendUInt32(UInt32(scene.height), to: &data)
        appendUInt32(UInt32(scene.depthMeters.count), to: &data)
        data.append(floatData(scene.rgbaFloat32))
        data.append(floatData(scene.depthMeters))
        return data
    }

    private static func decodeScene(_ data: Data) throws -> SyntheticLinearScene {
        guard data.count >= 16, data.prefix(4) == Data([0x48, 0x52, 0x53, 0x31]) else {
            throw PersistenceError.invalidScene
        }
        let width = Int(readUInt32(data, at: 4))
        let height = Int(readUInt32(data, at: 8))
        let depthCount = Int(readUInt32(data, at: 12))
        let (pixelCount, overflow) = width.multipliedReportingOverflow(by: height)
        let (rgbaCount, rgbaOverflow) = pixelCount.multipliedReportingOverflow(by: 4)
        guard !overflow, !rgbaOverflow, width > 0, height > 0,
              depthCount == 0 || depthCount == pixelCount else {
            throw PersistenceError.invalidScene
        }
        let (floatCount, countOverflow) = rgbaCount.addingReportingOverflow(depthCount)
        let (floatBytes, byteOverflow) = floatCount.multipliedReportingOverflow(by: MemoryLayout<Float>.size)
        let (expectedSize, sizeOverflow) = 16.addingReportingOverflow(floatBytes)
        guard !countOverflow, !byteOverflow, !sizeOverflow, data.count == expectedSize else {
            throw PersistenceError.invalidScene
        }

        let rgbaBytes = rgbaCount * MemoryLayout<Float>.size
        let depthBytes = depthCount * MemoryLayout<Float>.size
        let rgba = readFloatData(data, range: 16..<(16 + rgbaBytes), count: rgbaCount)
        let depth = readFloatData(data, range: (16 + rgbaBytes)..<(16 + rgbaBytes + depthBytes), count: depthCount)
        return SyntheticLinearScene(width: width, height: height, rgbaFloat32: rgba, depthMeters: depth)
    }

    private static func appendUInt32(_ value: UInt32, to data: inout Data) {
        let littleEndianValue = value.littleEndian
        data.append(UInt8(truncatingIfNeeded: littleEndianValue))
        data.append(UInt8(truncatingIfNeeded: littleEndianValue >> 8))
        data.append(UInt8(truncatingIfNeeded: littleEndianValue >> 16))
        data.append(UInt8(truncatingIfNeeded: littleEndianValue >> 24))
    }

    private static func readUInt32(_ data: Data, at offset: Int) -> UInt32 {
        UInt32(data[offset])
            | (UInt32(data[offset + 1]) << 8)
            | (UInt32(data[offset + 2]) << 16)
            | (UInt32(data[offset + 3]) << 24)
    }

    private static func floatData(_ values: [Float]) -> Data {
        values.withUnsafeBufferPointer { buffer in
            guard let baseAddress = buffer.baseAddress else { return Data() }
            return Data(bytes: UnsafeRawPointer(baseAddress), count: buffer.count * MemoryLayout<Float>.size)
        }
    }

    private static func readFloatData(_ data: Data, range: Range<Int>, count: Int) -> [Float] {
        var values = [Float](repeating: 0, count: count)
        values.withUnsafeMutableBytes { destination in
            data.copyBytes(to: destination, from: range)
        }
        return values
    }

    private static func jpegData(from image: CGImage) throws -> Data {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.jpeg.identifier as CFString, 1, nil) else {
            throw PersistenceError.imageEncodingFailed
        }
        CGImageDestinationAddImage(
            destination,
            image,
            [kCGImageDestinationLossyCompressionQuality: 0.95] as CFDictionary
        )
        guard CGImageDestinationFinalize(destination) else { throw PersistenceError.imageEncodingFailed }
        return data as Data
    }

    private static func thumbnail(at url: URL) -> CGImage? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(
            source,
            0,
            [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 640,
                kCGImageSourceShouldCacheImmediately: true
            ] as CFDictionary
        )
    }
}
