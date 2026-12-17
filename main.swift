// MyWaveBar Yandex Music — форк MyWaveBar от meduzkin с коллекцией, исполнителями и поиском.
//
// Один бинарник, без зависимостей: неофициальный API Яндекс Музыки
// (тот же, что у yandex-music-downloader/ymdl.py), стрим mp3 через AVPlayer.
// Токен ищется в: $YANDEX_MUSIC_TOKEN → ~/.config/ymdl/token → ~/.secrets/yandex-music.
//
// UI: иконка+трек+время в трее; левый клик — попап с обложкой/контролами;
// правый клик — меню; «булавка» превращает попап в плавающий always-on-top виджет.

import AppKit
import AVFoundation
import Combine
import CryptoKit
import MediaPlayer
import ServiceManagement
import SwiftUI

let APP_VERSION = "0.12.0"
let API_BASE = "https://api.music.yandex.net"
let SIGN_SECRET = "XGRlBW9FXlekgbPrRHuSiA"
let DEFAULT_STATION = "user:onyourwave"
let REPO_SLUG = "westakofgit/mywavebar"
let OAUTH_URL = "https://oauth.yandex.ru/authorize?response_type=token&client_id=23cabbbdc6cd418abb4b39c32c41195d"

// MARK: - Token

enum TokenStore {
    static let primaryPath = NSString(string: "~/.config/ymdl/token").expandingTildeInPath
    static let fallbackPath = NSString(string: "~/.secrets/yandex-music").expandingTildeInPath

    static func load() -> String? {
        if let env = ProcessInfo.processInfo.environment["YANDEX_MUSIC_TOKEN"],
           !env.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return env.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        for path in [primaryPath, fallbackPath] {
            if let s = try? String(contentsOfFile: path, encoding: .utf8) {
                let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
                if !t.isEmpty { return t }
            }
        }
        return nil
    }

    static func save(_ token: String) throws {
        let dir = (primaryPath as NSString).deletingLastPathComponent
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        try token.write(toFile: primaryPath, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: primaryPath)
    }
}

// MARK: - API models

/// id у Яндекса приходит то числом, то строкой — нормализуем в String.
struct FlexID: Codable, Hashable {
    let value: String
    init(value: String) { self.value = value }

    func encode(to encoder: Encoder) throws {
        var c = encoder.singleValueContainer()
        try c.encode(value)
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.singleValueContainer()
        if let i = try? c.decode(Int.self) { value = String(i) }
        else { value = try c.decode(String.self) }
    }
}

struct YMEnvelope<T: Decodable>: Decodable { let result: T }

struct APIArtist: Codable { let id: FlexID?; let name: String? }

struct YMArtist: Codable, Identifiable {
    struct Cover: Codable { let uri: String? }
    let id: FlexID
    let name: String
    let cover: Cover?
    let ogImage: String?

    var photoURL: URL? {
        guard let raw = cover?.uri ?? ogImage, !raw.isEmpty else { return nil }
        let path = raw.replacingOccurrences(of: "%%", with: "100x100")
        return URL(string: path.hasPrefix("https://") ? path : "https://" + path)
    }
}

/// В коллекции с временными метками данные лежат внутри artist, в поиске — на верхнем уровне.
struct ArtistEntry: Decodable {
    enum CodingKeys: String, CodingKey { case artist }
    let artist: YMArtist?

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        if container.contains(.artist) { artist = try? container.decode(YMArtist.self, forKey: .artist) }
        else { artist = try? YMArtist(from: decoder) }
    }
}

struct ArtistTracks: Decodable {
    struct Pager: Decodable { let total: Int; let perPage: Int? }
    let tracks: [APITrack]
    let pager: Pager?
}

struct YMAlbum: Codable, Identifiable {
    let id: FlexID
    let title: String
    let version: String?
    let coverUri: String?
    let releaseDate: String?
    let year: Int?
    let trackCount: Int?
    var artists: [APIArtist]? = nil

    var name: String {
        guard let version, !version.isEmpty else { return title }
        return "\(title) (\(version))"
    }

    var dateKey: String {
        if let releaseDate, releaseDate.count >= 10 { return String(releaseDate.prefix(10)) }
        return year.map { "\($0)-00-00" } ?? ""
    }

    var coverURL: URL? {
        guard let coverUri else { return nil }
        let path = coverUri.replacingOccurrences(of: "%%", with: "100x100")
        return URL(string: path.hasPrefix("https://") ? path : "https://" + path)
    }
}

struct ArtistAlbums: Decodable {
    let albums: [YMAlbum]
    let pager: ArtistTracks.Pager?
}

struct AlbumContents: Decodable { let volumes: [[APITrack?]]? }

struct APIAlbum: Decodable {
    let id: FlexID?
    let title: String?
}

struct APITrack: Decodable {
    let id: FlexID
    let available: Bool?
    let title: String?
    let durationMs: Int?
    let coverUri: String?
    let artists: [APIArtist]?
    let albums: [APIAlbum]?
}

struct RotorSeqItem: Decodable {
    let track: APITrack
    let liked: Bool?
}

struct RotorTracksResult: Decodable {
    let batchId: String?
    let sequence: [RotorSeqItem]
}

struct DownloadInfoItem: Decodable {
    let codec: String?
    let bitrateInKbps: Int?
    let downloadInfoUrl: String?
}

struct DirectLinkInfo: Decodable {
    let s: String
    let ts: String
    let path: String
    let host: String
}

struct AccountStatusResult: Decodable {
    struct Account: Decodable {
        let uid: Int?
        let displayName: String?
    }
    struct Plus: Decodable { let hasPlus: Bool? }
    let account: Account
    let plus: Plus?
}

struct TrackReference: Decodable {
    let id: FlexID?
    let track: APITrack?
    var trackID: String? { track?.id.value ?? id?.value }
}

struct LikesResult: Decodable {
    struct Library: Decodable {
        let tracks: [TrackReference]?
    }
    let library: Library?
}

struct YMPlaylist: Codable, Identifiable, Hashable {
    struct Owner: Codable, Hashable { let uid: FlexID?; let name: String?; let login: String? }
    let owner: Owner?
    let uid: FlexID?
    let kind: FlexID?
    let playlistUuid: String?
    let title: String?
    let trackCount: Int?

    var ownerID: String? { owner?.uid?.value ?? uid?.value }
    var favoriteID: String? {
        guard let ownerID, !ownerID.isEmpty, let kind = kind?.value, !kind.isEmpty else { return nil }
        return "\(ownerID):\(kind)"
    }
    var id: String { playlistUuid ?? "\(ownerID ?? ""):\(kind?.value ?? "")" }
    var name: String { title ?? "Без названия" }
}

enum FavoriteKind: String { case artist, playlist }

enum LibraryFavorite {
    case artist(YMArtist)
    case playlist(YMPlaylist)

    var kind: FavoriteKind {
        switch self {
        case .artist: return .artist
        case .playlist: return .playlist
        }
    }

    var id: String? {
        switch self {
        case .artist(let artist): return artist.id.value
        case .playlist(let playlist): return playlist.favoriteID
        }
    }
}

/// Закрепления в Яндекс Музыке не зависят от отметок «Нравится».
struct MusicPin: Identifiable {
    let source: TrackList.Source
    let id: String
    let kind: String
    let parameters: [String: Int]
    let title: String
    let imageURL: URL?

    init?(_ source: TrackList.Source, playlistImage: URL? = nil) {
        self.source = source
        switch source {
        case .artist(let artist):
            guard let number = Int(artist.id.value) else { return nil }
            kind = "artist"
            id = "artist:\(number)"
            parameters = ["id": number]
            title = artist.name
            imageURL = artist.photoURL
        case .album(let album):
            guard let number = Int(album.id.value) else { return nil }
            kind = "album"
            id = "album:\(number)"
            parameters = ["id": number]
            title = album.name
            imageURL = album.coverURL
        case .playlist(let playlist):
            guard let uid = playlist.ownerID.flatMap(Int.init),
                  let number = playlist.kind.flatMap({ Int($0.value) }) else { return nil }
            kind = "playlist"
            id = "playlist:\(uid):\(number)"
            parameters = ["uid": uid, "kind": number]
            title = playlist.name
            imageURL = playlistImage
        default: return nil
        }
    }
}

private struct PinsResult: Decodable { let pins: [PinEntry] }

private struct PinEntry: Decodable {
    struct Cover: Decodable { let uri: String?; let itemsUri: [String]? }
    struct Fields: Decodable {
        let id, uid, kind: FlexID?
        let name, title, playlistUuid, coverUri: String?
        let cover: Cover?
    }
    enum CodingKeys: String, CodingKey { case type, data }
    let pin: MusicPin?

    init(from decoder: Decoder) throws {
        // Неизвестный тип или недоступный объект не должен скрывать остальные закрепления.
        guard let c = try? decoder.container(keyedBy: CodingKeys.self),
              let type = try? c.decode(String.self, forKey: .type),
              let data = try? c.decode(Fields.self, forKey: .data) else { pin = nil; return }
        let uri = [data.cover?.uri, data.coverUri, data.cover?.itemsUri?.first]
            .compactMap { $0 }.first { !$0.isEmpty }
        switch type {
        case "artist_item", "artist":
            guard let id = data.id, let name = data.name ?? data.title else { pin = nil; return }
            pin = MusicPin(.artist(YMArtist(id: id, name: name, cover: nil, ogImage: uri)))
        case "album_item", "album":
            guard let id = data.id, let title = data.title else { pin = nil; return }
            pin = MusicPin(.album(YMAlbum(id: id, title: title, version: nil, coverUri: uri,
                                          releaseDate: nil, year: nil, trackCount: nil)))
        case "playlist_item", "playlist":
            let playlist = YMPlaylist(owner: nil, uid: data.uid, kind: data.kind,
                                      playlistUuid: data.playlistUuid, title: data.title, trackCount: nil)
            let image = uri.flatMap { raw -> URL? in
                let path = raw.replacingOccurrences(of: "%%", with: "100x100")
                return URL(string: path.hasPrefix("https://") ? path : "https://" + path)
            }
            pin = MusicPin(.playlist(playlist), playlistImage: image)
        default: pin = nil
        }
    }
}

struct SavedPlaylist: Decodable { let playlist: YMPlaylist? }
struct PlaylistContents: Decodable {
    let tracks: [TrackReference]?
    let trackCount: Int?
    let revision: Int?
}

struct MusicSearch: Decodable {
    struct Matches<Item: Decodable>: Decodable {
        let total: Int?
        let perPage: Int?
        let results: [Item]?

        func hasMore(after page: Int) -> Bool {
            guard let results, !results.isEmpty else { return false }
            return (page + 1) * max(perPage ?? results.count, 1) < (total ?? 0)
        }
    }
    let tracks: Matches<APITrack>?
    let artists: Matches<ArtistEntry>?
    let albums: Matches<YMAlbum>?
    let playlists: Matches<YMPlaylist>?
}

// MARK: - Track (доменная модель)

struct Track: Identifiable, Equatable, Codable {
    let id: String
    let title: String
    let artist: String
    let performers: [YMArtist]
    let album: String
    let durationSec: Double
    let coverUri: String?
    let albumId: String?
    var queuedInRadio = false
    var requestedNext: Bool?

    static func == (a: Track, b: Track) -> Bool { a.id == b.id }

    init(api t: APITrack) {
        self.init(api: t, albumInfo: nil)
    }

    init(api t: APITrack, albumInfo: YMAlbum?) {
        id = t.id.value
        title = t.title ?? "Без названия"
        artist = (t.artists ?? []).compactMap { $0.name }.joined(separator: ", ")
        performers = (t.artists ?? []).compactMap {
            guard let id = $0.id, let name = $0.name, !name.isEmpty else { return nil }
            return YMArtist(id: id, name: name, cover: nil, ogImage: nil)
        }
        album = albumInfo?.name ?? t.albums?.first?.title ?? ""
        durationSec = Double(t.durationMs ?? 0) / 1000.0
        coverUri = t.coverUri ?? albumInfo?.coverUri
        albumId = albumInfo?.id.value ?? t.albums?.first?.id?.value
    }

    var linkedAlbum: YMAlbum? {
        guard let albumId else { return nil }
        return YMAlbum(id: FlexID(value: albumId), title: album.isEmpty ? title : album,
                       version: nil, coverUri: coverUri, releaseDate: nil, year: nil, trackCount: nil)
    }

    /// Страница трека на music.yandex.ru («полнобраузерный режим»).
    var webURL: URL? {
        if let a = albumId {
            return URL(string: "https://music.yandex.ru/album/\(a)/track/\(id)")
        }
        return URL(string: "https://music.yandex.ru/track/\(id)")
    }

    func coverURL(size: Int) -> URL? {
        guard let raw = coverUri else { return nil }
        return URL(string: "https://" + raw.replacingOccurrences(of: "%%", with: "\(size)x\(size)"))
    }
}

// MARK: - API client

enum YMError: LocalizedError {
    case noToken
    case http(Int, String)
    case badResponse(String)

    var errorDescription: String? {
        switch self {
        case .noToken: return "Нет токена"
        case .http(let code, let ctx): return code == 401 ? "Токен не принят (401)" : "HTTP \(code): \(ctx)"
        case .badResponse(let ctx): return "Странный ответ API: \(ctx)"
        }
    }
}

final class YMClient {
    var token: String
    private(set) var uid: Int = 0

    init(token: String) { self.token = token }

    private func request(_ url: URL, method: String = "GET", jsonBody: [String: Any]? = nil,
                         form: [URLQueryItem]? = nil) async throws -> Data {
        var req = URLRequest(url: url, timeoutInterval: 15)
        req.httpMethod = method
        req.setValue("OAuth \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("MyWaveBar/\(APP_VERSION)", forHTTPHeaderField: "User-Agent")
        req.setValue("ru", forHTTPHeaderField: "Accept-Language")
        if let body = jsonBody {
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
        } else if let form {
            var fields = URLComponents()
            fields.queryItems = form
            req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            req.httpBody = fields.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B").data(using: .utf8)
        }
        let (data, resp) = try await URLSession.shared.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(code) else {
            let snippet = String(data: data.prefix(200), encoding: .utf8) ?? ""
            throw YMError.http(code, snippet)
        }
        return data
    }

    private func getJSON<T: Decodable>(_ path: String, query: [URLQueryItem] = [], as type: T.Type) async throws -> T {
        guard var components = URLComponents(string: API_BASE + path) else { throw YMError.badResponse(path) }
        if !query.isEmpty {
            components.queryItems = query
            components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        }
        guard let url = components.url else { throw YMError.badResponse(path) }
        let data = try await request(url)
        return try JSONDecoder().decode(YMEnvelope<T>.self, from: data).result
    }

    func accountStatus() async throws -> AccountStatusResult {
        let st = try await getJSON("/account/status", as: AccountStatusResult.self)
        uid = st.account.uid ?? 0
        return st
    }

    func waveTracks(station: String, queueAfter trackId: String?) async throws -> RotorTracksResult {
        var path = "/rotor/station/\(station)/tracks?settings2=true"
        if let t = trackId { path += "&queue=\(t)" }
        return try await getJSON(path, as: RotorTracksResult.self)
    }

    func relatedTracks(after seed: String) async throws -> RotorTracksResult {
        // Если у новой станции ещё нет очереди, запрашиваем её первую порцию без курсора.
        for cursor in [Optional(seed), nil] {
            try Task.checkCancellation()
            guard let result = try? await waveTracks(station: "track:\(seed)", queueAfter: cursor) else { continue }
            var seen: Set<String> = [seed]
            let songs = result.sequence.filter { $0.track.available != false && seen.insert($0.track.id.value).inserted }
            if !songs.isEmpty { return RotorTracksResult(batchId: result.batchId, sequence: songs) }
        }
        throw YMError.badResponse("нет похожих треков")
    }

    /// Фидбек ротору — важен, чтобы волна адаптировалась. Ошибки глотаем.
    func feedback(station: String, type: String, batchId: String?, trackId: String? = nil, playedSec: Double? = nil) async {
        var path = "/rotor/station/\(station)/feedback"
        if let b = batchId, let enc = b.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) {
            path += "?batch-id=\(enc)"
        }
        guard let url = URL(string: API_BASE + path) else { return }
        var body: [String: Any] = [
            "type": type,
            "timestamp": Date().timeIntervalSince1970,
            "from": "mobile-radio-" + station.replacingOccurrences(of: ":", with: "-"),
        ]
        if let t = trackId { body["trackId"] = t }
        if let p = playedSec { body["totalPlayedSeconds"] = p }
        _ = try? await request(url, method: "POST", jsonBody: body)
    }

    func directURL(trackId: String) async throws -> URL {
        let infos = try await getJSON("/tracks/\(trackId)/download-info", as: [DownloadInfoItem].self)
        let best = infos
            .filter { $0.codec == "mp3" && $0.downloadInfoUrl != nil }
            .max { ($0.bitrateInKbps ?? 0) < ($1.bitrateInKbps ?? 0) }
        guard let info = best, let infoUrlStr = info.downloadInfoUrl,
              let infoUrl = URL(string: infoUrlStr + "&format=json") else {
            throw YMError.badResponse("нет mp3 в download-info")
        }
        let data = try await request(infoUrl)
        let link = try JSONDecoder().decode(DirectLinkInfo.self, from: data)
        let signSrc = SIGN_SECRET + String(link.path.dropFirst()) + link.s
        let sign = Insecure.MD5.hash(data: Data(signSrc.utf8)).map { String(format: "%02x", $0) }.joined()
        guard let url = URL(string: "https://\(link.host)/get-mp3/\(sign)/\(link.ts)\(link.path)") else {
            throw YMError.badResponse("не собрался прямой URL")
        }
        return url
    }

    func library(_ kind: String) async throws -> [TrackReference] {
        let res = try await getJSON("/users/\(uid)/\(kind)/tracks", as: LikesResult.self)
        return res.library?.tracks ?? []
    }

    func ownPlaylists() async throws -> [YMPlaylist] {
        try await getJSON("/users/\(uid)/playlists/list", as: [YMPlaylist].self)
    }

    func savedPlaylists() async throws -> [YMPlaylist] {
        let saved = try await getJSON("/users/\(uid)/likes/playlists", as: [SavedPlaylist].self)
        return saved.compactMap(\.playlist)
    }

    func musicPins() async throws -> [MusicPin] {
        let result = try await getJSON("/pins", as: PinsResult.self)
        var seen = Set<String>()
        return result.pins.compactMap(\.pin).filter { seen.insert($0.id).inserted }
    }

    func setMusicPin(_ pin: MusicPin, on: Bool) async throws -> MusicPin? {
        guard let url = URL(string: API_BASE + "/pin/" + pin.kind) else { throw YMError.badResponse("pin") }
        let data = try await request(url, method: on ? "PUT" : "DELETE", jsonBody: pin.parameters)
        let decoder = JSONDecoder()
        if on, let saved = try? decoder.decode(YMEnvelope<PinEntry>.self, from: data).result.pin,
           saved.id == pin.id { return saved }
        if !on, (try? decoder.decode(YMEnvelope<String>.self, from: data).result) == "ok" { return nil }
        let saved = try await musicPins().first { $0.id == pin.id }
        guard (saved != nil) == on else { throw YMError.badResponse("изменение закреплений не подтверждено") }
        return saved
    }

    func setFavorite(_ kind: FavoriteKind, id: String, on: Bool) async throws {
        let action = on ? "add-multiple" : "remove"
        let path = "/users/\(uid)/likes/\(kind.rawValue)s/\(action)"
        guard let url = URL(string: API_BASE + path) else { throw YMError.badResponse(path) }
        let data = try await request(url, method: "POST", form: [
            URLQueryItem(name: "\(kind.rawValue)-ids", value: id)
        ])
        guard try JSONDecoder().decode(YMEnvelope<String>.self, from: data).result == "ok" else {
            throw YMError.badResponse("Яндекс не подтвердил изменение избранного")
        }
    }

    func playlistTracks(_ playlist: YMPlaylist) async throws -> [TrackReference] {
        let path: String
        if let kind = playlist.kind?.value {
            path = "/users/\(playlist.ownerID ?? String(uid))/playlists/\(kind)"
        } else if let uuid = playlist.playlistUuid {
            path = "/playlist/\(uuid)"
        } else {
            throw YMError.badResponse("нет идентификатора плейлиста")
        }
        let result = try await getJSON(path, as: PlaylistContents.self)
        return result.tracks ?? []
    }

    func canEdit(_ playlist: YMPlaylist) -> Bool {
        guard let kind = playlist.kind?.value, Int(kind) != nil, kind != "3" else { return false }
        return playlist.ownerID == nil || playlist.ownerID == String(uid)
    }

    /// Используем актуальную ревизию, чтобы не перезаписывать изменения с других устройств.
    func add(_ track: Track, to playlist: YMPlaylist) async throws -> Bool {
        guard canEdit(playlist), let kind = playlist.kind?.value, let albumID = track.albumId else {
            throw YMError.badResponse("плейлист или альбом недоступен")
        }
        let path = "/users/\(uid)/playlists/\(kind)"
        let contents = try await getJSON(path, as: PlaylistContents.self)
        if contents.tracks?.contains(where: { $0.trackID == track.id }) == true { return false }
        guard let revision = contents.revision, let url = URL(string: API_BASE + path + "/change") else {
            throw YMError.badResponse("не удалось получить версию плейлиста")
        }
        let insertion: [String: Any] = [
            "op": "insert", "at": contents.trackCount ?? contents.tracks?.count ?? 0,
            "tracks": [["id": track.id, "albumId": albumID]]
        ]
        let diff = try JSONSerialization.data(withJSONObject: [insertion])
        try Task.checkCancellation()
        let data = try await request(url, method: "POST", form: [
            URLQueryItem(name: "kind", value: kind),
            URLQueryItem(name: "revision", value: String(revision)),
            URLQueryItem(name: "diff", value: String(decoding: diff, as: UTF8.self))
        ])
        let result = try JSONDecoder().decode(YMEnvelope<PlaylistContents>.self, from: data).result
        guard (result.revision ?? 0) > revision || result.tracks?.contains(where: { $0.trackID == track.id }) == true else {
            throw YMError.badResponse("Яндекс не подтвердил добавление")
        }
        return true
    }

    /// Яндекс может вернуть только ID, а /tracks — другой порядок или пропуски.
    func resolve(_ entries: ArraySlice<TrackReference>) async throws -> [Track] {
        let ids = entries.compactMap { $0.track == nil ? $0.trackID : nil }
        var details = [String: APITrack]()
        if !ids.isEmpty {
            let query = [URLQueryItem(name: "track-ids", value: ids.joined(separator: ","))]
            let items = try await getJSON("/tracks", query: query, as: [APITrack?].self)
            for case let item? in items { details[item.id.value] = item }
        }
        return entries.compactMap { entry in
            guard let item = entry.track ?? entry.trackID.flatMap({ details[$0] }),
                  item.available != false else { return nil }
            return Track(api: item)
        }
    }

    private func search(_ text: String, type: String, page: Int) async throws -> MusicSearch {
        try await getJSON("/search", query: [
            URLQueryItem(name: "text", value: text),
            URLQueryItem(name: "type", value: type),
            URLQueryItem(name: "page", value: String(page))
        ], as: MusicSearch.self)
    }

    func searchTracks(_ text: String, page: Int) async throws -> (tracks: [Track], more: Bool) {
        let matches = try await search(text, type: "track", page: page).tracks
        let items = matches?.results ?? []
        return (items.filter { $0.available != false }.map(Track.init(api:)), matches?.hasMore(after: page) == true)
    }

    func searchAlbums(_ text: String, page: Int) async throws -> (albums: [YMAlbum], more: Bool) {
        let matches = try await search(text, type: "album", page: page).albums
        return (matches?.results ?? [], matches?.hasMore(after: page) == true)
    }

    func searchPlaylists(_ text: String, page: Int) async throws -> (playlists: [YMPlaylist], more: Bool) {
        let matches = try await search(text, type: "playlist", page: page).playlists
        let items = (matches?.results ?? []).filter { $0.favoriteID != nil }
        return (items, matches?.hasMore(after: page) == true)
    }

    func artists(query: String?, page: Int) async throws -> (artists: [YMArtist], more: Bool) {
        if let query {
            let matches = try await search(query, type: "artist", page: page).artists
            return ((matches?.results ?? []).compactMap(\.artist), matches?.hasMore(after: page) == true)
        }
        let saved = try await getJSON("/users/\(uid)/likes/artists?with-timestamps=true", as: [ArtistEntry].self)
        return (saved.compactMap(\.artist), false)
    }

    func artistTracks(_ artist: YMArtist, page: Int) async throws -> (tracks: [Track], more: Bool) {
        let size = 50
        let result = try await getJSON("/artists/\(artist.id.value)/tracks?page=\(page)&page-size=\(size)",
                                       as: ArtistTracks.self)
        let more = result.pager.map { (page + 1) * max($0.perPage ?? size, 1) < $0.total }
            ?? (result.tracks.count == size)
        return (result.tracks.filter { $0.available != false }.map(Track.init(api:)), !result.tracks.isEmpty && more)
    }

    func albums(_ artist: YMArtist, page: Int) async throws -> (albums: [YMAlbum], more: Bool) {
        let size = 50
        let path = "/artists/\(artist.id.value)/direct-albums?sort-by=year&page=\(page)&page-size=\(size)"
        let result = try await getJSON(path, as: ArtistAlbums.self)
        let more = result.pager.map { (page + 1) * max($0.perPage ?? size, 1) < $0.total }
            ?? (result.albums.count == size)
        return (result.albums, more)
    }

    func albumTracks(_ album: YMAlbum) async throws -> [Track] {
        let result = try await getJSON("/albums/\(album.id.value)/with-tracks", as: AlbumContents.self)
        return (result.volumes ?? []).joined().compactMap { item in
            guard let item, item.available != false else { return nil }
            return Track(api: item, albumInfo: album)
        }
    }

    func setLike(trackId: String, liked: Bool) async throws {
        try await setMark(list: "likes", trackId: trackId, on: liked)
    }

    func setDislike(trackId: String, disliked: Bool) async throws {
        try await setMark(list: "dislikes", trackId: trackId, on: disliked)
    }

    private func setMark(list: String, trackId: String, on: Bool) async throws {
        let action = on ? "add-multiple" : "remove"
        guard var comps = URLComponents(string: API_BASE + "/users/\(uid)/\(list)/tracks/\(action)") else { return }
        comps.queryItems = [URLQueryItem(name: "track-ids", value: trackId)]
        guard let url = comps.url else { return }
        var req = URLRequest(url: url, timeoutInterval: 15)
        req.httpMethod = "POST"
        req.setValue("OAuth \(token)", forHTTPHeaderField: "Authorization")
        let (_, resp) = try await URLSession.shared.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(code) else { throw YMError.http(code, "like") }
    }
}

// MARK: - Коллекция

/// Плеер удерживает выбранный список, даже когда попап закрыт или открыт другой раздел.
@MainActor
final class TrackList: ObservableObject, Identifiable {
    enum Source: Codable {
        case favorites
        case playlist(YMPlaylist)
        case artist(YMArtist)
        case album(YMAlbum)
        case search(String)
        case queue
    }

    struct Snapshot: Codable {
        let source: Source
        let tracks: [Track]
        let remainingIDs: [String]?
        let page: Int
        let more: Bool
        let edited: Bool
    }

    let client: YMClient
    let source: Source
    @Published private(set) var tracks: [Track] = []
    @Published private(set) var more = true
    @Published private(set) var failure: String?
    private var entries: ArraySlice<TrackReference>?
    private var page = 0
    private var request: Task<Void, Never>?
    private(set) var edited = false

    init(client: YMClient, source: Source, entries: [TrackReference]? = nil) {
        self.client = client
        self.source = source
        self.entries = entries.map { $0[...] }
    }

    var snapshot: Snapshot {
        Snapshot(source: source, tracks: tracks, remainingIDs: entries?.compactMap(\.trackID),
                 page: page, more: more, edited: edited)
    }

    convenience init(client: YMClient, snapshot: Snapshot) {
        self.init(client: client, source: snapshot.source,
                  entries: snapshot.remainingIDs?.map { TrackReference(id: FlexID(value: $0), track: nil) })
        tracks = snapshot.tracks
        page = snapshot.page
        more = snapshot.more
        edited = snapshot.edited
    }

    convenience init(client: YMClient, first track: Track) {
        self.init(client: client, source: .queue)
        tracks = [track]
        more = false
    }

    /// Очередь отделяется от исходной подборки при первом ручном изменении.
    func insertingNext(_ track: Track, after index: Int, order: inout [Int]?) -> TrackList {
        let copy = TrackList(client: client, source: source)
        copy.edited = true
        copy.page = page
        copy.more = more
        copy.entries = entries
        copy.tracks = tracks
        if var indices = order, let current = indices.firstIndex(of: index) {
            let next = current + 1
            let slot: Int
            if let found = indices[next...].firstIndex(where: { tracks[$0].id == track.id }) {
                slot = indices.remove(at: found)
            } else {
                slot = copy.tracks.count
                copy.tracks.append(track)
            }
            indices.insert(slot, at: next)
            copy.tracks[slot].requestedNext = true
            order = indices
        } else {
            let next = index + 1
            if let found = tracks[next...].firstIndex(of: track) { copy.tracks.remove(at: found) }
            copy.tracks.insert(track, at: next)
            copy.tracks[next].requestedNext = true
        }
        if copy.tracks.count > tracks.count,
           let duplicate = copy.entries?.firstIndex(where: { $0.trackID == track.id }) {
            copy.entries?.remove(at: duplicate)
        }
        return copy
    }

    var title: String {
        switch source {
        case .favorites: return "Мне нравится"
        case .playlist(let playlist): return playlist.name
        case .artist(let artist): return artist.name
        case .album(let album): return album.name
        case .search(let query): return "Поиск · \(query)"
        case .queue: return "Очередь"
        }
    }

    func loadMore() async {
        // Прокрутка списка и автопереход на следующий трек могут запросить одну страницу.
        if let request { await request.value; return }
        guard more else { return }
        failure = nil
        let task = Task {
            defer { request = nil }
            do {
                let count = tracks.count
                repeat {
                    switch source {
                    case .search(let query):
                        let result = try await client.searchTracks(query, page: page)
                        tracks.append(contentsOf: result.tracks)
                        more = result.more
                        page += 1
                    case .artist(let artist):
                        let result = try await client.artistTracks(artist, page: page)
                        tracks.append(contentsOf: result.tracks)
                        more = result.more
                        page += 1
                    case .album(let album):
                        tracks = try await client.albumTracks(album)
                        more = false
                    case .queue:
                        more = false
                    case .favorites, .playlist:
                        if entries == nil {
                            if case .playlist(let playlist) = source {
                                entries = try await client.playlistTracks(playlist)[...]
                            } else {
                                entries = try await client.library("likes")[...]
                            }
                        }
                        guard let rest = entries else { more = false; return }
                        let chunk = rest.prefix(100)
                        let resolved = try await client.resolve(chunk)
                        tracks.append(contentsOf: resolved)
                        entries = rest.dropFirst(chunk.count)
                        more = rest.count > chunk.count
                    }
                } while more && tracks.count == count
            } catch {
                failure = error.localizedDescription
            }
        }
        request = task
        await task.value
    }
}

// MARK: - Player model

private struct PlaybackSnapshot: Codable {
    let track: Track
    let elapsed: Double
    let ended: Bool
    let list: TrackList.Snapshot?
    let index: Int
    let shuffledOrder: [Int]?
    let shuffleThrough: Int
    let station: String
    let seed: String?
    let queue: [Track]
    let history: [Track]
}

@MainActor
final class PlayerModel: ObservableObject {
    enum Destination {
        case artist(YMArtist, TrackList)
        case album(TrackList)
        case playlist(TrackList)
        case addToPlaylist(Track)
    }
    enum Phase {
        case needToken
        case idle          // токен ок, волна не запущена
        case loading
        case playing
        case paused
        case error(String)
    }

    @Published var phase: Phase = .needToken
    @Published var current: Track?
    @Published var elapsed: Double = 0
    @Published var artwork: NSImage?
    @Published var likedIds: Set<String> = []
    @Published var dislikedIds: Set<String> = []
    @Published private(set) var favorites: TrackList?
    @Published private(set) var activeList: TrackList?
    @Published private(set) var listIndex = 0
    @Published private(set) var startingList: TrackList?
    @Published private(set) var shuffledOrder: [Int]?
    @Published var autoplaySimilar = UserDefaults.standard.object(forKey: "autoplaySimilar") as? Bool ?? true {
        didSet { UserDefaults.standard.set(autoplaySimilar, forKey: "autoplaySimilar") }
    }
    private var shuffleUpdates: AnyCancellable?
    private var shuffleThrough = 0
    @Published var station: String = DEFAULT_STATION
    @Published var seedTitle: String?
    @Published var volume: Float = UserDefaults.standard.object(forKey: "volume") as? Float ?? 0.8
    @Published var statusLine: String = ""
    @Published var isScrubbing = false
    @Published var destinations: [Destination] = []
    @Published private(set) var playlistRevision = 0
    @Published private(set) var addingTrack = false
    @Published private(set) var savedArtists: [YMArtist]?
    @Published private(set) var savedPlaylists: [YMPlaylist]?
    @Published private(set) var favoriteErrors = Set<FavoriteKind>()
    @Published private(set) var pendingFavorites = Set<String>()
    private var loadingFavorites = Set<FavoriteKind>()
    @Published private(set) var musicPins: [MusicPin]?
    @Published private(set) var pinsFailed = false
    @Published private(set) var loadingPins = false
    @Published private(set) var changingPin: String?
    private var lastSavedSecond = 0

    var onTick: (() -> Void)?   // AppDelegate обновляет тайтл в трее

    private var client: YMClient?
    private let player = AVPlayer()
    private var queue: [Track] = []
    private var history: [Track] = []
    private var batchId: String?
    private var timer: Timer?
    private var endObserver: NSObjectProtocol?
    private var artworkTask: Task<Void, Never>?
    private var waveStarted = false
    private var waveID = UUID()
    private var itemID = UUID()

    var isPlaying: Bool { if case .playing = phase { return true }; return false }
    var playbackAdvancing: Bool { isPlaying && player.timeControlStatus == .playing }
    var hasToken: Bool { client != nil }
    var currentLiked: Bool { current.map { likedIds.contains($0.id) } ?? false }
    var currentDisliked: Bool { current.map { dislikedIds.contains($0.id) } ?? false }
    var isTrackStation: Bool { station != DEFAULT_STATION }

    init() {
        player.volume = volume
        setupRemoteCommands()
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        timer?.tolerance = 0.2
    }

    // MARK: bootstrap / token

    func bootstrap() {
        guard let token = TokenStore.load() else {
            phase = .needToken
            onTick?()
            return
        }
        adopt(token: token, persist: false)
    }

    func resetToken() {
        savePlayback()
        destinations.removeAll()
        addingTrack = false
        savedArtists = nil
        savedPlaylists = nil
        favoriteErrors.removeAll()
        pendingFavorites.removeAll()
        loadingFavorites.removeAll()
        musicPins = nil
        pinsFailed = false
        loadingPins = false
        changingPin = nil
        stopItem()
        startingList = nil
        clearShuffle()
        waveID = UUID()
        waveStarted = false
        station = DEFAULT_STATION
        seedTitle = nil
        batchId = nil
        queue.removeAll()
        history.removeAll()
        activeList = nil
        favorites = nil
        current = nil
        artwork = nil
        likedIds.removeAll()
        dislikedIds.removeAll()
        updateNowPlaying()
        client = nil
        phase = .needToken
        statusLine = ""
        onTick?()
    }

    func adopt(token: String, persist: Bool) {
        let c = YMClient(token: token)
        client = c
        phase = .loading
        statusLine = "Проверяю токен…"
        Task {
            do {
                let st = try await c.accountStatus()
                guard client === c else { return }
                guard c.uid != 0 else { throw YMError.badResponse("нет идентификатора аккаунта") }
                if persist { try TokenStore.save(token) }
                let plus = st.plus?.hasPlus == true ? " · Плюс ✓" : ""
                statusLine = "Аккаунт: \(st.account.displayName ?? String(c.uid))\(plus)"
                async let likes = try? c.library("likes")
                async let dislikes = try? c.library("dislikes")
                let (liked, disliked) = await (likes, dislikes)
                guard client === c else { return }
                likedIds = Set((liked ?? []).compactMap(\.trackID))
                dislikedIds = Set((disliked ?? []).compactMap(\.trackID))
                favorites = TrackList(client: c, source: .favorites, entries: liked)
                phase = .idle
                restorePlayback(for: c)
                refreshMusicPins()
            } catch {
                guard client === c else { return }
                client = nil
                phase = .needToken
                statusLine = "Токен не подошёл: \(error.localizedDescription)"
            }
            onTick?()
        }
    }

    // MARK: Локальная позиция и очередь

    private func playbackFile(_ uid: Int) throws -> URL {
        let fm = FileManager.default
        let base = try fm.url(for: .applicationSupportDirectory, in: .userDomainMask,
                              appropriateFor: nil, create: true)
        let dir = base.appendingPathComponent("io.github.westakofgit.mywavebar", isDirectory: true)
        try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return dir.appendingPathComponent("playback-\(uid).json")
    }

    private func savePosition(_ uid: Int, _ track: Track) {
        lastSavedSecond = Int(elapsed)
        UserDefaults.standard.set(["id": track.id, "seconds": elapsed], forKey: "position.\(uid)")
    }

    func savePlayback() {
        guard let c = client, c.uid != 0, let current, elapsed.isFinite else { return }
        let ended: Bool
        if case .idle = phase { ended = true } else { ended = false }
        let state = PlaybackSnapshot(track: current, elapsed: elapsed, ended: ended,
                                     list: activeList?.snapshot, index: listIndex,
                                     shuffledOrder: shuffledOrder, shuffleThrough: shuffleThrough,
                                     station: station, seed: seedTitle, queue: queue, history: history)
        do {
            let file = try playbackFile(c.uid)
            try JSONEncoder().encode(state).write(to: file, options: .atomic)
            savePosition(c.uid, current)
        } catch {
            statusLine = "Не удалось сохранить очередь на Mac"
        }
    }

    private func restorePlayback(for c: YMClient) {
        guard let file = try? playbackFile(c.uid), let data = try? Data(contentsOf: file),
              let state = try? JSONDecoder().decode(PlaybackSnapshot.self, from: data) else { return }
        if let saved = state.list {
            guard saved.tracks.indices.contains(state.index), saved.tracks[state.index] == state.track else { return }
            let list = TrackList(client: c, snapshot: saved)
            activeList = list
            listIndex = state.index
            if let order = state.shuffledOrder, order.count == list.tracks.count,
               Set(order) == Set(list.tracks.indices) {
                installShuffle(order, for: list, through: state.shuffleThrough)
            }
        } else {
            station = state.station
            seedTitle = state.seed
            queue = state.queue
            history = state.history
        }
        current = state.track
        let bookmark = UserDefaults.standard.dictionary(forKey: "position.\(c.uid)")
        let seconds = bookmark?["id"] as? String == state.track.id ? bookmark?["seconds"] as? Double : nil
        let offset = max(0, seconds ?? state.elapsed)
        elapsed = state.track.durationSec > 0 ? min(offset, state.track.durationSec) : offset
        lastSavedSecond = Int(elapsed)
        phase = state.ended ? .idle : .paused
        statusLine = state.ended ? "Конец списка" : ""
        loadArtwork(for: state.track)
        updateNowPlaying()
    }

    // MARK: Закрепления в Яндекс Музыке

    func refreshMusicPins() {
        guard let c = client, favorites != nil, !loadingPins, changingPin == nil else { return }
        loadingPins = true
        Task {
            do {
                let pins = try await c.musicPins()
                guard client === c else { return }
                musicPins = pins
                pinsFailed = false
            } catch {
                guard client === c else { return }
                pinsFailed = true
            }
            loadingPins = false
            onTick?()
        }
    }

    func setMusicPin(_ pin: MusicPin, on: Bool) {
        guard let c = client, let pins = musicPins, !loadingPins, changingPin == nil,
              pins.contains(where: { $0.id == pin.id }) != on else { return }
        changingPin = pin.id
        Task {
            do {
                let saved = try await c.setMusicPin(pin, on: on)
                guard client === c else { return }
                if let saved { musicPins?.append(saved) }
                else { musicPins?.removeAll { $0.id == pin.id } }
                pinsFailed = false
            } catch {
                guard client === c else { return }
                statusLine = on ? "Не удалось закрепить. Попробуйте ещё раз." : "Не удалось открепить. Попробуйте ещё раз."
            }
            changingPin = nil
            onTick?()
        }
    }

    func openMusicPin(_ pin: MusicPin, play: Bool = false) {
        guard let c = client else { return }
        if play {
            startList(TrackList(client: c, source: pin.source))
            return
        }
        switch pin.source {
        case .artist(let artist): openArtist(artist)
        case .album(let album): openAlbum(album)
        case .playlist:
            if let list = activeList, !list.edited, MusicPin(list.source)?.id == pin.id {
                destinations.append(.playlist(list))
            } else {
                destinations.append(.playlist(TrackList(client: c, source: pin.source)))
            }
        default: break
        }
    }

    // MARK: Избранные исполнители и плейлисты

    func loadFavorites(_ kind: FavoriteKind, refresh: Bool = false) {
        let cached = kind == .artist ? savedArtists != nil : savedPlaylists != nil
        guard let c = client, !cached || (refresh && pendingFavorites.isEmpty),
              loadingFavorites.insert(kind).inserted else { return }
        // При открытии вкладки учитываем изменения с других устройств.
        // Пока загружается список, нельзя случайно поменять устаревшую отметку.
        if cached {
            if kind == .artist { savedArtists = nil } else { savedPlaylists = nil }
        }
        favoriteErrors.remove(kind)
        Task {
            defer { if client === c { loadingFavorites.remove(kind) } }
            do {
                switch kind {
                case .artist:
                    let result = try await c.artists(query: nil, page: 0)
                    guard client === c else { return }
                    var seen = Set<FlexID>()
                    savedArtists = result.artists.filter { seen.insert($0.id).inserted }
                case .playlist:
                    let result = try await c.savedPlaylists()
                    guard client === c else { return }
                    savedPlaylists = result
                }
            } catch {
                if client === c { favoriteErrors.insert(kind) }
            }
        }
    }

    func isFavorite(_ item: LibraryFavorite) -> Bool? {
        switch item {
        case .artist(let artist): return savedArtists?.contains { $0.id == artist.id }
        case .playlist(let playlist): return savedPlaylists?.contains { $0.favoriteID == playlist.favoriteID }
        }
    }

    func toggleFavorite(_ item: LibraryFavorite) {
        guard let c = client, let id = item.id, let saved = isFavorite(item),
              pendingFavorites.insert(id).inserted else { return }
        Task {
            defer { if client === c { pendingFavorites.remove(id) } }
            do {
                try await c.setFavorite(item.kind, id: id, on: !saved)
                guard client === c else { return }
                switch item {
                case .artist(let artist):
                    if saved { savedArtists?.removeAll { $0.id == artist.id } }
                    else { savedArtists?.insert(artist, at: 0) }
                case .playlist(let playlist):
                    if saved { savedPlaylists?.removeAll { $0.favoriteID == id } }
                    else { savedPlaylists?.insert(playlist, at: 0) }
                }
                statusLine = saved ? "Убрано из избранного" : "Добавлено в избранное"
            } catch {
                guard client === c else { return }
                statusLine = "Не удалось изменить избранное. Попробуйте ещё раз."
            }
            onTick?()
        }
    }

    // MARK: Действия с треком

    func openArtist(_ artist: YMArtist) {
        guard let c = client else { return }
        let list = TrackList(client: c, source: .artist(artist))
        destinations.append(.artist(artist, list))
    }

    func openAlbum(_ album: YMAlbum) {
        guard let c = client else { return }
        if let list = activeList, !list.edited, case .album(let playing) = list.source, playing.id == album.id {
            destinations.append(.album(list))
        } else {
            destinations.append(.album(TrackList(client: c, source: .album(album))))
        }
    }

    func addTrack(_ track: Track, to playlist: YMPlaylist) {
        guard let c = client, !addingTrack else { return }
        addingTrack = true
        Task {
            do {
                let added = try await c.add(track, to: playlist)
                guard client === c else { return }
                statusLine = added ? "Добавлено в «\(playlist.name)»" : "Трек уже в «\(playlist.name)»"
                if added { playlistRevision += 1 }
                if case .addToPlaylist(let pending) = destinations.last, pending.id == track.id {
                    destinations.removeLast()
                }
            } catch {
                guard client === c else { return }
                statusLine = "Не удалось добавить трек. Попробуйте ещё раз."
            }
            addingTrack = false
            onTick?()
        }
    }

    func playNext(_ track: Track) {
        guard let c = client else { return }
        if current == nil {
            playList(TrackList(client: c, first: track), from: 0)
            return
        }
        if let list = activeList {
            var order = shuffledOrder
            let copy = list.insertingNext(track, after: listIndex, order: &order)
            activeList = copy
            if let order, let position = order.firstIndex(of: listIndex) {
                installShuffle(order, for: copy, through: max(shuffleThrough, position + 1))
            }
            if case .idle = phase { advanceList(copy); return }
        } else {
            var next = track
            next.queuedInRadio = true
            queue.removeAll { $0.id == track.id }
            queue.insert(next, at: 0)
        }
        statusLine = "Следующий трек — \(track.title)"
        savePlayback()
    }

    // MARK: wave / queue

    func startList(_ list: TrackList, shuffled: Bool = false) {
        guard client === list.client, startingList !== list else { return }
        startingList = list
        Task {
            if list.tracks.isEmpty { await list.loadMore() }
            guard startingList === list else { return }
            startingList = nil
            guard !list.tracks.isEmpty else {
                statusLine = list.failure ?? "Нет доступных треков"
                return
            }
            clearShuffle()
            let first = shuffled ? (list.tracks.indices.randomElement() ?? 0) : 0
            playList(list, from: first)
            if shuffled { toggleShuffle() }
        }
    }

    private func clearShuffle() {
        shuffleUpdates = nil
        shuffledOrder = nil
        shuffleThrough = 0
    }

    func toggleShuffle() {
        guard let list = activeList else { return }
        if shuffledOrder != nil { clearShuffle(); savePlayback(); return }
        // Перемешиваем индексы, чтобы не менять сам плейлист и не прерывать песню.
        let order = [listIndex] + list.tracks.indices.filter { $0 != listIndex }.shuffled()
        installShuffle(order, for: list, through: 0)
        savePlayback()
        if list.more { Task { await list.loadMore() } }
    }

    private func installShuffle(_ indices: [Int], for list: TrackList, through position: Int) {
        shuffledOrder = indices
        shuffleThrough = min(max(position, 0), indices.count - 1)
        shuffleUpdates = list.$tracks.dropFirst().sink { [weak self] tracks in
            guard let self, var order = self.shuffledOrder, tracks.count > order.count else { return }
            // Новые страницы подмешиваются только в ещё не сыгранную часть очереди.
            for index in order.count..<tracks.count {
                order.insert(index, at: Int.random(in: (self.shuffleThrough + 1)...order.count))
            }
            self.shuffledOrder = order
        }
    }

    private func adjacentIndex(_ step: Int, in list: TrackList) -> Int? {
        if let order = shuffledOrder, let position = order.firstIndex(of: listIndex) {
            let next = position + step
            return order.indices.contains(next) ? order[next] : nil
        }
        let next = listIndex + step
        return list.tracks.indices.contains(next) ? next : nil
    }

    func playList(_ list: TrackList, from index: Int) {
        guard client === list.client, list.tracks.indices.contains(index) else { return }
        startingList = nil
        if activeList !== list {
            clearShuffle()
            waveID = UUID()
            waveStarted = false
            station = DEFAULT_STATION
            seedTitle = nil
            batchId = nil
            queue.removeAll()
            history.removeAll()
            activeList = list
        }
        listIndex = index
        if let position = shuffledOrder?.firstIndex(of: index) {
            shuffleThrough = max(shuffleThrough, position)
            if list.more { Task { await list.loadMore() } }
        }
        play(track: list.tracks[index])
    }

    /// В поиске слушаем выбранный трек и ручную очередь. При перемешивании играем весь список.
    func searchRadio(_ list: TrackList) -> Bool {
        guard autoplaySimilar, shuffledOrder == nil, case .search = list.source else { return false }
        return true
    }

    func searchQueue(_ list: TrackList) -> Range<Int> {
        guard list.tracks.indices.contains(listIndex) else { return 0..<0 }
        var end = listIndex + 1
        while end < list.tracks.count && list.tracks[end].requestedNext == true { end += 1 }
        return listIndex..<end
    }

    private func nextIndex(in list: TrackList) -> Int? {
        guard let index = adjacentIndex(1, in: list) else { return nil }
        if searchRadio(list) && list.tracks[index].requestedNext != true { return nil }
        return index
    }

    private func advanceList(_ list: TrackList) {
        if let nextIndex = nextIndex(in: list) {
            playList(list, from: nextIndex)
            return
        }
        stopItem()
        phase = .loading
        let ticket = itemID
        Task {
            if list.more && !searchRadio(list) { await list.loadMore() }
            // За время загрузки пользователь мог поставить другой трек следующим.
            guard itemID == ticket, let playback = activeList else { return }
            if let nextIndex = nextIndex(in: playback) {
                playList(playback, from: nextIndex)
                return
            }
            let finished = searchRadio(playback) || (!playback.more && playback.failure == nil)
            var message = playback.failure ?? "Конец списка"
            if autoplaySimilar, finished, let seed = current, let c = client {
                statusLine = "Подбираю похожие треки…"
                let radio = "track:\(seed.id)"
                let recommendations = try? await c.relatedTracks(after: seed.id)
                guard itemID == ticket, let latest = activeList else { return }
                // Пока Яндекс подбирал песни, пользователь мог изменить очередь или режим.
                if nextIndex(in: latest) != nil || (!searchRadio(latest) && latest.more) {
                    advanceList(latest)
                    return
                }
                if autoplaySimilar {
                    if let recommendations {
                        startWave(station: radio, seed: seed.title, prepared: recommendations)
                        return
                    }
                    message = "Не удалось подобрать похожие треки"
                }
            }
            elapsed = 0
            phase = .idle
            statusLine = message
            savePlayback()
            updateNowPlaying()
            onTick?()
        }
    }

    /// Запуск станции: по умолчанию «Моя волна», либо волна по треку ("track:<id>").
    func startWave(station newStation: String = DEFAULT_STATION, seed: String? = nil,
                   prepared: RotorTracksResult? = nil) {
        guard let c = client, favorites != nil else { return }
        startingList = nil
        clearShuffle()
        stopItem()
        if activeList != nil {
            if prepared != nil, var previous = current {
                previous.queuedInRadio = true
                history = [previous]
            }
            activeList = nil
            current = nil
            artwork = nil
            updateNowPlaying()
        }
        let ticket = UUID()
        waveID = ticket
        if newStation != station { waveStarted = false }
        station = newStation
        seedTitle = seed
        queue.removeAll()
        phase = .loading
        statusLine = newStation == DEFAULT_STATION ? "Запускаю Мою волну…" : "Запускаю волну по треку…"
        Task {
            do {
                let res: RotorTracksResult
                if let prepared { res = prepared }
                else { res = try await c.waveTracks(station: newStation, queueAfter: nil) }
                guard waveID == ticket else { return }
                batchId = res.batchId
                queue = res.sequence.map { Track(api: $0.track) }
                for item in res.sequence where item.liked == true { likedIds.insert(item.track.id.value) }
                guard !queue.isEmpty else { throw YMError.badResponse("волна вернула пустую очередь") }
                if !waveStarted {
                    waveStarted = true
                    await c.feedback(station: newStation, type: "radioStarted", batchId: res.batchId)
                    guard waveID == ticket else { return }
                }
                statusLine = ""
                advance(userSkip: false)
            } catch {
                guard waveID == ticket else { return }
                phase = .error(error.localizedDescription)
                statusLine = error.localizedDescription
                onTick?()
            }
        }
    }

    /// Волна по текущему треку («слушать похожее»).
    func startWaveFromCurrent() {
        guard let t = current else { return }
        startWave(station: "track:\(t.id)", seed: t.title)
    }

    /// Сбросить фильтр — вернуть обычную «Мою волну».
    func resetToMyWave() { startWave() }

    private func topUpQueueIfNeeded() {
        guard activeList == nil, queue.count < 2, let c = client,
              let lastId = (queue.last ?? current)?.id else { return }
        let ticket = waveID
        Task {
            if let res = try? await c.waveTracks(station: station, queueAfter: lastId), waveID == ticket {
                batchId = res.batchId
                let known = Set(queue.map { $0.id }).union(current.map { [$0.id] } ?? [])
                queue.append(contentsOf: res.sequence.map { Track(api: $0.track) }.filter { !known.contains($0.id) })
                for item in res.sequence where item.liked == true { likedIds.insert(item.track.id.value) }
            }
        }
    }

    private func advance(userSkip: Bool) {
        guard let c = client else { return }
        if let list = activeList { advanceList(list); return }
        guard current != nil || !queue.isEmpty else { return }
        if let cur = current {
            history.append(cur)
            if history.count > 50 { history.removeFirst() }
            let played = elapsed
            let bid = batchId
            let st = station
            if !cur.queuedInRadio {
                Task { await c.feedback(station: st, type: userSkip ? "skip" : "trackFinished",
                                        batchId: bid, trackId: cur.id, playedSec: played) }
            }
        }
        guard !queue.isEmpty else {
            phase = .loading
            topUpQueueIfNeeded()
            let ticket = waveID
            // очередь пополнится асинхронно; повторим через секунду
            DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
                guard let self, self.waveID == ticket, case .loading = self.phase else { return }
                if !self.queue.isEmpty { self.advance(userSkip: false) }
                else { self.phase = .error("Очередь волны пуста"); self.onTick?() }
            }
            return
        }
        play(track: queue.removeFirst())
        topUpQueueIfNeeded()
    }

    private func stopItem() {
        itemID = UUID()
        artworkTask?.cancel()
        if let observer = endObserver {
            NotificationCenter.default.removeObserver(observer)
            endObserver = nil
        }
        player.pause()
        player.replaceCurrentItem(with: nil)
    }

    private func play(track: Track, at offset: Double = 0) {
        guard let c = client else { return }
        stopItem()
        let ticket = itemID
        phase = .loading
        statusLine = ""
        current = track
        elapsed = offset
        artwork = nil
        onTick?()
        loadArtwork(for: track)

        Task { [self] in
            do {
                let url = try await c.directURL(trackId: track.id)
                guard itemID == ticket else { return }
                let item = AVPlayerItem(url: url)
                endObserver = NotificationCenter.default.addObserver(
                    forName: .AVPlayerItemDidPlayToEndTime, object: item, queue: .main
                ) { [weak self] _ in
                    Task { @MainActor in
                        guard let self, self.itemID == ticket else { return }
                        self.advance(userSkip: false)
                    }
                }
                player.replaceCurrentItem(with: item)
                if offset > 0 {
                    let target = CMTime(seconds: offset, preferredTimescale: 600)
                    _ = await player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero)
                    guard itemID == ticket else { return }
                }
                player.play()
                phase = .playing
                statusLine = ""
                if activeList == nil && !track.queuedInRadio {
                    let bid = batchId
                    let st = station
                    Task { await c.feedback(station: st, type: "trackStarted", batchId: bid, trackId: track.id) }
                }
                savePlayback()
                updateNowPlaying()
            } catch {
                guard itemID == ticket else { return }
                phase = .error(error.localizedDescription)
                statusLine = error.localizedDescription
            }
            onTick?()
        }
    }

    private func loadArtwork(for track: Track) {
        artworkTask?.cancel()
        guard let url = track.coverURL(size: 300) else { return }
        artworkTask = Task {
            guard let (data, _) = try? await URLSession.shared.data(from: url),
                  let img = NSImage(data: data), !Task.isCancelled,
                  current?.id == track.id else { return }
            artwork = img
            updateNowPlaying()
            onTick?()
        }
    }

    // MARK: controls

    func togglePlay() {
        switch phase {
        case .playing:
            player.pause()
            phase = .paused
            savePlayback()
        case .paused:
            if player.currentItem == nil, let track = current {
                // Ссылка на поток живёт недолго. Получаем её только после нажатия Play.
                play(track: track, at: elapsed)
                if activeList == nil { topUpQueueIfNeeded() }
            } else {
                player.play()
                phase = .playing
            }
        case .idle:
            if let list = activeList { startList(list, shuffled: shuffledOrder != nil) } else { startWave() }
        case .error:
            if let current, elapsed > 0 { play(track: current, at: elapsed) }
            else if let list = activeList { playList(list, from: listIndex) }
            else { startWave() }
        default: break
        }
        updateNowPlaying()
        onTick?()
    }

    func next() { advance(userSkip: true) }

    func prev() {
        if let list = activeList {
            if elapsed <= 5, let previous = adjacentIndex(-1, in: list) { playList(list, from: previous) }
            else { seek(to: 0) }
            return
        }
        // радио не умеет «назад» — берём из своей истории, либо в начало трека
        if elapsed > 5 || history.isEmpty {
            seek(to: 0)
            return
        }
        if let t = history.popLast() {
            queue.insert(contentsOf: current.map { [$0] } ?? [], at: 0)
            play(track: t)
        }
    }

    func toggleLike() {
        guard let c = client, let t = current else { return }
        let newVal = !likedIds.contains(t.id)
        if newVal { likedIds.insert(t.id) } else { likedIds.remove(t.id) }
        Task {
            do {
                try await c.setLike(trackId: t.id, liked: newVal)
                if client === c { favorites = TrackList(client: c, source: .favorites) }
            } catch {
                guard client === c else { return }
                // откат, если API не принял
                if newVal { likedIds.remove(t.id) } else { likedIds.insert(t.id) }
                statusLine = "Лайк не сохранился: \(error.localizedDescription)"
            }
        }
    }

    /// Дизлайк: убирает лайк, добавляет в дизлайки и скипает трек.
    func toggleDislike() {
        guard let c = client, let t = current else { return }
        let newVal = !dislikedIds.contains(t.id)
        if newVal {
            dislikedIds.insert(t.id)
            let wasLiked = likedIds.remove(t.id) != nil
            Task {
                do {
                    try await c.setDislike(trackId: t.id, disliked: true)
                    if client === c, wasLiked { favorites = TrackList(client: c, source: .favorites) }
                } catch {
                    guard client === c else { return }
                    if wasLiked { likedIds.insert(t.id) }
                    dislikedIds.remove(t.id)
                    statusLine = "Дизлайк не сохранился: \(error.localizedDescription)"
                }
            }
            next()
        } else {
            dislikedIds.remove(t.id)
            Task { try? await c.setDislike(trackId: t.id, disliked: false) }
        }
    }

    /// «Полнобраузерный режим»: открыть текущий трек на music.yandex.ru,
    /// поставив локальное воспроизведение на паузу (иначе будут играть два разом).
    func openInBrowser() {
        guard let t = current, let url = t.webURL else { return }
        if isPlaying { togglePlay() }
        NSWorkspace.shared.open(url)
    }

    func seek(to seconds: Double) {
        if player.currentItem != nil { player.seek(to: CMTime(seconds: seconds, preferredTimescale: 600)) }
        elapsed = seconds
        if let c = client, let current { savePosition(c.uid, current) }
        updateNowPlaying()
    }

    func setVolume(_ v: Float) {
        volume = v
        player.volume = v
        UserDefaults.standard.set(v, forKey: "volume")
    }

    // MARK: tick / now playing

    private func tick() {
        if isPlaying && !isScrubbing {
            let t = player.currentTime().seconds
            if t.isFinite { elapsed = t }
            if abs(Int(elapsed) - lastSavedSecond) >= 5, let c = client, let current {
                savePosition(c.uid, current)
            }
        }
        onTick?()
    }

    private func setupRemoteCommands() {
        let cc = MPRemoteCommandCenter.shared()
        cc.playCommand.addTarget { [weak self] _ in
            Task { @MainActor in if self?.isPlaying == false { self?.togglePlay() } }; return .success
        }
        cc.pauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in if self?.isPlaying == true { self?.togglePlay() } }; return .success
        }
        cc.togglePlayPauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.togglePlay() }; return .success
        }
        cc.nextTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.next() }; return .success
        }
        cc.previousTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.prev() }; return .success
        }
        cc.changePlaybackPositionCommand.addTarget { [weak self] event in
            if let e = event as? MPChangePlaybackPositionCommandEvent {
                Task { @MainActor in self?.seek(to: e.positionTime) }
            }
            return .success
        }
    }

    private func updateNowPlaying() {
        let center = MPNowPlayingInfoCenter.default()
        guard let t = current else { center.nowPlayingInfo = nil; return }
        var info: [String: Any] = [
            MPMediaItemPropertyTitle: t.title,
            MPMediaItemPropertyArtist: t.artist,
            MPMediaItemPropertyAlbumTitle: t.album,
            MPMediaItemPropertyPlaybackDuration: t.durationSec,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: elapsed,
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? 1.0 : 0.0,
        ]
        if let img = artwork {
            info[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(boundsSize: img.size) { _ in img }
        }
        center.nowPlayingInfo = info
        center.playbackState = isPlaying ? .playing : .paused
    }
}

// MARK: - Helpers

func fmtTime(_ s: Double) -> String {
    guard s.isFinite, s >= 0 else { return "0:00" }
    let t = Int(s)
    return String(format: "%d:%02d", t / 60, t % 60)
}

// MARK: - SwiftUI views

let waveGradient = LinearGradient(
    colors: [
        Color(red: 1.00, green: 0.42, blue: 0.28),
        Color(red: 0.93, green: 0.26, blue: 0.62),
        Color(red: 0.55, green: 0.27, blue: 0.96),
    ],
    startPoint: .topLeading, endPoint: .bottomTrailing
)

/// Тонкий слайдер-полоска (прогресс/громкость): капсула, ховер утолщает, драг перематывает.
struct BarSlider: View {
    @Binding var value: Double
    var total: Double
    var tint: Color = .white
    var onEditingChanged: (Bool) -> Void = { _ in }
    @State private var hovering = false

    var body: some View {
        GeometryReader { geo in
            let frac = total > 0 ? Swift.min(Swift.max(value / total, 0), 1) : 0
            ZStack(alignment: .leading) {
                Capsule().fill(tint.opacity(0.22))
                Capsule().fill(tint.opacity(0.92)).frame(width: geo.size.width * CGFloat(frac))
            }
            .frame(height: hovering ? 6 : 4)
            .frame(maxHeight: .infinity, alignment: .center)
            .contentShape(Rectangle())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { g in
                        onEditingChanged(true)
                        value = Swift.max(0, Swift.min(total, Double(g.location.x / geo.size.width) * total))
                    }
                    .onEnded { _ in onEditingChanged(false) }
            )
        }
        .frame(height: 16)
        .onHover { hovering = $0 }
        .animation(.easeOut(duration: 0.15), value: hovering)
    }
}

/// Иконка-кнопка с мягким ховер-скейлом.
struct HoverIcon: View {
    let symbol: String
    var size: CGFloat = 14
    var color: Color = .white
    var disabled = false
    var help: String = ""
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: size, weight: .semibold))
                .foregroundColor(color.opacity(disabled ? 0.25 : (hovering ? 1.0 : 0.8)))
                .scaleEffect(hovering && !disabled ? 1.15 : 1.0)
                .frame(width: size + 12, height: size + 12)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .onHover { hovering = $0 }
        .animation(.spring(response: 0.25, dampingFraction: 0.6), value: hovering)
        .help(help)
    }
}

// MARK: - Коллекция и поиск в меню-баре

struct FavoritesLoader: View {
    @ObservedObject var model: PlayerModel
    let kind: FavoriteKind

    var body: some View {
        if model.favoriteErrors.contains(kind) {
            Button("Загрузить избранное ещё раз") { model.loadFavorites(kind) }
                .font(.caption)
        } else {
            ProgressView().controlSize(.small).padding(5)
                .onAppear { model.loadFavorites(kind) }
        }
    }
}

struct FavoriteButton: View {
    @ObservedObject var model: PlayerModel
    let item: LibraryFavorite

    var body: some View {
        if let id = item.id {
            if model.pendingFavorites.contains(id) {
                ProgressView().controlSize(.small).frame(width: 25, height: 25)
            } else if let saved = model.isFavorite(item) {
                let action = saved ? "Убрать из избранного" : "Добавить в избранное"
                HoverIcon(symbol: saved ? "heart.fill" : "heart", size: 13,
                          color: saved ? .pink : .white, help: action) {
                    model.toggleFavorite(item)
                }
                .accessibilityLabel(action)
            } else if model.favoriteErrors.contains(item.kind) {
                HoverIcon(symbol: "arrow.clockwise", size: 13, help: "Загрузить избранное ещё раз") {
                    model.loadFavorites(item.kind)
                }
            } else {
                Color.clear.frame(width: 25, height: 25).onAppear { model.loadFavorites(item.kind) }
            }
        }
    }
}

struct MusicPinButton: View {
    @ObservedObject var model: PlayerModel
    let source: TrackList.Source

    var body: some View {
        if let pin = MusicPin(source), let pins = model.musicPins {
            let saved = pins.contains { $0.id == pin.id }
            let action = saved ? "Открепить" : "Закрепить"
            if model.changingPin == pin.id {
                ProgressView().controlSize(.small).frame(width: 25, height: 25)
            } else {
                HoverIcon(symbol: saved ? "pin.fill" : "pin", size: 13,
                          color: saved ? .pink : .white, disabled: model.changingPin != nil || model.loadingPins,
                          help: "\(action) «\(pin.title)» в Яндекс Музыке") {
                    model.setMusicPin(pin, on: !saved)
                }
                .accessibilityLabel("\(action) «\(pin.title)»")
            }
        }
    }
}

struct MusicPinStrip: View {
    @ObservedObject var model: PlayerModel
    @AppStorage("musicPinsExpanded") private var expanded = true

    var body: some View {
        if let pins = model.musicPins, !pins.isEmpty {
            Divider().opacity(0.55)
            HStack(spacing: 10) {
                Button {
                    expanded.toggle()
                } label: {
                    HStack(spacing: 4) {
                        Text("Закреплено").font(.system(size: 11, weight: .semibold))
                        Image(systemName: expanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 9, weight: .semibold))
                    }
                    .foregroundColor(.white.opacity(0.75))
                    .frame(height: 24).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .contextMenu { Button("Обновить закрепления") { model.refreshMusicPins() } }
                if expanded {
                    ScrollView(.horizontal, showsIndicators: false) {
                        LazyHStack(spacing: 9) {
                            ForEach(pins) { pin in thumbnail(pin) }
                        }
                    }
                    .frame(height: 36)
                } else {
                    Spacer()
                    Text(String(pins.count)).font(.caption).foregroundColor(.secondary)
                }
                if model.pinsFailed { retry }
            }
            .padding(.horizontal, 14).padding(.vertical, expanded ? 7 : 3)
            .onChange(of: expanded) { _ in DispatchQueue.main.async { model.onTick?() } }
        } else if model.pinsFailed {
            Divider().opacity(0.55)
            HStack {
                Text("Не удалось загрузить закрепления").font(.caption).foregroundColor(.secondary)
                Spacer()
                retry
            }
            .padding(.horizontal, 14).padding(.vertical, 3)
        }
    }

    private var retry: some View {
        HoverIcon(symbol: "arrow.clockwise", size: 12, disabled: model.loadingPins,
                  help: "Обновить закрепления") { model.refreshMusicPins() }
    }

    private func thumbnail(_ pin: MusicPin) -> some View {
        let isArtist = pin.kind == "artist"
        let icon = isArtist ? "person.fill" : (pin.kind == "album" ? "opticaldisc" : "music.note.list")
        let shape = RoundedRectangle(cornerRadius: isArtist ? 17 : 6)
        return Button { model.openMusicPin(pin) } label: {
            AsyncImage(url: pin.imageURL) { image in
                image.resizable().scaledToFill()
            } placeholder: {
                Color.white.opacity(0.09).overlay(Image(systemName: icon).foregroundStyle(waveGradient))
            }
            .frame(width: 34, height: 34)
            .clipShape(shape)
            .overlay(shape.strokeBorder(.white.opacity(0.15), lineWidth: 0.75))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(pin.title)
        .accessibilityLabel("Открыть «\(pin.title)»")
        .contextMenu {
            Button("Слушать «\(pin.title)»") { model.openMusicPin(pin, play: true) }
            Button("Открепить") { model.setMusicPin(pin, on: false) }
                .disabled(model.changingPin != nil || model.loadingPins)
        }
    }
}

struct LibraryView: View {
    enum Tab: String, CaseIterable {
        case favorites = "Любимые"
        case artists = "Исполнители"
        case playlists = "Плейлисты"
        case search = "Поиск"

        var symbol: String {
            switch self {
            case .playlists: return "music.note.list"
            case .favorites: return "heart.fill"
            case .artists: return "person.2.fill"
            case .search: return "magnifyingglass"
            }
        }
    }

    @ObservedObject var model: PlayerModel
    let favorites: TrackList
    @Binding var section: String
    private var tab: Tab? { Tab(rawValue: section) }
    @State private var hovered: Tab?
    @State private var playlists: [YMPlaylist]?
    @State private var playlistError: String?
    @State private var selected: TrackList?
    @State private var artistTracks: TrackList?
    @State private var query = ""
    @State private var results: TrackList?
    @FocusState private var searching: Bool

    var body: some View {
        VStack(spacing: 0) {
            Divider().opacity(0.55)
            HStack(spacing: 4) {
                ForEach(Tab.allCases, id: \.self) { item in
                    Button {
                        let collapse = model.destinations.isEmpty && tab == item
                        model.destinations.removeAll()
                        section = collapse ? "" : item.rawValue
                    } label: {
                        VStack(spacing: 3) {
                            Image(systemName: item.symbol).frame(height: 13)
                            Text(item.rawValue).font(.system(size: 10.5, weight: .medium))
                                .lineLimit(1).minimumScaleFactor(0.9)
                        }
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundColor(.white.opacity(tab == item || hovered == item ? 1 : 0.72))
                        .frame(maxWidth: .infinity, minHeight: 38)
                        .background {
                            if tab == item && model.destinations.isEmpty { RoundedRectangle(cornerRadius: 9).fill(waveGradient) }
                            else if hovered == item { RoundedRectangle(cornerRadius: 9).fill(.white.opacity(0.1)) }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .onHover { hovered = $0 ? item : nil }
                    .help(tab == item && model.destinations.isEmpty ? "Свернуть" : item.rawValue)
                }
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 7)
            if let destination = model.destinations.last {
                quickPage(destination)
                    .frame(height: 262, alignment: .top)
                    .padding(.horizontal, 10)
                    .padding(.bottom, 10)
            } else if section == "queue", let list = model.activeList {
                VStack(spacing: 6) {
                    HStack(spacing: 4) {
                        heading(list.title)
                        if case .playlist(let playlist) = list.source {
                            FavoriteButton(model: model, item: .playlist(playlist))
                        } else if case .artist(let artist) = list.source {
                            FavoriteButton(model: model, item: .artist(artist))
                        }
                        MusicPinButton(model: model, source: list.source)
                        HoverIcon(symbol: "chevron.up", size: 12, help: "Скрыть плейлист") { section = "" }
                    }
                    TrackRows(model: model, list: list, showingQueue: true).id(list.id)
                }
                .frame(height: 262, alignment: .top)
                .padding(.horizontal, 10)
                .padding(.bottom, 10)
            } else if let tab {
                VStack(spacing: 6) {
                    switch tab {
                    case .playlists:
                        if let selected {
                            HStack(spacing: 3) {
                                HoverIcon(symbol: "chevron.left", size: 12, help: "Все плейлисты") {
                                    self.selected = nil
                                }
                                heading(selected.title)
                                if case .playlist(let playlist) = selected.source {
                                    FavoriteButton(model: model, item: .playlist(playlist))
                                }
                                MusicPinButton(model: model, source: selected.source)
                                ListActions(model: model, list: selected)
                            }
                            songs(selected)
                        } else {
                            heading("Мои плейлисты")
                                .onAppear { model.loadFavorites(.playlist, refresh: true) }
                            playlistRows
                        }
                    case .favorites:
                        HStack(spacing: 4) {
                            heading("Мне нравится")
                            ListActions(model: model, list: favorites)
                        }
                        songs(favorites)
                    case .artists, .search:
                        if let artistTracks, case .artist(let artist) = artistTracks.source {
                            ArtistDetail(model: model, artist: artist, allSongs: artistTracks) {
                                self.artistTracks = nil
                            }
                            .id(artistTracks.id)
                        } else if tab == .artists {
                            heading("Мои исполнители")
                            ArtistPicker(model: model, client: favorites.client, query: nil, select: openArtist)
                                .onAppear { model.loadFavorites(.artist, refresh: true) }
                        } else {
                            searchField
                            if let results {
                                TrackRows(model: model, list: results, openSearchArtist: openArtist).id(results.id)
                            } else if query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                                message("Найдите исполнителя, альбом, плейлист или трек")
                            } else { spinner }
                        }
                    }
                }
                .frame(height: 262, alignment: .top)
                .padding(.horizontal, 10)
                .padding(.bottom, 10)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .onChange(of: section) { _ in
            artistTracks = nil
            DispatchQueue.main.async { model.onTick?() }
        }
        .onChange(of: model.destinations.count) { _ in
            DispatchQueue.main.async { model.onTick?() }
        }
        .onChange(of: model.playlistRevision) { _ in
            playlists = nil
            playlistError = nil
            if let selected { self.selected = TrackList(client: favorites.client, source: selected.source) }
        }
    }

    @ViewBuilder private func quickPage(_ destination: PlayerModel.Destination) -> some View {
        switch destination {
        case .artist(let artist, let list):
            ArtistDetail(model: model, artist: artist, allSongs: list, goBack: goBack).id(list.id)
        case .album(let list), .playlist(let list):
            VStack(spacing: 6) {
                HStack(spacing: 3) {
                    HoverIcon(symbol: "chevron.left", size: 12, help: "Назад", action: goBack)
                    heading(list.title)
                    if case .playlist(let playlist) = list.source {
                        FavoriteButton(model: model, item: .playlist(playlist))
                    }
                    MusicPinButton(model: model, source: list.source)
                    ListActions(model: model, list: list)
                }
                songs(list)
            }
        case .addToPlaylist(let track):
            VStack(spacing: 6) {
                HStack(spacing: 3) {
                    HoverIcon(symbol: "chevron.left", size: 12, help: "Назад", action: goBack)
                    heading("Добавить в плейлист")
                    if model.addingTrack { ProgressView().controlSize(.small) }
                }
                Text("\(track.artist) — \(track.title)")
                    .font(.caption).foregroundColor(.secondary).lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(.leading, 6)
                PlaylistPicker(model: model, client: favorites.client, track: track).id(track.id)
            }
        }
    }

    private func goBack() {
        _ = model.destinations.popLast()
    }

    private func openArtist(_ artist: YMArtist) {
        if let current = model.activeList, !current.edited, case .artist(let playing) = current.source, playing.id == artist.id {
            artistTracks = current
        } else {
            artistTracks = TrackList(client: favorites.client, source: .artist(artist))
        }
    }

    private func heading(_ title: String) -> some View {
        Text(title)
            .font(.system(size: 12, weight: .semibold))
            .lineLimit(1)
            .frame(maxWidth: .infinity, minHeight: 25, alignment: .leading)
            .padding(.leading, 6)
    }

    private var spinner: some View {
        ProgressView().controlSize(.small).frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func message(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 12))
            .foregroundColor(.secondary)
            .multilineTextAlignment(.center)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func combinedPlaylists(_ own: [YMPlaylist]) -> [YMPlaylist] {
        var seen = Set<String>()
        return (own + (model.savedPlaylists ?? [])).filter {
            ($0.kind != nil || $0.playlistUuid != nil) && seen.insert($0.favoriteID ?? $0.id).inserted
        }
    }

    private var playlistRows: some View {
        Group {
            if let own = playlists {
                let playlists = combinedPlaylists(own)
                if model.savedPlaylists == nil {
                    FavoritesLoader(model: model, kind: .playlist)
                }
                if playlists.isEmpty && model.savedPlaylists != nil {
                    message("Плейлистов пока нет")
                } else {
                    ScrollView {
                        LazyVStack(spacing: 2) {
                            ForEach(playlists) { playlist in
                                HStack(spacing: 3) {
                                    Button {
                                        selected = TrackList(client: favorites.client, source: .playlist(playlist))
                                    } label: {
                                        HStack(spacing: 9) {
                                            Image(systemName: "music.note.list")
                                                .foregroundStyle(waveGradient)
                                                .frame(width: 28, height: 28)
                                                .background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 6))
                                            Text(playlist.name).lineLimit(1)
                                            Spacer(minLength: 4)
                                            if let count = playlist.trackCount {
                                                Text(String(count)).foregroundColor(.secondary).monospacedDigit()
                                            }
                                        }
                                        .font(.system(size: 12, weight: .medium))
                                    }
                                    .buttonStyle(LibraryRowStyle())
                                    .help(playlist.name)
                                    FavoriteButton(model: model, item: .playlist(playlist))
                                }
                            }
                        }
                    }
                }
            } else if let playlistError {
                VStack {
                    message(playlistError)
                    Button("Повторить") { self.playlistError = nil }
                }
            } else {
                spinner.task {
                    do {
                        let items = try await favorites.client.ownPlaylists()
                        if !Task.isCancelled { playlists = items }
                    } catch {
                        if !Task.isCancelled { playlistError = error.localizedDescription }
                    }
                }
            }
        }
    }

    private var searchField: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass").foregroundColor(.secondary)
            TextField("Исполнитель, альбом, плейлист или трек", text: $query)
                .textFieldStyle(.plain)
                .focused($searching)
                .onAppear { searching = true }
            if !query.isEmpty {
                HoverIcon(symbol: "xmark.circle.fill", size: 11, help: "Очистить") {
                    query = ""
                    searching = true
                }
            }
        }
        .font(.system(size: 12))
        .padding(.horizontal, 9)
        .frame(height: 28)
        .background(.white.opacity(0.1), in: RoundedRectangle(cornerRadius: 8))
        .task(id: query) {
            let text = query.trimmingCharacters(in: .whitespacesAndNewlines)
            if let results, case .search(let old) = results.source, old == text { return }
            results = nil
            guard !text.isEmpty else { return }
            try? await Task.sleep(nanoseconds: 300_000_000)
            guard !Task.isCancelled else { return }
            results = TrackList(client: favorites.client, source: .search(text))
        }
    }

    private func songs(_ list: TrackList) -> some View {
        TrackRows(model: model, list: list).id(list.id)
    }
}

struct PlaylistPicker: View {
    @ObservedObject var model: PlayerModel
    let client: YMClient
    let track: Track
    @State private var items: [YMPlaylist]?
    @State private var failed = false

    var body: some View {
        if let items {
            if items.isEmpty {
                Text("Нет доступных плейлистов для добавления")
                    .font(.caption).foregroundColor(.secondary).frame(maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 3) {
                        ForEach(items) { playlist in
                            Button { model.addTrack(track, to: playlist) } label: {
                                HStack(spacing: 9) {
                                    Image(systemName: "music.note.list").foregroundStyle(waveGradient)
                                    Text(playlist.name).lineLimit(1)
                                    Spacer()
                                    Image(systemName: "plus").foregroundColor(.secondary)
                                }
                                .font(.system(size: 12, weight: .medium)).padding(.vertical, 4)
                            }
                            .buttonStyle(LibraryRowStyle())
                            .disabled(model.addingTrack)
                        }
                    }
                }
            }
        } else if failed {
            Button("Загрузить плейлисты ещё раз") { failed = false }
        } else {
            ProgressView().controlSize(.small).frame(maxHeight: .infinity).task {
                do {
                    let playlists = try await client.ownPlaylists()
                    if !Task.isCancelled { items = playlists.filter(client.canEdit) }
                } catch {
                    if !Task.isCancelled { failed = true }
                }
            }
        }
    }
}

struct ListActions: View {
    @ObservedObject var model: PlayerModel
    let list: TrackList

    var body: some View {
        HStack(spacing: 4) {
            if model.startingList === list {
                ProgressView().controlSize(.small)
            } else {
                HoverIcon(symbol: "play.fill", size: 12, help: "Слушать с начала") {
                    model.startList(list)
                }
                HoverIcon(symbol: "shuffle", size: 13, help: "Слушать вперемешку") {
                    model.startList(list, shuffled: true)
                }
            }
        }
    }
}

struct ArtistDetail: View {
    @ObservedObject var model: PlayerModel
    let artist: YMArtist
    let allSongs: TrackList
    let goBack: () -> Void
    @State private var opened: TrackList?
    @State private var albums: [YMAlbum] = []
    @State private var page = 0
    @State private var more = true
    @State private var failure: String?

    var body: some View {
        VStack(spacing: 6) {
            HStack(spacing: 4) {
                HoverIcon(symbol: "chevron.left", size: 12, help: "Назад") {
                    if opened != nil { opened = nil } else { goBack() }
                }
                Text(opened?.title ?? artist.name)
                    .font(.system(size: 12, weight: .semibold)).lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                if opened == nil || opened === allSongs {
                    FavoriteButton(model: model, item: .artist(artist))
                }
                MusicPinButton(model: model, source: (opened ?? allSongs).source)
                if let opened {
                    ListActions(model: model, list: opened)
                } else {
                    Button("Все треки") { opened = allSongs }
                        .buttonStyle(.plain)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(.white.opacity(0.8))
                        .padding(.trailing, 5)
                }
            }
            if let opened {
                TrackRows(model: model, list: opened).id(opened.id)
            } else {
                HStack(spacing: 7) {
                    Button {
                        opened = allSongs
                        model.startList(allSongs)
                    } label: {
                        Label("Слушать все песни", systemImage: "play.fill")
                            .font(.system(size: 12, weight: .semibold))
                            .frame(maxWidth: .infinity, minHeight: 31)
                            .background(waveGradient, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    HoverIcon(symbol: "shuffle", size: 15, help: "Перемешать все песни исполнителя") {
                        opened = allSongs
                        model.startList(allSongs, shuffled: true)
                    }
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background(.white.opacity(0.1), in: Capsule())
                }
                HStack {
                    Text("Альбомы").font(.system(size: 12, weight: .semibold))
                    Spacer()
                    Text("Сначала новые").font(.system(size: 10)).foregroundColor(.secondary)
                }
                .padding(.horizontal, 5).padding(.top, 3)
                albumRows
            }
        }
    }

    private var albumRows: some View {
        ScrollView {
            LazyVStack(spacing: 2) {
                ForEach(albums) { album in
                    HStack(spacing: 3) {
                        Button { open(album, play: false) } label: {
                            HStack(spacing: 9) {
                                AsyncImage(url: album.coverURL) { image in
                                    image.resizable().scaledToFill()
                                } placeholder: {
                                    Color.white.opacity(0.08).overlay(Image(systemName: "opticaldisc"))
                                }
                                .frame(width: 34, height: 34).clipShape(RoundedRectangle(cornerRadius: 6))
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(album.name).font(.system(size: 12, weight: .medium)).lineLimit(1)
                                    HStack(spacing: 8) {
                                        if !album.dateKey.isEmpty { Text(String(album.dateKey.prefix(4))) }
                                        if let count = album.trackCount {
                                            HStack(spacing: 2) {
                                                Image(systemName: "music.note")
                                                Text(String(count))
                                            }
                                        }
                                    }
                                    .font(.system(size: 10)).foregroundColor(.secondary)
                                }
                                Spacer(minLength: 0)
                                Image(systemName: "chevron.right").font(.caption2).foregroundColor(.secondary)
                            }
                        }
                        .buttonStyle(LibraryRowStyle())
                        .help("Открыть альбом «\(album.name)»")
                        HoverIcon(symbol: "play.fill", size: 12, help: "Слушать альбом «\(album.name)»") {
                            open(album, play: true)
                        }
                    }
                }
                if let failure {
                    Button("Загрузить альбомы ещё раз") { self.failure = nil }
                        .font(.caption).help(failure)
                } else if more {
                    ProgressView().controlSize(.small).padding(8)
                        .task(id: page) { await loadAlbums() }
                } else if albums.isEmpty {
                    Text("Нет доступных альбомов").font(.caption).foregroundColor(.secondary).padding(.top, 32)
                }
            }
        }
    }

    private func open(_ album: YMAlbum, play: Bool) {
        let list: TrackList
        if let current = model.activeList, !current.edited, case .album(let playing) = current.source, playing.id == album.id {
            list = current
        } else {
            list = TrackList(client: allSongs.client, source: .album(album))
        }
        opened = list
        if play { model.startList(list) }
    }

    private func loadAlbums() async {
        do {
            let result = try await allSongs.client.albums(artist, page: page)
            guard !Task.isCancelled else { return }
            var known = Set(albums.map(\.id))
            let additions = result.albums.filter { known.insert($0.id).inserted }
            albums = (albums + additions).sorted { $0.dateKey > $1.dateKey }
            more = result.more && !additions.isEmpty
            page += 1
        } catch {
            if !Task.isCancelled { failure = error.localizedDescription }
        }
    }
}

private func searchHeading(_ title: String) -> some View {
    Text(title).font(.system(size: 11, weight: .semibold)).foregroundColor(.secondary)
        .padding(.leading, 6)
}

struct ArtistPicker: View {
    @ObservedObject var model: PlayerModel
    let client: YMClient
    let query: String?
    let select: (YMArtist) -> Void
    @State private var artists: [YMArtist] = []
    @State private var page = 0
    @State private var more = true
    @State private var failure: String?

    var body: some View {
        if query == nil {
            if let saved = model.savedArtists {
                if saved.isEmpty {
                    Text("В коллекции пока нет исполнителей")
                        .font(.system(size: 12)).foregroundColor(.secondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView {
                        LazyVStack(spacing: 2) {
                            ForEach(saved) { artist in row(artist) }
                        }
                    }
                }
            } else {
                FavoritesLoader(model: model, kind: .artist)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        } else if !artists.isEmpty || more {
            VStack(alignment: .leading, spacing: 3) {
                searchHeading("Исполнители")
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(spacing: 5) {
                        ForEach(artists) { artist in
                            row(artist)
                                .frame(width: 164)
                                .background(.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 7))
                        }
                        nextPage
                    }
                }
                .frame(height: 38)
            }
        }
    }

    private func row(_ artist: YMArtist) -> some View {
        HStack(spacing: 2) {
            Button { select(artist) } label: {
                HStack(spacing: 8) {
                    AsyncImage(url: artist.photoURL) { image in
                        image.resizable().scaledToFill()
                    } placeholder: {
                        Color.white.opacity(0.08).overlay(Image(systemName: "person.fill").foregroundStyle(waveGradient))
                    }
                    .frame(width: 28, height: 28).clipShape(Circle())
                    Text(artist.name).font(.system(size: 12, weight: .medium)).lineLimit(1)
                    Spacer(minLength: 0)
                }
            }
            .buttonStyle(LibraryRowStyle())
            .help("Треки · \(artist.name)")
            FavoriteButton(model: model, item: .artist(artist))
        }
    }

    @ViewBuilder private var nextPage: some View {
        if let failure {
            Button("Не удалось загрузить. Повторить") { self.failure = nil }
                .font(.caption).help(failure)
        } else if more {
            ProgressView().controlSize(.small).padding(6)
                .task(id: page) {
                    do {
                        let result = try await client.artists(query: query, page: page)
                        guard !Task.isCancelled else { return }
                        var known = Set(artists.map(\.id))
                        let additions = result.artists.filter { known.insert($0.id).inserted }
                        artists.append(contentsOf: additions)
                        more = result.more && !additions.isEmpty
                        page += 1
                    } catch {
                        if !Task.isCancelled { failure = error.localizedDescription }
                    }
                }
        }
    }
}

struct AlbumPicker: View {
    let client: YMClient
    let query: String
    let select: (YMAlbum) -> Void
    @State private var albums: [YMAlbum] = []
    @State private var page = 0
    @State private var more = true
    @State private var failure: String?

    var body: some View {
        if !albums.isEmpty || more {
            VStack(alignment: .leading, spacing: 3) {
                searchHeading("Альбомы")
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(spacing: 5) {
                        ForEach(albums) { album in
                            row(album)
                                .frame(width: 150)
                                .background(.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 7))
                        }
                        if let failure {
                            Button("Загрузить альбомы ещё раз") { self.failure = nil }
                                .font(.caption).help(failure)
                        } else if more {
                            ProgressView().controlSize(.small).padding(6)
                                .task(id: page) { await loadPage() }
                        }
                    }
                }
                .frame(height: 40)
            }
        }
    }

    private func row(_ album: YMAlbum) -> some View {
        let artists = (album.artists ?? []).compactMap(\.name).joined(separator: ", ")
        let detail = [artists, String(album.dateKey.prefix(4))].filter { !$0.isEmpty }.joined(separator: " · ")
        return Button { select(album) } label: {
            HStack(spacing: 7) {
                AsyncImage(url: album.coverURL) { image in
                    image.resizable().scaledToFill()
                } placeholder: {
                    Color.white.opacity(0.08).overlay(Image(systemName: "opticaldisc"))
                }
                .frame(width: 32, height: 32).clipShape(RoundedRectangle(cornerRadius: 5))
                VStack(alignment: .leading, spacing: 2) {
                    Text(album.name).font(.system(size: 12, weight: .medium))
                    if !detail.isEmpty { Text(detail).font(.system(size: 10)).foregroundColor(.secondary) }
                }
                .lineLimit(1)
                Spacer(minLength: 0)
            }
        }
        .buttonStyle(LibraryRowStyle())
        .help(detail.isEmpty ? album.name : "\(album.name)\n\(detail)")
    }

    private func loadPage() async {
        do {
            let result = try await client.searchAlbums(query, page: page)
            guard !Task.isCancelled else { return }
            var known = Set(albums.map(\.id))
            let additions = result.albums.filter { known.insert($0.id).inserted }
            albums.append(contentsOf: additions)
            more = result.more && !additions.isEmpty
            page += 1
        } catch {
            if !Task.isCancelled { failure = error.localizedDescription }
        }
    }
}

struct PlaylistSearch: View {
    @ObservedObject var model: PlayerModel
    let client: YMClient
    let query: String
    @State private var playlists: [YMPlaylist] = []
    @State private var page = 0
    @State private var more = true
    @State private var failure: String?

    var body: some View {
        if !playlists.isEmpty || more {
            VStack(alignment: .leading, spacing: 3) {
                searchHeading("Плейлисты")
                ScrollView(.horizontal, showsIndicators: false) {
                    LazyHStack(spacing: 5) {
                        ForEach(playlists) { playlist in
                            row(playlist)
                                .frame(width: 164)
                                .background(.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 7))
                        }
                        if let failure {
                            Button("Загрузить плейлисты ещё раз") { self.failure = nil }
                                .font(.caption).help(failure)
                        } else if more {
                            ProgressView().controlSize(.small).padding(6)
                                .task(id: page) { await loadPage() }
                        }
                    }
                }
                .frame(height: 37)
            }
        }
    }

    private func row(_ playlist: YMPlaylist) -> some View {
        let owner = playlist.owner?.name ?? playlist.owner?.login
        return HStack(spacing: 2) {
            Button {
                let list = TrackList(client: client, source: .playlist(playlist))
                model.destinations.append(.playlist(list))
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "music.note.list").foregroundStyle(waveGradient)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(playlist.name).font(.system(size: 12, weight: .medium))
                        if let owner { Text(owner).font(.system(size: 10)).foregroundColor(.secondary) }
                    }
                    .lineLimit(1)
                    Spacer(minLength: 0)
                }
            }
            .buttonStyle(LibraryRowStyle())
            .help([playlist.name, owner].compactMap { $0 }.joined(separator: "\n"))
            FavoriteButton(model: model, item: .playlist(playlist))
        }
    }

    private func loadPage() async {
        do {
            let result = try await client.searchPlaylists(query, page: page)
            guard !Task.isCancelled else { return }
            var known = Set(playlists.map(\.id))
            let additions = result.playlists.filter { known.insert($0.id).inserted }
            playlists.append(contentsOf: additions)
            more = result.more && !additions.isEmpty
            page += 1
        } catch {
            if !Task.isCancelled { failure = error.localizedDescription }
        }
    }
}

struct LibraryRowStyle: ButtonStyle {
    var active = false
    @State private var hovered = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .padding(.vertical, 4)
            .padding(.horizontal, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.white.opacity(configuration.isPressed ? 0.2 : active ? 0.14 : hovered ? 0.08 : 0),
                        in: RoundedRectangle(cornerRadius: 7))
            .contentShape(Rectangle())
            .onHover { hovered = $0 }
    }
}

struct TrackMenu: View {
    let model: PlayerModel
    let track: Track

    var body: some View {
        Button { model.playNext(track) } label: {
            Label("Играть следующим", systemImage: "text.insert")
        }
        Button { model.destinations.append(.addToPlaylist(track)) } label: {
            Label("Добавить в плейлист…", systemImage: "text.badge.plus")
        }
        .disabled(track.albumId == nil)
        Divider()
        if track.performers.count > 1 {
            Menu("Открыть исполнителя") {
                ForEach(track.performers) { artist in
                    Button(artist.name) { model.openArtist(artist) }
                }
            }
        } else {
            Button {
                if let artist = track.performers.first { model.openArtist(artist) }
            } label: {
                Label("Открыть исполнителя", systemImage: "person")
            }
            .disabled(track.performers.isEmpty)
        }
        Button {
            if let album = track.linkedAlbum { model.openAlbum(album) }
        } label: {
            Label("Открыть альбом", systemImage: "opticaldisc")
        }
        .disabled(track.albumId == nil)
    }
}

struct ArtistLinks: View {
    let model: PlayerModel
    let track: Track
    @State private var hovered: FlexID?

    var body: some View {
        HStack(spacing: 0) {
            if track.performers.isEmpty {
                Text(track.artist).allowsHitTesting(false)
            } else {
                ForEach(track.performers) { artist in
                    if artist.id != track.performers.first?.id { Text(", ") }
                    Button { model.openArtist(artist) } label: {
                        Text(artist.name).underline(hovered == artist.id)
                    }
                    .buttonStyle(.plain)
                    .onHover { hovered = $0 ? artist.id : nil }
                    .help("Открыть исполнителя «\(artist.name)»")
                }
            }
        }
        .lineLimit(1)
    }
}

struct TrackRows: View {
    @ObservedObject var model: PlayerModel
    @ObservedObject var list: TrackList
    var showingQueue = false
    var openSearchArtist: ((YMArtist) -> Void)? = nil

    private var showingSearchQueue: Bool {
        showingQueue && model.activeList === list && model.searchRadio(list)
    }

    var body: some View {
        ScrollViewReader { reader in
            ScrollView {
                LazyVStack(spacing: 2) {
                    if let openSearchArtist, case .search(let query) = list.source {
                        VStack(alignment: .leading, spacing: 3) {
                            ArtistPicker(model: model, client: list.client, query: query, select: openSearchArtist)
                            AlbumPicker(client: list.client, query: query, select: model.openAlbum)
                            PlaylistSearch(model: model, client: list.client, query: query)
                            searchHeading("Треки")
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    if showingQueue, model.activeList === list, let order = model.shuffledOrder {
                        ForEach(order, id: \.self) { index in
                            row(list.tracks[index], index: index)
                        }
                    } else {
                        ForEach(showingSearchQueue ? model.searchQueue(list) : list.tracks.indices, id: \.self) { index in
                            row(list.tracks[index], index: index)
                        }
                    }
                    if showingSearchQueue {
                        Label("Дальше — похожие треки", systemImage: "dot.radiowaves.left.and.right")
                            .font(.caption).foregroundColor(.secondary).padding(.top, 8)
                    } else if let failure = list.failure {
                        Text(failure).font(.caption).foregroundColor(.secondary).lineLimit(3)
                        Button("Повторить") { Task { await list.loadMore() } }
                    } else if list.more {
                        ProgressView().controlSize(.small).padding(10)
                            .task(id: list.tracks.count) { await list.loadMore() }
                    } else if list.tracks.isEmpty {
                        Text(emptyText).font(.system(size: 12)).foregroundColor(.secondary)
                            .padding(.top, openSearchArtist == nil ? 80 : 12)
                    }
                }
            }
            .onAppear { if showingQueue { reader.scrollTo(model.listIndex, anchor: .center) } }
            .onChange(of: model.listIndex) { index in
                if showingQueue { reader.scrollTo(index) }
            }
            .onChange(of: model.shuffledOrder != nil) { _ in
                if showingQueue { reader.scrollTo(model.listIndex, anchor: .center) }
            }
            .onChange(of: showingSearchQueue) { _ in
                if showingQueue { reader.scrollTo(model.listIndex, anchor: .center) }
            }
        }
    }

    private var emptyText: String {
        switch list.source {
        case .search: return "Треки не найдены"
        case .artist: return "У исполнителя нет доступных треков"
        case .album: return "В альбоме нет доступных треков"
        case .favorites: return "Пока нет любимых треков"
        case .playlist: return "В плейлисте нет доступных треков"
        case .queue: return "Очередь пуста"
        }
    }

    private func row(_ track: Track, index: Int) -> some View {
        let active = model.activeList === list && model.listIndex == index
        return Button {
            if active, model.isPlaying { model.togglePlay() }
            else if active, case .paused = model.phase { model.togglePlay() }
            else { model.playList(list, from: index) }
        } label: {
            HStack(spacing: 9) {
                Color.clear.frame(width: 32, height: 32)
                Text(track.title).font(.system(size: 12, weight: .medium))
                    .lineLimit(1).padding(.bottom, 15)
                Spacer(minLength: 4)
                if active {
                    Image(systemName: model.isPlaying ? "pause.fill" : "play.fill")
                        .font(.caption).foregroundStyle(waveGradient)
                }
                Text(fmtTime(track.durationSec))
                    .font(.system(size: 10).monospacedDigit()).foregroundColor(.secondary)
            }
        }
        .buttonStyle(LibraryRowStyle(active: active))
        .help("\(track.artist) — \(track.title)")
        .overlay(alignment: .leading) {
            // Ссылки поверх кнопки воспроизведения получают клик независимо от неё.
            HStack(spacing: 9) {
                AsyncImage(url: track.coverURL(size: 100)) { image in
                    image.resizable().scaledToFill()
                } placeholder: {
                    Color.white.opacity(0.08).overlay(Image(systemName: "music.note").font(.caption))
                }
                .frame(width: 32, height: 32)
                .clipShape(RoundedRectangle(cornerRadius: 5))
                .contentShape(Rectangle())
                .onTapGesture { if let album = track.linkedAlbum { model.openAlbum(album) } }
                .allowsHitTesting(track.albumId != nil)
                .help("Открыть альбом «\(track.album)»")
                ArtistLinks(model: model, track: track)
                    .font(.system(size: 11)).foregroundColor(.secondary)
                    .offset(y: 8)
            }
            .padding(.leading, 6).padding(.trailing, active ? 68 : 46)
        }
        .contextMenu { TrackMenu(model: model, track: track) }
    }
}

struct PlayerView: View {
    @ObservedObject var model: PlayerModel
    var isPinned: Bool
    var onPinToggle: () -> Void
    @State private var playHovering = false
    @AppStorage("librarySection") private var section = ""
    @AppStorage("playlistExpanded") private var playlistExpanded = false

    var body: some View {
        Group {
            if model.hasToken {
                VStack(spacing: 0) {
                    if model.current == nil { idleBody } else { playerBody }
                    if let favorites = model.favorites {
                        MusicPinStrip(model: model)
                        LibraryView(model: model, favorites: favorites, section: $section)
                            .id(ObjectIdentifier(favorites.client))
                            .onAppear { model.refreshMusicPins() }
                    }
                }
            } else {
                TokenView(model: model)
            }
        }
        .frame(width: 340)
        .background(backgroundLayer)
        .overlay(alignment: .topTrailing) {
            HStack(spacing: 0) {
                if model.current != nil {
                    HoverIcon(
                        symbol: "arrow.up.forward.app.fill", size: 10,
                        help: "Открыть трек на music.yandex.ru (плеер встанет на паузу)"
                    ) { model.openInBrowser() }
                }
                HoverIcon(
                    symbol: isPinned ? "pip.exit" : "pip.enter", size: 10,
                    help: isPinned ? "Вернуть в меню-бар" : "Открепить в плавающий виджет"
                ) { onPinToggle() }
            }
            .padding(4)
        }
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .environment(\.colorScheme, .dark)
        .onChange(of: section) { value in
            if value == "queue" { playlistExpanded = true }
            else if value.isEmpty || model.activeList != nil { playlistExpanded = false }
        }
        .onChange(of: model.activeList?.id) { id in
            // После перезапуска очередь появляется только при выборе первого списка.
            if id != nil && playlistExpanded { section = "queue" }
        }
    }

    private var isLoading: Bool {
        if case .loading = model.phase { return true }
        return false
    }

    // фон: тёмный градиент, поверх — блюр текущей обложки
    private var backgroundLayer: some View {
        ZStack {
            LinearGradient(
                colors: [Color(red: 0.14, green: 0.13, blue: 0.18),
                         Color(red: 0.08, green: 0.08, blue: 0.11)],
                startPoint: .top, endPoint: .bottom
            )
            if let img = model.artwork {
                Image(nsImage: img)
                    .resizable()
                    .scaledToFill()
                    .blur(radius: 55)
                    .saturation(1.5)
                    .opacity(0.55)
                Color.black.opacity(0.30)
            }
        }
        .clipped()
    }

    // MARK: волна ещё не запущена

    private var idleBody: some View {
        VStack(spacing: 10) {
            Button(action: model.togglePlay) {
                ZStack {
                    Circle()
                        .fill(waveGradient)
                        .frame(width: 58, height: 58)
                        .shadow(color: Color(red: 0.93, green: 0.26, blue: 0.62).opacity(0.5),
                                radius: 12, y: 4)
                    if isLoading {
                        ProgressView().controlSize(.small).tint(.white)
                    } else {
                        Image(systemName: "play.fill")
                            .font(.system(size: 22))
                            .foregroundColor(.white)
                    }
                }
            }
            .buttonStyle(.plain)
            .help("Запустить Мою волну")
            Text("Моя волна")
                .font(.system(size: 14, weight: .semibold))
                .foregroundColor(.white)
            if !model.statusLine.isEmpty {
                Text(model.statusLine)
                    .font(.system(size: 10))
                    .foregroundColor(.white.opacity(0.55))
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.vertical, 22)
        .padding(.horizontal, 16)
        .frame(maxWidth: .infinity)
    }

    // MARK: играем

    private var playerBody: some View {
        VStack(spacing: 10) {
            HStack(alignment: .center, spacing: 12) {
                if let album = model.current?.linkedAlbum {
                    Button { model.openAlbum(album) } label: { cover }
                        .buttonStyle(.plain)
                        .help("Открыть альбом «\(album.name)»")
                } else { cover }
                VStack(alignment: .leading, spacing: 3) {
                    Text(model.current?.title ?? "")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundColor(.white)
                        .lineLimit(2)
                    if let track = model.current {
                        ArtistLinks(model: model, track: track)
                            .font(.system(size: 11.5))
                            .foregroundColor(.white.opacity(0.7))
                    }
                    if let album = model.current?.album, !album.isEmpty, album != model.activeList?.title {
                        Text(album)
                            .font(.system(size: 10))
                            .foregroundColor(.white.opacity(0.4))
                            .lineLimit(1)
                    }
                    if let list = model.activeList {
                        Button {
                            let collapse = section == "queue" && model.destinations.isEmpty
                            model.destinations.removeAll()
                            section = collapse ? "" : "queue"
                        } label: {
                            HStack(spacing: 5) {
                                Image(systemName: "list.bullet")
                                Text(list.title).lineLimit(1)
                                Image(systemName: section == "queue" ? "chevron.up" : "chevron.down")
                                    .font(.system(size: 9, weight: .bold))
                            }
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundColor(section == "queue" ? .white : Color(red: 1, green: 0.62, blue: 0.8))
                            .padding(.horizontal, 8).padding(.vertical, 4)
                            .background(.white.opacity(section == "queue" ? 0.17 : 0.08), in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .help(section == "queue" ? "Скрыть плейлист" : "Показать плейлист")
                        .accessibilityLabel(section == "queue" ? "Скрыть плейлист" : "Показать плейлист")
                    } else if model.isTrackStation {
                        Text("волна по треку" + (model.seedTitle.map { ": \($0)" } ?? ""))
                            .font(.system(size: 9.5, weight: .medium))
                            .foregroundColor(Color(red: 0.95, green: 0.45, blue: 0.75))
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 14)
            }
            .contentShape(Rectangle())
            .contextMenu {
                if let track = model.current { TrackMenu(model: model, track: track) }
            }

            progressRow
            controlsRow

            if !model.statusLine.isEmpty {
                Text(model.statusLine)
                    .font(.system(size: 9.5))
                    .foregroundColor(.white.opacity(0.5))
                    .lineLimit(2)
            }
        }
        .padding(14)
    }

    private var cover: some View {
        Group {
            if let img = model.artwork {
                Image(nsImage: img).resizable().scaledToFill()
            } else {
                ZStack {
                    Rectangle().fill(Color.white.opacity(0.08))
                    Image(systemName: "music.note")
                        .font(.system(size: 26))
                        .foregroundColor(.white.opacity(0.4))
                }
            }
        }
        .frame(width: 84, height: 84)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .shadow(color: .black.opacity(0.45), radius: 10, y: 4)
    }

    private var progressRow: some View {
        let dur = Swift.max(model.current?.durationSec ?? 1, 1)
        return HStack(spacing: 8) {
            Text(fmtTime(model.elapsed))
                .font(.system(size: 10).monospacedDigit())
                .foregroundColor(.white.opacity(0.6))
                .frame(width: 32, alignment: .leading)
            BarSlider(
                value: Binding(
                    get: { Swift.min(model.elapsed, dur) },
                    set: { model.elapsed = $0 }
                ),
                total: dur,
                onEditingChanged: { editing in
                    model.isScrubbing = editing
                    if !editing { model.seek(to: model.elapsed) }
                }
            )
            Text(fmtTime(dur))
                .font(.system(size: 10).monospacedDigit())
                .foregroundColor(.white.opacity(0.6))
                .frame(width: 32, alignment: .trailing)
        }
    }

    private var controlsRow: some View {
        HStack(spacing: 0) {
            HoverIcon(
                symbol: model.currentLiked ? "heart.fill" : "heart",
                size: 15,
                color: model.currentLiked ? Color(red: 1.0, green: 0.3, blue: 0.4) : .white,
                disabled: model.current == nil,
                help: "Лайк"
            ) {
                withAnimation(.spring(response: 0.3, dampingFraction: 0.5)) { model.toggleLike() }
            }

            HoverIcon(
                symbol: model.currentDisliked ? "hand.thumbsdown.fill" : "hand.thumbsdown",
                size: 13,
                color: model.currentDisliked ? Color.orange : .white,
                disabled: model.current == nil,
                help: "Дизлайк (трек скипнется и больше не появится)"
            ) {
                model.toggleDislike()
            }

            if model.activeList != nil {
                HoverIcon(symbol: "shuffle", size: 13,
                          color: model.shuffledOrder == nil ? .white : Color(red: 1, green: 0.4, blue: 0.67),
                          help: model.shuffledOrder == nil ? "Перемешать очередь" : "Играть по порядку") {
                    model.toggleShuffle()
                }
            }

            Spacer()

            HoverIcon(symbol: "backward.fill", size: 15,
                      disabled: model.current == nil, help: "Назад") { model.prev() }

            playButton.padding(.horizontal, model.activeList == nil ? 12 : 7)

            HoverIcon(symbol: "forward.fill", size: 15,
                      disabled: !model.hasToken, help: "Дальше") { model.next() }

            Spacer()

            HoverIcon(
                symbol: "dot.radiowaves.left.and.right",
                size: 12,
                color: model.isTrackStation ? Color(red: 0.95, green: 0.45, blue: 0.75) : .white,
                disabled: model.current == nil,
                help: model.isTrackStation
                    ? "Сбросить фильтр — вернуть Мою волну"
                    : "Запустить волну по этому треку"
            ) {
                if model.isTrackStation { model.resetToMyWave() }
                else { model.startWaveFromCurrent() }
            }

            HStack(spacing: 5) {
                Image(systemName: volumeSymbol)
                    .font(.system(size: 10))
                    .foregroundColor(.white.opacity(0.55))
                    .frame(width: 14)
                BarSlider(
                    value: Binding(
                        get: { Double(model.volume) },
                        set: { model.setVolume(Float($0)) }
                    ),
                    total: 1.0
                )
                .frame(width: 56)
            }
        }
    }

    private var playButton: some View {
        Button(action: model.togglePlay) {
            ZStack {
                Circle()
                    .fill(.white)
                    .frame(width: 40, height: 40)
                    .shadow(color: .black.opacity(0.3), radius: 6, y: 2)
                if isLoading {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: model.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 16, weight: .bold))
                        .foregroundColor(.black.opacity(0.85))
                }
            }
            .scaleEffect(playHovering ? 1.07 : 1.0)
        }
        .buttonStyle(.plain)
        .onHover { playHovering = $0 }
        .animation(.spring(response: 0.25, dampingFraction: 0.6), value: playHovering)
        .help("Play/Pause")
    }

    private var volumeSymbol: String {
        if model.volume < 0.01 { return "speaker.slash.fill" }
        if model.volume < 0.5 { return "speaker.wave.1.fill" }
        return "speaker.wave.2.fill"
    }
}

struct TokenView: View {
    @ObservedObject var model: PlayerModel
    @State private var tokenInput = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                ZStack {
                    Circle().fill(waveGradient).frame(width: 26, height: 26)
                    Image(systemName: "key.fill")
                        .font(.system(size: 11))
                        .foregroundColor(.white)
                }
                Text("Токен Яндекс Музыки")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundColor(.white)
            }
            Text("Открой страницу OAuth, подтверди доступ — в адресной строке будет access_token=…  Скопируй его сюда. Токен сохранится в ~/.config/ymdl/token (общий с ymdl).")
                .font(.system(size: 11))
                .foregroundColor(.white.opacity(0.6))
                .fixedSize(horizontal: false, vertical: true)
            Button(action: {
                if let url = URL(string: OAUTH_URL) { NSWorkspace.shared.open(url) }
            }) {
                Text("Открыть страницу токена")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundColor(.white)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(Capsule().fill(waveGradient))
            }
            .buttonStyle(.plain)
            HStack {
                SecureField("Вставь токен…", text: $tokenInput)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 11))
                Button("Сохранить") {
                    let t = tokenInput.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !t.isEmpty else { return }
                    model.adopt(token: t, persist: true)
                }
                .disabled(tokenInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            if !model.statusLine.isEmpty {
                Text(model.statusLine)
                    .font(.system(size: 10))
                    .foregroundColor(.white.opacity(0.55))
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(14)
    }
}

// MARK: - Floating panel (открепляемый виджет)

final class FloatingPanel: NSPanel {
    init(content: NSView) {
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 344, height: 150),
            styleMask: [.titled, .closable, .fullSizeContentView, .nonactivatingPanel],
            backing: .buffered, defer: false
        )
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        isMovableByWindowBackground = true
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        level = .floating
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        becomesKeyOnlyIfNeeded = true
        isReleasedWhenClosed = false
        contentView = content
        setFrameAutosaveName("YMBarFloatingPanel")
    }
    override var canBecomeKey: Bool { true }
}

/// Безрамочная панель-«попап», которую мы сами позиционируем под иконкой в трее.
/// NSPopover в accessory-приложениях глючит (не закрывается transient, съезжает
/// позиция), поэтому рисуем свою.
final class AnchoredPanel: NSPanel {
    override var canBecomeKey: Bool { true }
}

// MARK: - GitHub releases (проверка обновлений)

struct GHRelease: Decodable {
    struct Asset: Decodable {
        let name: String
        let browser_download_url: String
    }
    let tag_name: String
    let assets: [Asset]
    let html_url: String
}

/// "v0.3.1" > APP_VERSION ?
func isNewerVersion(_ tag: String) -> Bool {
    func parts(_ s: String) -> [Int] {
        s.trimmingCharacters(in: CharacterSet(charactersIn: "vV "))
            .split(separator: ".").map { Int($0) ?? 0 }
    }
    let a = parts(tag), b = parts(APP_VERSION)
    for i in 0..<Swift.max(a.count, b.count) {
        let x = i < a.count ? a[i] : 0
        let y = i < b.count ? b[i] : 0
        if x != y { return x > y }
    }
    return false
}

// MARK: - App delegate

private enum TrayStyle: String, CaseIterable {
    case equalizer, artwork, timer, track

    var title: String {
        switch self {
        case .equalizer: return "Мини-эквалайзер"
        case .artwork: return "Обложка"
        case .timer: return "Таймер"
        case .track: return "Трек и таймер"
        }
    }
}

private func meterImage(_ frame: Int?) -> NSImage {
    let image = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { _ in
        NSColor.black.setFill()
        for i in 0..<4 {
            let phase = Double(frame ?? 0) * 2 * Double.pi / 30
            let amplitude = sin(phase * [2.0, 3.0, 2.0, 4.0][i] + Double(i) * 2.3)
            let height = frame == nil ? 3.0 : (8.5 + 4.5 * amplitude + 1.5 * sin(phase + Double(i))).rounded()
            let rect = NSRect(x: 1 + 4.5 * CGFloat(i), y: (18 - height) / 2, width: 2.5, height: height)
            NSBezierPath(roundedRect: rect, xRadius: 1.25, yRadius: 1.25).fill()
        }
        return true
    }
    image.isTemplate = true
    return image
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    var statusItem: NSStatusItem!
    let model = PlayerModel()
    var anchored: AnchoredPanel?
    var panel: FloatingPanel?
    var isPinned = UserDefaults.standard.bool(forKey: "pinned")
    var clickMonitorGlobal: Any?
    var clickMonitorLocal: Any?
    var pendingRelease: GHRelease?   // найденное обновление (новее APP_VERSION)

    func applicationWillTerminate(_ note: Notification) {
        model.savePlayback()
    }

    func applicationDidFinishLaunching(_ note: Notification) {
        NSApp.setActivationPolicy(.accessory)

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.target = self
        statusItem.button?.action = #selector(statusClicked(_:))
        statusItem.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])

        model.onTick = { [weak self] in self?.refreshTitle() }
        model.bootstrap()
        refreshTitle()

        if isPinned { showPanel() }

        // проверка обновлений: через пару секунд после старта и дальше раз в 6 часов
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            self?.checkForUpdates(interactive: false)
        }
        Timer.scheduledTimer(withTimeInterval: 6 * 3600, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.checkForUpdates(interactive: false) }
        }
    }

    // MARK: title

    private var trayStyle = TrayStyle(rawValue: UserDefaults.standard.string(forKey: "trayStyle") ?? "")
        ?? (UserDefaults.standard.object(forKey: "trayCompact") as? Bool == false ? .track : .equalizer)
    private lazy var meterFrames = (0..<30).map { meterImage($0) }
    private lazy var restingMeter = meterImage(nil)
    private var meterFrame = 0
    private var meterTimer: Timer?
    private var coverSource: NSImage?
    private var coverPaused = false
    private var smallCover: NSImage?

    // Меняем только картинку кнопки. Таймер плеера и пересчёт высоты окна остаются независимыми.
    private func animateMeter(_ running: Bool) {
        guard running else {
            meterTimer?.invalidate()
            meterTimer = nil
            return
        }
        guard meterTimer == nil else { return }
        meterTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.meterTimer != nil else { return }
                self.meterFrame = (self.meterFrame + 1) % self.meterFrames.count
                self.statusItem.button?.image = self.meterFrames[self.meterFrame]
            }
        }
        meterTimer?.tolerance = 0.015
    }

    private func trayCover(_ art: NSImage, paused: Bool) -> NSImage {
        if coverSource === art, paused == coverPaused, let smallCover { return smallCover }
        let image = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { rect in
            NSBezierPath(roundedRect: rect, xRadius: 4, yRadius: 4).addClip()
            let size = art.size
            let side = min(size.width, size.height)
            let crop = NSRect(x: (size.width - side) / 2, y: (size.height - side) / 2, width: side, height: side)
            art.draw(in: rect, from: crop, operation: .sourceOver, fraction: 1)
            if paused {
                NSColor.black.withAlphaComponent(0.45).setFill()
                rect.fill()
                NSColor.white.setFill()
                for x: CGFloat in [5.5, 10.5] {
                    NSBezierPath(roundedRect: NSRect(x: x, y: 5, width: 2, height: 8), xRadius: 1, yRadius: 1).fill()
                }
            }
            return true
        }
        coverSource = art
        coverPaused = paused
        smallCover = image
        return image
    }

    func refreshTitle() {
        guard let btn = statusItem.button else { return }
        let moving = trayStyle == .equalizer && model.playbackAdvancing
        animateMeter(moving && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
        if trayStyle != .artwork || model.artwork == nil {
            coverSource = nil
            smallCover = nil
        }
        func icon(_ name: String) -> NSImage? {
            NSImage(systemSymbolName: name, accessibilityDescription: "Yandex Music")
        }
        let (text, image): (String, NSImage?) = {
            if !model.hasToken { return ("", icon("music.note")) }
            switch model.phase {
            case .playing, .paused, .loading:
                guard let t = model.current else { return ("", icon("music.note")) }
                if trayStyle == .equalizer {
                    return ("", moving ? meterFrames[meterFrame] : restingMeter)
                }
                if trayStyle == .artwork {
                    guard let art = model.artwork else { return ("", icon("music.note")) }
                    return ("", trayCover(art, paused: !model.isPlaying))
                }
                let state = icon(model.isPlaying ? "play.fill" : "pause.fill")
                let time = fmtTime(model.elapsed)
                if trayStyle == .timer { return (" \(time)", state) }
                var name = "\(t.title) — \(t.artist)"
                if name.count > 24 { name = String(name.prefix(23)) + "…" }
                return (" \(name)  \(time)", state)
            case .error:
                return ("", icon("exclamationmark.triangle"))
            default:
                return ("", icon("music.note"))
            }
        }()
        btn.image = image
        btn.imagePosition = text.isEmpty ? .imageOnly : .imageLeading
        btn.font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        btn.title = text
        btn.toolTip = model.current.map { "\($0.title) — \($0.artist)\n\($0.album)\n\(fmtTime(model.elapsed)) / \(fmtTime($0.durationSec))" }
            ?? (model.hasToken ? "MyWaveBar Yandex Music" : "MyWaveBar Yandex Music — нужен токен (клик)")
        btn.setAccessibilityLabel(btn.toolTip)

        // окна подстраиваем под высоту контента (token-view ↔ плеер)
        if let p = panel, p.isVisible, let cv = p.contentView {
            let fit = cv.fittingSize
            if fit.height > 10, abs(cv.frame.height - fit.height) > 2 {
                let top = p.frame.maxY
                p.setContentSize(fit)
                let bottom = p.screen?.visibleFrame.minY ?? p.frame.minY
                p.setFrameOrigin(NSPoint(x: p.frame.minX, y: max(bottom, top - p.frame.height)))
            }
        }
        if let a = anchored, a.isVisible, let cv = a.contentView {
            let fit = cv.fittingSize
            if fit.height > 10, abs(a.frame.height - fit.height) > 2 {
                let top = a.frame.maxY  // растём вниз, верх остаётся под иконкой
                a.setContentSize(fit)
                a.setFrameOrigin(NSPoint(x: a.frame.origin.x, y: top - fit.height))
            }
        }
    }

    // MARK: clicks

    @objc func statusClicked(_ sender: NSStatusBarButton) {
        if NSApp.currentEvent?.type == .rightMouseUp {
            showMenu()
            return
        }
        if isPinned {
            // виджет уже на столе — просто поднимем его
            model.refreshMusicPins()
            panel?.orderFrontRegardless()
            return
        }
        toggleAnchored()
    }

    func makeHostingView() -> NSView {
        let view = PlayerView(model: model, isPinned: isPinned) { [weak self] in self?.togglePin() }
        return NSHostingView(rootView: view)
    }

    // MARK: попап под иконкой (своя панель вместо NSPopover)

    func toggleAnchored() {
        if anchored != nil {
            closeAnchored()
            return
        }
        guard let btn = statusItem.button, let btnWindow = btn.window else { return }

        let hv = makeHostingView()
        var size = hv.fittingSize
        if size.width < 10 { size = NSSize(width: 340, height: 160) }

        let p = AnchoredPanel(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered, defer: false
        )
        p.isOpaque = false
        p.backgroundColor = .clear
        p.hasShadow = true
        p.level = .popUpMenu
        p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        p.isReleasedWhenClosed = false
        p.contentView = hv

        // позиция: по центру под иконкой, с зажимом в границы экрана
        let btnRect = btnWindow.convertToScreen(btn.convert(btn.bounds, to: nil))
        var x = btnRect.midX - size.width / 2
        if let screen = btnWindow.screen ?? NSScreen.main {
            x = Swift.min(Swift.max(x, screen.visibleFrame.minX + 8),
                          screen.visibleFrame.maxX - size.width - 8)
        }
        p.setFrameOrigin(NSPoint(x: x, y: btnRect.minY - size.height - 6))

        p.orderFrontRegardless()
        p.makeKey()
        anchored = p
        installClickMonitors()
    }

    func closeAnchored() {
        removeClickMonitors()
        anchored?.close()
        anchored = nil
    }

    private func installClickMonitors() {
        // клик в другом приложении
        clickMonitorGlobal = NSEvent.addGlobalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown]
        ) { [weak self] _ in
            Task { @MainActor in self?.closeAnchored() }
        }
        // клик в нашем приложении, но вне попапа (кроме кнопки в трее — ей рулит statusClicked)
        clickMonitorLocal = NSEvent.addLocalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown]
        ) { [weak self] ev in
            if let self, let a = self.anchored,
               ev.window !== a, ev.window !== self.statusItem.button?.window {
                self.closeAnchored()
            }
            return ev
        }
    }

    private func removeClickMonitors() {
        if let m = clickMonitorGlobal { NSEvent.removeMonitor(m); clickMonitorGlobal = nil }
        if let m = clickMonitorLocal { NSEvent.removeMonitor(m); clickMonitorLocal = nil }
    }

    func togglePin() {
        isPinned.toggle()
        UserDefaults.standard.set(isPinned, forKey: "pinned")
        closeAnchored()
        if isPinned {
            showPanel()
        } else {
            panel?.close()
            panel = nil
        }
    }

    func showPanel() {
        let hv = makeHostingView()
        if panel == nil {
            let p = FloatingPanel(content: hv)
            p.delegate = self
            panel = p
        } else {
            panel?.contentView = hv
        }
        if let p = panel {
            let fit = hv.fittingSize
            if fit.height > 10 { p.setContentSize(fit) }
            p.orderFrontRegardless()
        }
    }

    func windowWillClose(_ notification: Notification) {
        if (notification.object as? FloatingPanel) === panel {
            isPinned = false
            UserDefaults.standard.set(false, forKey: "pinned")
            panel = nil
        }
    }

    // MARK: updates

    func checkForUpdates(interactive: Bool) {
        Task {
            var rel: GHRelease?
            if let url = URL(string: "https://api.github.com/repos/\(REPO_SLUG)/releases/latest") {
                var req = URLRequest(url: url, timeoutInterval: 15)
                req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
                if let (data, resp) = try? await URLSession.shared.data(for: req),
                   (resp as? HTTPURLResponse)?.statusCode == 200 {
                    rel = try? JSONDecoder().decode(GHRelease.self, from: data)
                }
            }
            if let rel, isNewerVersion(rel.tag_name) {
                pendingRelease = rel
                if interactive { offerUpdate(rel) }
            } else if interactive {
                alertInfo(rel == nil
                    ? "Не удалось проверить обновления (нет сети или GitHub недоступен)."
                    : "У тебя последняя версия — v\(APP_VERSION).")
            }
        }
    }

    func offerUpdate(_ rel: GHRelease) {
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.messageText = "Доступно обновление \(rel.tag_name)"
        a.informativeText = "Сейчас установлена v\(APP_VERSION). Обновить? Приложение перезапустится."
        a.addButton(withTitle: "Обновить")
        a.addButton(withTitle: "Позже")
        if a.runModal() == .alertFirstButtonReturn { installUpdate(rel) }
    }

    func installUpdate(_ rel: GHRelease) {
        let appPath = Bundle.main.bundlePath
        guard appPath.hasSuffix(".app"),
              let asset = rel.assets.first(where: { $0.name.hasSuffix(".zip") }),
              let url = URL(string: asset.browser_download_url) else {
            // dev-режим (голый бинарник) или нет zip-ассета — просто откроем Releases
            if let u = URL(string: "https://github.com/\(REPO_SLUG)/releases") { NSWorkspace.shared.open(u) }
            return
        }
        model.statusLine = "Скачиваю \(rel.tag_name)…"
        Task {
            do {
                let (tmpZip, _) = try await URLSession.shared.download(from: url)
                let workDir = FileManager.default.temporaryDirectory
                    .appendingPathComponent("ymbar-update-\(rel.tag_name)")
                try? FileManager.default.removeItem(at: workDir)
                try FileManager.default.createDirectory(at: workDir, withIntermediateDirectories: true)
                let unzip = Process()
                unzip.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
                unzip.arguments = ["-x", "-k", tmpZip.path, workDir.path]
                try unzip.run()
                unzip.waitUntilExit()
                guard unzip.terminationStatus == 0,
                      let newApp = try FileManager.default.contentsOfDirectory(atPath: workDir.path)
                          .first(where: { $0.hasSuffix(".app") }) else {
                    throw YMError.badResponse("архив обновления не распаковался")
                }
                try FileManager.default.removeItem(atPath: appPath)
                try FileManager.default.moveItem(
                    atPath: workDir.appendingPathComponent(newApp).path, toPath: appPath)
                let reopen = Process()
                reopen.executableURL = URL(fileURLWithPath: "/usr/bin/open")
                reopen.arguments = ["-n", appPath]
                try reopen.run()
                NSApp.terminate(nil)
            } catch {
                model.statusLine = ""
                alertInfo("Обновление не удалось: \(error.localizedDescription)")
            }
        }
    }

    func alertInfo(_ text: String) {
        NSApp.activate(ignoringOtherApps: true)
        let a = NSAlert()
        a.messageText = "MyWaveBar Yandex Music"
        a.informativeText = text
        a.runModal()
    }

    // MARK: menu (правый клик)

    private func trackPageItem(_ title: String, page: Any?) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: page == nil ? nil : #selector(menuOpenTrackPage(_:)),
                              keyEquivalent: "")
        item.target = self
        // Пока открыто меню, плеер может перейти к другой песне.
        item.representedObject = page
        return item
    }

    func showMenu() {
        closeAnchored()
        let menu = NSMenu()
        let waveTitle = model.current == nil || model.activeList != nil ? "▶ Запустить Мою волну" : "↻ Перезапустить волну"
        menu.addItem(withTitle: waveTitle, action: #selector(menuWave), keyEquivalent: "").target = self
        if let track = model.current {
            menu.addItem(withTitle: "Открыть в браузере",
                         action: #selector(menuOpenInBrowser), keyEquivalent: "").target = self
            if track.performers.count > 1 {
                let item = menu.addItem(withTitle: "Открыть исполнителя", action: nil, keyEquivalent: "")
                let artists = NSMenu(title: item.title)
                for artist in track.performers {
                    artists.addItem(trackPageItem(artist.name, page: artist))
                }
                item.submenu = artists
            } else {
                menu.addItem(trackPageItem("Открыть исполнителя", page: track.performers.first))
            }
            menu.addItem(trackPageItem("Открыть альбом", page: track.linkedAlbum))
            if model.isTrackStation {
                menu.addItem(withTitle: "Сбросить фильтр — вернуть Мою волну",
                             action: #selector(menuResetStation), keyEquivalent: "").target = self
            } else {
                menu.addItem(withTitle: "Волна по текущему треку",
                             action: #selector(menuTrackStation), keyEquivalent: "").target = self
            }
        }
        let autoplay = NSMenuItem(title: "Включать похожие треки",
                                  action: #selector(menuToggleAutoplay), keyEquivalent: "")
        autoplay.target = self
        autoplay.state = model.autoplaySimilar ? .on : .off
        menu.addItem(autoplay)
        menu.addItem(withTitle: isPinned ? "Прикрепить обратно в меню-бар" : "Открепить в плавающий виджет",
                     action: #selector(menuPin), keyEquivalent: "").target = self
        let styleItem = menu.addItem(withTitle: "Вид в строке меню", action: nil, keyEquivalent: "")
        let styles = NSMenu(title: styleItem.title)
        for style in TrayStyle.allCases {
            let option = styles.addItem(withTitle: style.title, action: #selector(menuTrayStyle(_:)), keyEquivalent: "")
            option.target = self
            option.representedObject = style.rawValue
            option.state = style == trayStyle ? .on : .off
        }
        styleItem.submenu = styles
        if Bundle.main.bundlePath.hasSuffix(".app") {
            let loginItem = NSMenuItem(title: "Запускать при входе",
                                       action: #selector(menuToggleLaunchAtLogin), keyEquivalent: "")
            loginItem.target = self
            loginItem.state = SMAppService.mainApp.status == .enabled ? .on : .off
            menu.addItem(loginItem)
        }
        menu.addItem(.separator())
        menu.addItem(withTitle: "Сменить токен…", action: #selector(menuResetToken), keyEquivalent: "").target = self
        menu.addItem(.separator())
        if let rel = pendingRelease {
            menu.addItem(withTitle: "⬆ Обновить до \(rel.tag_name)…",
                         action: #selector(menuInstallUpdate), keyEquivalent: "").target = self
        } else {
            menu.addItem(withTitle: "Проверить обновления…",
                         action: #selector(menuCheckUpdates), keyEquivalent: "").target = self
        }
        menu.addItem(withTitle: "MyWaveBar Yandex Music v\(APP_VERSION)", action: nil, keyEquivalent: "")
        menu.addItem(withTitle: "Выйти", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")

        statusItem.menu = menu
        statusItem.button?.performClick(nil)
        DispatchQueue.main.async { [weak self] in self?.statusItem.menu = nil }
    }

    @objc func menuWave() { model.startWave(station: model.station, seed: model.seedTitle) }
    @objc func menuToggleAutoplay() { model.autoplaySimilar.toggle() }
    @objc func menuTrackStation() { model.startWaveFromCurrent() }
    @objc func menuOpenInBrowser() { model.openInBrowser() }
    @objc func menuOpenTrackPage(_ sender: NSMenuItem) {
        switch sender.representedObject {
        case let artist as YMArtist: model.openArtist(artist)
        case let album as YMAlbum: model.openAlbum(album)
        default: return
        }
        // Показываем плеер после закрытия системного меню.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if self.isPinned { self.panel?.orderFrontRegardless() }
            else if self.anchored == nil { self.toggleAnchored() }
        }
    }
    @objc func menuResetStation() { model.resetToMyWave() }
    @objc func menuCheckUpdates() { checkForUpdates(interactive: true) }
    @objc func menuInstallUpdate() { if let rel = pendingRelease { offerUpdate(rel) } }
    @objc func menuPin() { togglePin() }
    @objc func menuToggleLaunchAtLogin() {
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            } else {
                try SMAppService.mainApp.register()
            }
        } catch {
            alertInfo("Не получилось переключить автозапуск: \(error.localizedDescription)")
        }
    }
    @objc func menuTrayStyle(_ sender: NSMenuItem) {
        guard let value = sender.representedObject as? String, let style = TrayStyle(rawValue: value) else { return }
        trayStyle = style
        UserDefaults.standard.set(value, forKey: "trayStyle")
        refreshTitle()
    }
    @objc func menuResetToken() {
        model.resetToken()
        if isPinned { showPanel() } else if anchored == nil { toggleAnchored() }
    }
}

// MARK: - main

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    withExtendedLifetime(delegate) { app.run() }
}
