import Foundation

struct Seed: Codable {
    let source: String
    let captured_at: String
    let note: String
    let watchlist: [WatchItem]
    let quotes: [String: Quote]
    let klines: [String: [Bar]]
}

struct WatchItem: Codable, Equatable {
    let code: String
    let name: String
    let market: String
}

struct Quote: Codable {
    let name: String
    let price: Double
    let prev_close: Double
    let open: Double
    let high: Double
    let low: Double
    let change_percent: Double
    let turnover_rate: Double
    let pe_ratio: Double
    let pb_ratio: Double
    let market_cap: Double
}

struct Bar: Codable {
    let date: String
    let open: Double
    let close: Double
    let high: Double
    let low: Double
    let volume: Int
}

enum DataError: Error, CustomStringConvertible {
    case seedNotFound
    case decodeFailed(String)

    var description: String {
        switch self {
        case .seedNotFound: return "seed.json not found in bundle"
        case .decodeFailed(let m): return "seed.json decode failed: \(m)"
        }
    }
}
