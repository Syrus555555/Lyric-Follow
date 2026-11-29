import Foundation

/// One cue/slide in a ProPresenter presentation. `id` is the cue index in arrangement order —
/// the same index ProPresenter reports as the live slide and expects for triggers.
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
    let arrangementName: String?   // nil = no arrangement (all groups in document order)
    let slides: [PPSlide]
}

struct PPPlaylistItem: Equatable {
    let index: Int
    let name: String
    let isSong: Bool
    let presentationUUID: String?
    let arrangementUUID: String?
}

struct PPPlaylistState: Equatable {
    let playlistUUID: String
    let playlistName: String
    let currentItemIndex: Int?
    let items: [PPPlaylistItem]

    /// The next presentation after the live one, skipping headers/media/hidden items.
    var nextSong: PPPlaylistItem? {
        guard let cur = currentItemIndex else { return nil }
        return items.first { $0.index > cur && $0.isSong }
    }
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

/// Client for ProPresenter 7's built-in REST API (Settings → Network → Enable Network).
final class ProPresenterClient {
    let host: String
    let port: Int
    private let session: URLSession

    init(host: String, port: Int) {
        self.host = host.trimmingCharacters(in: .whitespacesAndNewlines)
        self.port = port
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 4
        config.timeoutIntervalForResource = 8
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.httpMaximumConnectionsPerHost = 4
        self.session = URLSession(configuration: config)
    }

    private func url(_ path: String) throws -> URL {
        // Paths starting with "/" are used as-is (e.g. "/version"); others live under /v1/.
        let full = path.hasPrefix("/") ? path : "/v1/" + path
        guard !host.isEmpty, let u = URL(string: "http://\(host):\(port)\(full)") else {
            throw PPError.badAddress
        }
        return u
    }

    /// Returns nil for 204/404 (e.g. nothing is live).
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
        guard let data = try await get("/version") else { return "ProPresenter" }
        let v = try? JSONDecoder().decode(VersionResponse.self, from: data)
        return v?.host_description ?? v?.name ?? "ProPresenter"
    }

    /// The live presentation, flattened in the order of the arrangement that's in use.
    func activePresentation() async throws -> PPPresentation? {
        guard let data = try await get("presentation/active") else { return nil }
        let decoded = try JSONDecoder().decode(PresentationResponse.self, from: data)
        guard let p = decoded.presentation else { return nil }
        let uuid = p.id?.uuid ?? ""

        // If it came from a playlist, the playlist item's arrangement wins.
        var arrangementUUID: String? = nil
        if let playlistData = try? await get("playlist/active"),
           let pl = try? JSONDecoder().decode(PlaylistActiveResponse.self, from: playlistData),
           let info = pl.presentation?.playlist_item?.presentation_info,
           info.presentation_uuid == nil || info.presentation_uuid == uuid {
            arrangementUUID = info.arrangement_uuid
        }
        return Self.build(p, arrangementUUID: arrangementUUID)
    }

    /// Any presentation by UUID (used to preload the next song in the playlist).
    func presentation(uuid: String, arrangementUUID: String?) async throws -> PPPresentation? {
        guard let encoded = uuid.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed),
              let data = try await get("presentation/\(encoded)") else { return nil }
        let decoded = try JSONDecoder().decode(PresentationResponse.self, from: data)
        guard let p = decoded.presentation else { return nil }
        return Self.build(p, arrangementUUID: arrangementUUID)
    }

    /// The active playlist and its items. nil when the live presentation isn't from a playlist.
    func playlistState() async throws -> PPPlaylistState? {
        guard let data = try await get("playlist/active") else { return nil }
        let active = try JSONDecoder().decode(PlaylistActiveResponse.self, from: data)
        guard let dest = active.presentation, let playlistUUID = dest.playlist?.uuid, !playlistUUID.isEmpty,
              let encoded = playlistUUID.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) else { return nil }

        var items: [PPPlaylistItem] = []
        if let listData = try await get("playlist/\(encoded)"),
           let list = try? JSONDecoder().decode(PlaylistResponse.self, from: listData) {
            for (pos, it) in (list.items ?? []).enumerated() {
                let type = (it.type ?? "presentation").lowercased()
                items.append(PPPlaylistItem(
                    index: it.id?.index ?? pos,
                    name: it.id?.name ?? "Item \(pos + 1)",
                    isSong: type == "presentation" && !(it.is_hidden ?? false),
                    presentationUUID: it.presentation_info?.presentation_uuid,
                    arrangementUUID: it.presentation_info?.arrangement_uuid
                ))
            }
        }
        return PPPlaylistState(playlistUUID: playlistUUID,
                               playlistName: dest.playlist?.name ?? "Playlist",
                               currentItemIndex: dest.item?.index,
                               items: items)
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

    /// Trigger a slide of an item in the active playlist (used to start the next song).
    func triggerPlaylistItem(index: Int, cue: Int) async throws {
        if cue <= 0 {
            _ = try await get("playlist/active/presentation/\(index)/trigger")
        } else {
            _ = try await get("playlist/active/presentation/\(index)/\(cue)/trigger")
        }
    }

    /// Raw responses from the endpoints this app uses, for troubleshooting.
    func debugDump() async -> String {
        var out = "LyricFollow debug — \(host):\(port)\n"
        var paths = ["/version", "presentation/slide_index", "playlist/active", "presentation/active"]
        if let data = try? await get("playlist/active"),
           let pl = try? JSONDecoder().decode(PlaylistActiveResponse.self, from: data),
           let u = pl.presentation?.playlist?.uuid {
            paths.append("playlist/\(u)")
        }
        for path in paths {
            out += "\n===== \(path) =====\n"
            do {
                if let d = try await get(path) {
                    out += String(data: d, encoding: .utf8) ?? "(\(d.count) bytes, not text)"
                } else {
                    out += "(empty / not found)"
                }
            } catch {
                out += "ERROR: \(error.localizedDescription)"
            }
            out += "\n"
        }
        return out
    }

    // MARK: - Flattening

    /// ProPresenter lists each group once (document order); the cue index counts through the
    /// arrangement (e.g. V1, C, V2, C, C, B). Expand groups in arrangement order.
    private static func build(_ p: Pres, arrangementUUID override: String?) -> PPPresentation {
        let allGroups = p.groups ?? []
        var orderedGroups = allGroups
        var arrangementName: String? = nil

        var arrUUID = override
        if arrUUID == nil || arrUUID?.isEmpty == true { arrUUID = p.current_arrangement }
        if let arrUUID, !arrUUID.isEmpty,
           let arrangement = p.arrangements?.first(where: { $0.id?.uuid == arrUUID }),
           let groupIDs = arrangement.groups, !groupIDs.isEmpty {
            let byID = Dictionary(allGroups.compactMap { g in g.uuid.map { ($0, g) } }, uniquingKeysWith: { a, _ in a })
            let resolved = groupIDs.compactMap { byID[$0] }
            if !resolved.isEmpty {
                orderedGroups = resolved
                arrangementName = arrangement.id?.name ?? "Arrangement"
            }
        }

        var slides: [PPSlide] = []
        var index = 0
        for group in orderedGroups {
            for s in group.slides ?? [] {
                let text = s.text ?? ""
                slides.append(PPSlide(id: index, text: text, groupName: group.name ?? "",
                                      enabled: s.enabled ?? true, words: LyricText.words(text)))
                index += 1
            }
        }
        return PPPresentation(uuid: p.id?.uuid ?? "", name: p.id?.name ?? "Untitled",
                              arrangementName: arrangementName, slides: slides)
    }

    // MARK: - Wire types (optional/lenient so API version differences don't break decoding)

    private struct VersionResponse: Decodable {
        let name: String?
        let host_description: String?
    }
    private struct PresentationResponse: Decodable { let presentation: Pres? }
    private struct Pres: Decodable {
        let id: PID?
        let groups: [Group]?
        let arrangements: [Arrangement]?
        let current_arrangement: String?

        enum CodingKeys: String, CodingKey { case id, groups, arrangements, current_arrangement }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            id = try? c.decodeIfPresent(PID.self, forKey: .id)
            groups = try c.decodeIfPresent([Group].self, forKey: .groups)
            arrangements = try? c.decodeIfPresent([Arrangement].self, forKey: .arrangements)
            if let str = try? c.decodeIfPresent(String.self, forKey: .current_arrangement) {
                current_arrangement = str
            } else if let obj = try? c.decodeIfPresent(PID.self, forKey: .current_arrangement) {
                current_arrangement = obj.uuid
            } else {
                current_arrangement = nil
            }
        }
    }
    private struct PID: Decodable {
        let uuid: String?
        let name: String?
        let index: Int?
    }
    private struct Arrangement: Decodable {
        let id: PID?
        let groups: [String]?
    }
    private struct Group: Decodable {
        let uuid: String?
        let name: String?
        let slides: [Slide]?

        enum CodingKeys: String, CodingKey { case uuid, name, slides }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            if let s = try? c.decodeIfPresent(String.self, forKey: .uuid) {
                uuid = s
            } else {
                uuid = (try? c.decodeIfPresent(PID.self, forKey: .uuid))?.uuid
            }
            name = try? c.decodeIfPresent(String.self, forKey: .name)
            slides = try c.decodeIfPresent([Slide].self, forKey: .slides)
        }
    }
    private struct Slide: Decodable {
        let enabled: Bool?
        let text: String?
        let label: String?
    }
    private struct PlaylistActiveResponse: Decodable { let presentation: PlaylistDest? }
    private struct PlaylistDest: Decodable {
        let playlist: PID?
        let item: PID?
        let playlist_item: PlaylistItemInfo?

        enum CodingKeys: String, CodingKey { case playlist, item, playlist_item }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            playlist = try? c.decodeIfPresent(PID.self, forKey: .playlist)
            item = try? c.decodeIfPresent(PID.self, forKey: .item)
            playlist_item = try? c.decodeIfPresent(PlaylistItemInfo.self, forKey: .playlist_item)
        }
    }
    private struct PlaylistItemInfo: Decodable { let presentation_info: PresentationInfo? }
    private struct PresentationInfo: Decodable {
        let presentation_uuid: String?
        let arrangement_uuid: String?
        let arrangement_name: String?
    }
    private struct PlaylistResponse: Decodable { let items: [PlaylistEntry]? }
    private struct PlaylistEntry: Decodable {
        let id: PID?
        let type: String?
        let is_hidden: Bool?
        let presentation_info: PresentationInfo?

        enum CodingKeys: String, CodingKey { case id, type, is_hidden, presentation_info }
        init(from decoder: Decoder) throws {
            let c = try decoder.container(keyedBy: CodingKeys.self)
            id = try? c.decodeIfPresent(PID.self, forKey: .id)
            type = try? c.decodeIfPresent(String.self, forKey: .type)
            is_hidden = try? c.decodeIfPresent(Bool.self, forKey: .is_hidden)
            presentation_info = try? c.decodeIfPresent(PresentationInfo.self, forKey: .presentation_info)
        }
    }
    private struct SlideIndexResponse: Decodable { let presentation_index: PIndex? }
    private struct PIndex: Decodable {
        let index: Int?
        let presentation_id: PID?
    }
}
