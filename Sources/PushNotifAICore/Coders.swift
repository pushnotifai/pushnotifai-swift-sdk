import Foundation

/// One pair of coders for every byte that crosses the wire or touches disk,
/// so the date format can never drift between the buffer, the spool, and the
/// ingest payload.
extension JSONEncoder {
    package static var pushNotifAI: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }
}

extension JSONDecoder {
    package static var pushNotifAI: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }
}
