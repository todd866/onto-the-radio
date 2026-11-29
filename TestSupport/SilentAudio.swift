import Foundation

func silentWave(seconds: Int) -> Data {
    let length = UInt32(8_000 * seconds * 2)
    var data = Data("RIFF".utf8)
    func append<T: FixedWidthInteger>(_ value: T) {
        withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
    }
    append(length + 36)
    data.append(contentsOf: "WAVEfmt ".utf8)
    append(UInt32(16)); append(UInt16(1)); append(UInt16(1))
    append(UInt32(8000)); append(UInt32(16000)); append(UInt16(2)); append(UInt16(16))
    data.append(contentsOf: "data".utf8)
    append(length)
    data.append(Data(repeating: 0, count: Int(length)))
    return data
}
