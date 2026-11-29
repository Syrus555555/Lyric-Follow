import Foundation

/// One cue/slide in the active ProPresenter presentation. `id` is the flattened
/// cue index across all groups — the same index the trigger endpoint expects.
struct PPSlide: Identifiable, Hashable {
    let id: Int
    let text: String
    let groupName: String
    let enabled: Bool
    let words: [String]
}

struct PPPresentation: Equatable {
    let uuid: String
    let name: String
    let slides: [PPSlide]
}

enum PPError: LocalizedError {
    case badAddress
    case http(Int)

    var errorDescription: String? {
        switch self {
        case .badAddress: return "Invalid ProPresenter address."
        case .http(let code): return "ProPresenter returned HTTP \(code)."
        }
    }
}

/// Minimal client for ProPresenter 7's built-in REST API (Settings → Network → Enable Network).
final class ProPresenterClient {
    let host: String
    let port: Int
    private let session: URLSession

    init(host: String, port: Int) {
        self.host = host.trimmingCharacters(in: .whitespacesAndNewlines)
        self.port = port
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 2.5
        config.timeoutIntervalForResource = 5
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        self.session = URLSession(configuration: config)
    }

    private func url(_ path: String) throws -> URL {
        guard !host.isEmpty, let u = URL(string: "http://\(host):\(port)/v1/\(path)") else {
            throw PPError.badAddress
        }
        return u
    }

    /// Returns nil body for 204/404 (e.g. nothing is live).
    private func get(_ path: String) async throws -> Data? {
        var req = URLRequest(url: try url(path))
        req.httpMethod = "GET"
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, resp) = try await session.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        if code == 204 || code == 404 { return nil }
        guard (200..<300).contains(code) else { throw PPError.http(code) }
        return data.isEmpty ? nil : data
    }

    // MARK: - Endpoints

    func version() async throws -> String {
        guard let data = try await get("version") else { return "ProPresenter" }
        let v = try? JSONDecoder().decode(VersionResponse.self, from: data)
        return v?.host_description ?? v?.name ?? "ProPresenter"
    }

    func activePresentation() async throws -> PPPresentation? {
        guard let data = try await get("presentation/active") else { return nil }
        let decoded = try JSONDecoder().decode(ActiveResponse.self, from: data)
        guard let p = decoded.presentation else { return nil }

        var slides: [PPSlide] = []
        var index = 0
        for group in p.groups ?? [] {
            for s in group.slides ?? [] {
                let text = s.text ?? ""
                slides.append(PPSlide(
                    id: index,
                    text: text,
                    groupName: group.name ?? "",
                    enabled: s.enabled ?? true,
                    words: LyricText.words(text)
                ))
                index += 1
            }
        }
        return PPPresentation(uuid: p.id?.uuid ?? "", name: p.id?.name ?? "Untitled", slides: slides)
    }

    /// The live slide: (presentation uuid, cue index). nil when nothing is live.
    func currentSlideIndex() async throws -> (uuid: String, index: Int)? {
        guard let data = try await get("presentation/slide_index") else { return nil }
        let decoded = try JSONDecoder().decode(SlideIndexResponse.self, from: data)
        guard let pi = decoded.presentation_index, let idx = pi.index else { return nil }
        return (pi.presentation_id?.uuid ?? "", idx)
    }

    func trigger(index: Int) async throws {
        _ = try await get("presentation/active/\(index)/trigger")
    }

    // MARK: - Wire types (all optional so API version differences don't break decoding)

    private struct VersionResponse: Decodable {
        let name: String?
        let host_description: String?
    }
    private struct ActiveResponse: Decodable { let presentation: Pres? }
    private struct Pres: Decodable {
        let id: PID?
        let groups: [Group]?
    }
    private struct PID: Decodable {
        let uuid: String?
        let name: String?
        let index: Int?
    }
    private struct Group: Decodable {
        let name: String?
        let slides: [Slide]?
    }
    private struct Slide: Decodable {
        let enabled: Bool?
        let text: String?
        let label: String?
    }
    private struct SlideIndexResponse: Decodable { let presentation_index: PIndex? }
    private struct PIndex: Decodable {
        let index: Int?
        let presentation_id: PID?
    }
}
