// YaMusicBar — форк MyWaveBar от meduzkin с коллекцией, исполнителями и поиском.
//
// Один бинарник, без зависимостей: неофициальный API Яндекс Музыки
// (тот же, что у yandex-music-downloader/ymdl.py), стрим mp3 через AVPlayer.
// Токен ищется в: $YANDEX_MUSIC_TOKEN → ~/.config/ymdl/token → ~/.secrets/yandex-music.
//
// UI: обложка, название и индикатор в трее; левый клик — попап с обложкой/контролами;
// Правый клик открывает меню действий и настроек.

import AppKit
import AVFoundation
import Combine
import CoreAudio
import CryptoKit
import MediaPlayer
import MediaToolbox
import os
import ServiceManagement
import SwiftUI

let APP_NAME = "YaMusicBar"
let APP_VERSION = "0.18.2"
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
    struct Cover: Codable, Hashable { let uri: String?; let itemsUri: [String]? }
    let owner: Owner?
    let uid: FlexID?
    let kind: FlexID?
    let playlistUuid: String?
    let title: String?
    let trackCount: Int?
    var cover: Cover? = nil
    var coverUri: String? = nil

    var coverURL: URL? {
        guard let raw = [cover?.uri, coverUri, cover?.itemsUri?.first].compactMap({ $0 }).first(where: { !$0.isEmpty }) else { return nil }
        let path = raw.replacingOccurrences(of: "%%", with: "100x100")
        return URL(string: path.hasPrefix("https://") ? path : "https://" + path)
    }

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

    init?(_ source: TrackList.Source) {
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
            imageURL = playlist.coverURL
        default: return nil
        }
    }
}

private struct PinsResult: Decodable { let pins: [PinEntry] }

private struct PinEntry: Decodable {
    struct Fields: Decodable {
        let id, uid, kind: FlexID?
        let name, title, playlistUuid, coverUri: String?
        let cover: YMPlaylist.Cover?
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
                                      playlistUuid: data.playlistUuid, title: data.title, trackCount: nil,
                                      cover: data.cover, coverUri: data.coverUri)
            pin = MusicPin(.playlist(playlist))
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

    func matches(_ other: Source) -> Bool {
        switch (source, other) {
        case let (.artist(a), .artist(b)): return a.id == b.id
        case let (.album(a), .album(b)): return a.id == b.id
        case let (.playlist(a), .playlist(b)):
            return a.id == b.id || (a.favoriteID != nil && a.favoriteID == b.favoriteID)
        default: return false
        }
    }

    // После добавления песни очередь остаётся прежней, а страницу загружаем заново.
    func playlistDidChange(_ playlist: YMPlaylist) {
        if matches(.playlist(playlist)) { edited = true }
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

// MARK: - Эквалайзер

private enum EqualizerBand {
    static let frequencies = [60, 150, 400, 1000, 2500, 6000, 15000]
    static let labels = ["60", "150", "400", "1k", "2,5k", "6k", "15k"]
    static let range = -6...6
    static let flat = [Int](repeating: 0, count: frequencies.count)

    static func normalize(_ gains: [Int]) -> [Int] {
        guard gains.count == frequencies.count else { return flat }
        return gains.map { min(range.upperBound, max(range.lowerBound, $0)) }
    }
}

private typealias EqualizerGains = SIMD8<Double>

private struct EqualizerSettings: Equatable, Sendable {
    var gains = EqualizerGains.zero
    var limitsPeaks = false
}

@MainActor
private final class EqualizerModel: ObservableObject {
    struct Profile: Codable, Equatable {
        var enabled = false
        var gains = EqualizerBand.flat
    }

    struct Preset: Codable {
        let name: String
        let gains: [Int]
    }

    static let presets = [
        Preset(name: "Ровный", gains: EqualizerBand.flat),
        Preset(name: "Рок", gains: [3, 2, -1, -2, 1, 3, 2]),
        Preset(name: "Метал", gains: [2, 2, -2, -1, 3, 3, 1]),
        Preset(name: "Поп", gains: [-1, 1, 2, 3, 2, 1, -1]),
        Preset(name: "Басы", gains: [6, 4, 1, 0, 0, 0, 0]),
        Preset(name: "Вокал", gains: [-3, -2, 0, 2, 4, 2, 0]),
        Preset(name: "Электроника", gains: [4, 2, 0, -2, 0, 2, 4])
    ]

    @Published private(set) var profile = Profile()
    @Published private(set) var outputName = "Системный выход"
    @Published private(set) var savedPresets: [Preset] = []
    @Published var limitsPeaks = UserDefaults.standard.bool(forKey: "equalizer.limitsPeaks") {
        didSet {
            defaults.set(limitsPeaks, forKey: "equalizer.limitsPeaks")
            updateAudio()
        }
    }
    let audioSettings = OSAllocatedUnfairLock(initialState: EqualizerSettings())

    private let defaults = UserDefaults.standard
    private var profiles: [String: Profile] = [:]
    private var outputKey = "default"
    private var outputListener: AudioObjectPropertyListenerBlock?
    private var observedDevice: AudioObjectID?

    private nonisolated static func address(_ selector: AudioObjectPropertySelector,
                                            scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal)
        -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    init() {
        let decoder = PropertyListDecoder()
        if let data = defaults.data(forKey: "equalizer.profiles"),
           let saved = try? decoder.decode([String: Profile].self, from: data) {
            profiles = saved.mapValues { Profile(enabled: $0.enabled, gains: EqualizerBand.normalize($0.gains)) }
            profile = profiles[outputKey] ?? Profile()
        }
        if let data = defaults.data(forKey: "equalizer.presets"),
           let saved = try? decoder.decode([Preset].self, from: data) {
            savedPresets = saved.map { Preset(name: $0.name, gains: EqualizerBand.normalize($0.gains)) }
        }

        let listener: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            Task { @MainActor in self?.refreshOutput() }
        }
        var address = Self.address(kAudioHardwarePropertyDefaultOutputDevice)
        if AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, .main, listener) == noErr {
            outputListener = listener
        }
        refreshOutput()
        updateAudio()
    }

    deinit {
        guard let outputListener else { return }
        var address = Self.address(kAudioHardwarePropertyDefaultOutputDevice)
        AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, .main, outputListener)
        if let observedDevice {
            address = Self.address(kAudioDevicePropertyDataSource, scope: kAudioDevicePropertyScopeOutput)
            AudioObjectRemovePropertyListenerBlock(observedDevice, &address, .main, outputListener)
        }
    }

    func setEnabled(_ enabled: Bool) {
        save(Profile(enabled: enabled, gains: profile.gains))
    }

    func setGain(_ gain: Int, for band: Int) {
        var gains = profile.gains
        gains[band] = gain
        save(Profile(enabled: true, gains: EqualizerBand.normalize(gains)))
    }

    func choose(_ preset: Preset) {
        save(Profile(enabled: true, gains: preset.gains))
    }

    func reset() {
        save(Profile(enabled: profile.enabled, gains: EqualizerBand.flat))
    }

    func savePreset(named title: String) {
        let name = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        let preset = Preset(name: name, gains: profile.gains)
        if let i = savedPresets.firstIndex(where: { $0.name.caseInsensitiveCompare(name) == .orderedSame }) {
            savedPresets[i] = preset
        } else {
            savedPresets.append(preset)
        }
        if let data = try? PropertyListEncoder().encode(savedPresets) {
            defaults.set(data, forKey: "equalizer.presets")
        }
    }

    private func save(_ newProfile: Profile) {
        guard newProfile != profile else { return }
        profile = newProfile
        updateAudio()
        profiles[outputKey] = newProfile
        if let data = try? PropertyListEncoder().encode(profiles) {
            defaults.set(data, forKey: "equalizer.profiles")
        }
    }

    private func updateAudio() {
        var gains = EqualizerGains.zero
        if profile.enabled {
            for (i, gain) in profile.gains.enumerated() { gains[i] = Double(gain) }
        }
        let settings = EqualizerSettings(gains: gains, limitsPeaks: limitsPeaks)
        audioSettings.withLock { $0 = settings }
    }

    private func refreshOutput() {
        let system = AudioObjectID(kAudioObjectSystemObject)
        var address = Self.address(kAudioHardwarePropertyDefaultOutputDevice)
        var device = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(system, &address, 0, nil, &size, &device) == noErr,
              device != AudioObjectID(kAudioObjectUnknown) else { return }

        address = Self.address(kAudioDevicePropertyDataSource, scope: kAudioDevicePropertyScopeOutput)
        if let outputListener, observedDevice != device {
            if let observedDevice {
                AudioObjectRemovePropertyListenerBlock(observedDevice, &address, .main, outputListener)
            }
            observedDevice = nil
            if AudioObjectHasProperty(device, &address),
               AudioObjectAddPropertyListenerBlock(device, &address, .main, outputListener) == noErr {
                observedDevice = device
            }
        }
        var source: UInt32 = 0
        let hasSource = AudioObjectHasProperty(device, &address)
            && AudioObjectGetPropertyData(device, &address, 0, nil, &size, &source) == noErr

        guard let uid = deviceString(kAudioDevicePropertyDeviceUID, device: device) else { return }
        let key = hasSource ? "\(uid)/\(source)" : uid
        guard key != outputKey else { return }
        outputKey = key
        outputName = deviceString(kAudioObjectPropertyName, device: device) ?? "Системный выход"
        profile = profiles[key] ?? Profile()
        updateAudio()
    }

    private func deviceString(_ selector: AudioObjectPropertySelector, device: AudioObjectID) -> String? {
        var address = Self.address(selector)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout.size(ofValue: value))
        guard AudioObjectGetPropertyData(device, &address, 0, nil, &size, &value) == noErr else { return nil }
        return value.map { $0.takeRetainedValue() as String }
    }
}

private final class EqualizerDSP {
    private struct Delay {
        var first = EqualizerGains.zero
        var second = EqualizerGains.zero
    }

    private struct Channel {
        var current = Delay()
        var next = Delay()
    }

    private struct Curve {
        var b0 = EqualizerGains.zero
        var b1 = EqualizerGains.zero
        var b2 = EqualizerGains.zero
        var a2 = EqualizerGains.zero
        var bands: UInt8 = 0
        var limitsPeaks = false

        init() {}

        init(settings: EqualizerSettings, rate: Double) {
            let gains = settings.gains
            limitsPeaks = settings.limitsPeaks
            // Peaking EQ, RBJ Audio EQ Cookbook.
            for (i, frequency) in EqualizerBand.frequencies.enumerated()
                where Double(frequency) < rate * 0.49 && gains[i] != 0 {
                let omega = 2 * Double.pi * Double(frequency) / rate
                let alpha = sin(omega) / 2
                let amplitude = pow(10.0, gains[i] / 40)
                let scale = 1 / (1 + alpha / amplitude)
                b0[i] = (1 + alpha * amplitude) * scale
                b1[i] = -2 * cos(omega) * scale
                b2[i] = (1 - alpha * amplitude) * scale
                a2[i] = (1 - alpha / amplitude) * scale
                bands |= UInt8(1) << i
            }
        }

        func filter(_ input: Double, delay: inout Delay) -> Double {
            guard bands != 0, input.isFinite else { return input }
            var output = input
            var remaining = bands
            while remaining != 0 {
                let i = remaining.trailingZeroBitCount
                remaining &= remaining - 1
                let value = b0[i] * output + delay.first[i]
                delay.first[i] = b1[i] * (output - value) + delay.second[i]
                delay.second[i] = b2[i] * output - a2[i] * value
                output = value
            }
            guard limitsPeaks else { return output }
            // Мягко ограничиваем только пики вблизи предельного уровня.
            let excess = abs(output) - 0.95
            guard excess > 0 else { return output }
            let peak = 0.95 + 0.05 * (excess / (excess + 0.05))
            return output < 0 ? -peak : peak
        }
    }

    private let settings: OSAllocatedUnfairLock<EqualizerSettings>
    private var channels: [Channel] = []
    private var rate: Double = 0
    private var applied = EqualizerSettings()
    private var current = Curve()
    private var next = Curve()
    private var fadeLength = 1
    private var fadeRemaining = 0

    init(settings: OSAllocatedUnfairLock<EqualizerSettings>) {
        self.settings = settings
    }

    func prepare(rate: Double, channelCount: Int) {
        self.rate = rate
        channels = [Channel](repeating: Channel(), count: channelCount)
        fadeLength = max(1, Int(rate * 0.02))
        fadeRemaining = 0
        applied = settings.withLockIfAvailable { $0 } ?? applied
        current = Curve(settings: applied, rate: rate)
    }

    func process(_ buffers: UnsafeMutableAudioBufferListPointer, frames: Int, bytes: Int, discontinuity: Bool) {
        if discontinuity {
            applied = settings.withLockIfAvailable { $0 } ?? applied
            current = Curve(settings: applied, rate: rate)
            fadeRemaining = 0
            for i in channels.indices { channels[i] = Channel() }
        } else if fadeRemaining == 0, let requested = settings.withLockIfAvailable({ $0 }), requested != applied {
            applied = requested
            next = Curve(settings: requested, rate: rate)
            fadeRemaining = fadeLength
        }
        guard current.bands != 0 || fadeRemaining != 0 else { return }

        var channelCount = 0
        for buffer in buffers {
            let count = Int(buffer.mNumberChannels)
            guard count > 0, buffer.mData != nil, frames <= Int(buffer.mDataByteSize) / (count * bytes) else { return }
            channelCount += count
        }
        guard channelCount == channels.count else { return }

        let fading = fadeRemaining > 0
        let completed = fading && frames >= fadeRemaining
        let fadeStart = fadeLength - fadeRemaining
        var channel = 0
        for buffer in buffers {
            guard let data = buffer.mData else { return }
            let stride = Int(buffer.mNumberChannels) * bytes
            for lane in 0..<Int(buffer.mNumberChannels) {
                var memory = channels[channel]
                var offset = lane * bytes
                for frame in 0..<frames {
                    if bytes == 4 {
                        let input = data.load(fromByteOffset: offset, as: Float.self)
                        let result = sample(Double(input), memory: &memory, fading: fading, step: fadeStart + frame)
                        data.storeBytes(of: Float(result), toByteOffset: offset, as: Float.self)
                    } else {
                        let input = data.load(fromByteOffset: offset, as: Int16.self)
                        let result = sample(Double(input) / 32768, memory: &memory, fading: fading, step: fadeStart + frame)
                        let pcm = Int16(clamping: Int((result * 32768).rounded()))
                        data.storeBytes(of: pcm, toByteOffset: offset, as: Int16.self)
                    }
                    offset += stride
                }
                if completed { memory = Channel(current: memory.next) }
                channels[channel] = memory
                channel += 1
            }
        }
        if fading {
            fadeRemaining = max(0, fadeRemaining - frames)
            if completed { current = next }
        }
    }

    private func sample(_ input: Double, memory: inout Channel, fading: Bool, step: Int) -> Double {
        guard fading else { return current.filter(input, delay: &memory.current) }
        let to = next.filter(input, delay: &memory.next)
        guard step < fadeLength else { return to }
        let from = current.filter(input, delay: &memory.current)
        return from + (to - from) * Double(step + 1) / Double(fadeLength)
    }
}

// MARK: - Четыре полосы по декодированному звуку текущего AVPlayerItem

private final class TrackMeter {
    typealias Bands = SIMD4<Float>
    private let equalizer: EqualizerDSP

    init(equalizerSettings: OSAllocatedUnfairLock<EqualizerSettings>) {
        equalizer = EqualizerDSP(settings: equalizerSettings)
    }

    // Четыре полосовых фильтра второго порядка, отдельная память для каждого канала.
    private struct Filters {
        var b = Bands.zero, a1 = Bands.zero, a2 = Bands.zero
        var z1 = Bands.zero, z2 = Bands.zero

        init(rate: Double) {
            let edges = [30.0, 160, 600, 3500, min(16000, rate * 0.47)]
            for i in 0..<4 {
                let low = tan(.pi * edges[i] / rate)
                let high = tan(.pi * edges[i + 1] / rate)
                let width = high - low
                let scale = 1 + width + low * high
                b[i] = Float(width / scale)
                a1[i] = Float(2 * (low * high - 1) / scale)
                a2[i] = Float((1 - width + low * high) / scale)
            }
        }

        mutating func power(_ sample: Float) -> Bands {
            let input = b * sample
            let output = input + z1
            z1 = z2 - a1 * output
            z2 = -input - a2 * output
            return output * output
        }
    }

    // AVPlayer декодирует с опережением. Храним только уровни с метками времени.
    private struct Window: Sendable {
        var time: Double = .nan
        var power = Bands.zero
    }
    private let windows = OSAllocatedUnfairLock(initialState: [Window](repeating: Window(), count: 256))
    private var next = 0
    private var rate: Double = 0
    private var sampleBytes = 0
    private var left = Filters(rate: 44100), right = Filters(rate: 44100)
    private var sum = Bands.zero
    private var count = 0
    private var windowLength = 0

    private func prepare(_ format: AudioStreamBasicDescription) {
        rate = 0
        let flags = format.mFormatFlags
        guard format.mFormatID == kAudioFormatLinearPCM, format.mSampleRate.isFinite, format.mSampleRate >= 8000,
              flags & kAudioFormatFlagIsBigEndian == 0 else { return }
        if flags & kAudioFormatFlagIsFloat != 0, format.mBitsPerChannel == 32 { sampleBytes = 4 }
        else if flags & kAudioFormatFlagIsSignedInteger != 0, format.mBitsPerChannel == 16 { sampleBytes = 2 }
        else { return }
        let channels = flags & kAudioFormatFlagIsNonInterleaved == 0 ? Int(format.mChannelsPerFrame) : 1
        guard format.mBytesPerFrame == channels * sampleBytes else { return }
        rate = format.mSampleRate
        equalizer.prepare(rate: rate, channelCount: Int(format.mChannelsPerFrame))
        left = Filters(rate: rate)
        right = left
        sum = .zero
        count = 0
        windowLength = Int(rate / 50)
    }

    private func process(_ buffers: UnsafeMutableAudioBufferListPointer, frames: Int, start: Double, discontinuity: Bool) {
        guard rate > 0, frames > 0 else { return }
        equalizer.process(buffers, frames: frames, bytes: sampleBytes, discontinuity: discontinuity)
        measure(buffers, frames: frames, start: start)
    }

    private func measure(_ buffers: UnsafeMutableAudioBufferListPointer, frames: Int, start: Double) {
        guard rate > 0, frames > 0, !buffers.isEmpty,
              let l = buffers[0].mData else { return }
        let stride = Int(buffers[0].mNumberChannels)
        let bytes = sampleBytes
        guard stride > 0, frames * stride <= Int(buffers[0].mDataByteSize) / bytes else { return }
        var r: UnsafeMutableRawPointer?
        if stride > 1 { r = l.advanced(by: bytes) }
        else if buffers.count > 1, frames <= Int(buffers[1].mDataByteSize) / bytes {
            r = buffers[1].mData
        }
        func sample(_ data: UnsafeMutableRawPointer, _ offset: Int) -> Float {
            if bytes == 4 { return data.load(fromByteOffset: offset, as: Float.self) }
            return Float(data.load(fromByteOffset: offset, as: Int16.self)) / 32768
        }
        for i in 0..<frames {
            let offset = i * stride * bytes
            sum += left.power(sample(l, offset))
            if let r { sum += right.power(sample(r, offset)) }
            count += 1
            if count == windowLength {
                let window = Window(time: start + Double(i - count / 2) / rate,
                                    power: sum / Float(count * (r == nil ? 1 : 2)))
                let slot = next
                // Никогда не ждём отрисовку в аудиопотоке.
                _ = windows.withLockIfAvailable { $0[slot] = window }
                next = (slot + 1) % 256
                sum = .zero
                count = 0
            }
        }
    }

    func levels(at time: Double) -> Bands {
        // Средняя мощность за 50 мс, чтобы один пик не заполнял всю полосу.
        var power = windows.withLock { history in
            var total = Bands.zero
            var samples: Float = 0
            for window in history where window.time >= time - 0.04 && window.time <= time + 0.01 {
                total += window.power
                samples += 1
            }
            return total / max(1, samples)
        }
        // Компенсация до +3 дБ. Плавная шкала с серединой около −14 дБFS.
        let gain = Bands(1, 1.12, 1.26, 1.41)
        for i in 0..<4 {
            let rms = sqrt(power[i]) * gain[i]
            power[i] = rms.isFinite ? rms / (rms + 0.20) : 0
        }
        return power
    }

    func install(on item: AVPlayerItem, track: AVAssetTrack) -> Bool {
        var callbacks = MTAudioProcessingTapCallbacks(
            version: kMTAudioProcessingTapCallbacksVersion_0,
            clientInfo: Unmanaged.passUnretained(self).toOpaque(),
            init: { _, info, storage in
                guard let info else { return }
                storage.pointee = Unmanaged<TrackMeter>.fromOpaque(info).retain().toOpaque()
            },
            finalize: { tap in
                Unmanaged<TrackMeter>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).release()
            },
            prepare: { tap, _, format in
                let meter = Unmanaged<TrackMeter>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).takeUnretainedValue()
                meter.prepare(format.pointee)
            },
            unprepare: nil,
            process: { tap, frames, _, buffers, written, flags in
                var range = CMTimeRange.invalid
                let status = MTAudioProcessingTapGetSourceAudio(tap, frames, buffers, flags, &range, written)
                guard status == noErr else { written.pointee = 0; return }
                let meter = Unmanaged<TrackMeter>.fromOpaque(MTAudioProcessingTapGetStorage(tap)).takeUnretainedValue()
                meter.process(UnsafeMutableAudioBufferListPointer(buffers), frames: written.pointee, start: range.start.seconds,
                              discontinuity: flags.pointee & kMTAudioProcessingTapFlag_StartOfStream != 0)
            })
        let input = AVMutableAudioMixInputParameters(track: track)
        #if compiler(>=6.2)
        var tap: MTAudioProcessingTap?
        guard MTAudioProcessingTapCreate(nil, &callbacks, kMTAudioProcessingTapCreationFlag_PreEffects, &tap) == noErr,
              let tap else { return false }
        input.audioTapProcessor = tap
        #else
        var tap: Unmanaged<MTAudioProcessingTap>?
        guard MTAudioProcessingTapCreate(nil, &callbacks, kMTAudioProcessingTapCreationFlag_PreEffects, &tap) == noErr,
              let tap else { return false }
        input.audioTapProcessor = tap.takeRetainedValue()
        #endif
        let mix = AVMutableAudioMix()
        mix.inputParameters = [input]
        item.audioMix = mix
        return true
    }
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
    private var preferredLibraryHeight = CGFloat(UserDefaults.standard.object(forKey: "libraryHeight") as? Double ?? 262)
    private var libraryLimit: CGFloat = 620
    @Published private(set) var libraryHeight: CGFloat = 262
    @Published private(set) var activeList: TrackList?
    @Published private(set) var listIndex = 0
    @Published private(set) var startingList: TrackList?
    // Режим общий, а порядок индексов принадлежит только текущему списку.
    @Published private(set) var shuffleEnabled = UserDefaults.standard.bool(forKey: "shuffleEnabled") {
        didSet { UserDefaults.standard.set(shuffleEnabled, forKey: "shuffleEnabled") }
    }
    @Published private(set) var shuffledOrder: [Int]?
    @Published var autoplaySimilar = UserDefaults.standard.object(forKey: "autoplaySimilar") as? Bool ?? true {
        didSet { UserDefaults.standard.set(autoplaySimilar, forKey: "autoplaySimilar") }
    }
    private var shuffleUpdates: AnyCancellable?
    private var shuffleThrough = 0
    @Published var station: String = DEFAULT_STATION
    @Published var seedTitle: String?
    @Published var volume: Float = UserDefaults.standard.object(forKey: "volume") as? Float ?? 0.8
    fileprivate let equalizer = EqualizerModel()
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
    private var meter: TrackMeter?
    var meterLevels: SIMD4<Float> { meter?.levels(at: player.currentTime().seconds) ?? .zero }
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
        libraryHeight = min(libraryLimit, max(180, preferredLibraryHeight))
        player.volume = volume
        setupRemoteCommands()
        timer = Timer.scheduledTimer(withTimeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.tick() }
        }
        timer?.tolerance = 0.2
    }

    // Уменьшение на невысоком экране не меняет сохранённую высоту.
    func fitLibrary(remaining: CGFloat) {
        libraryLimit = max(120, min(620, floor(libraryHeight + remaining)))
        let height = min(libraryLimit, max(180, preferredLibraryHeight))
        if height != libraryHeight { libraryHeight = height }
    }

    func resizeLibrary(to height: CGFloat) {
        let target = min(libraryLimit, max(180, height.rounded()))
        guard target != libraryHeight else { return }
        preferredLibraryHeight = target
        libraryHeight = target
    }

    func saveLibraryHeight() {
        UserDefaults.standard.set(Double(preferredLibraryHeight), forKey: "libraryHeight")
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
            if UserDefaults.standard.object(forKey: "shuffleEnabled") == nil, state.shuffledOrder != nil {
                shuffleEnabled = true
            }
            if shuffleEnabled {
                if let order = state.shuffledOrder, order.count == list.tracks.count,
                   Set(order) == Set(list.tracks.indices) {
                    installShuffle(order, for: list, through: state.shuffleThrough)
                } else {
                    shuffleFromCurrent(in: list)
                }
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

    // Быстрый запуск и открытие страницы используют один список с текущим треком.
    func collectionList(_ source: TrackList.Source, client c: YMClient) -> TrackList {
        if let list = startingList, list.client === c, !list.edited, list.matches(source) { return list }
        if let list = activeList, list.client === c, !list.edited, list.matches(source) { return list }
        return TrackList(client: c, source: source)
    }

    func playCollection(_ source: TrackList.Source) {
        guard let c = client else { return }
        startList(collectionList(source, client: c))
    }

    func openMusicPin(_ pin: MusicPin) {
        guard let c = client else { return }
        switch pin.source {
        case .artist(let artist): openArtist(artist)
        case .album(let album): openAlbum(album)
        case .playlist: destinations.append(.playlist(collectionList(pin.source, client: c)))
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
        let list = collectionList(.artist(artist), client: c)
        destinations.append(.artist(artist, list))
    }

    func openAlbum(_ album: YMAlbum) {
        guard let c = client else { return }
        destinations.append(.album(collectionList(.album(album), client: c)))
    }

    func addTrack(_ track: Track, to playlist: YMPlaylist) {
        guard let c = client, !addingTrack else { return }
        addingTrack = true
        Task {
            do {
                let added = try await c.add(track, to: playlist)
                guard client === c else { return }
                statusLine = added ? "Добавлено в «\(playlist.name)»" : "Трек уже в «\(playlist.name)»"
                if added {
                    activeList?.playlistDidChange(playlist)
                    startingList?.playlistDidChange(playlist)
                    playlistRevision += 1
                }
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

    func startList(_ list: TrackList) {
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
            let first = shuffleEnabled ? (list.tracks.indices.randomElement() ?? 0) : 0
            playList(list, from: first, restartOrder: true)
        }
    }

    private func clearShuffle() {
        shuffleUpdates = nil
        shuffledOrder = nil
        shuffleThrough = 0
    }

    func toggleShuffle() {
        shuffleEnabled.toggle()
        if shuffleEnabled, let list = activeList {
            shuffleFromCurrent(in: list)
            if list.more { Task { await list.loadMore() } }
        } else {
            // В перемешанной очереди «Играть следующим» меняет порядок индексов.
            // При возврате к обычному порядку оставляем эти песни сразу за текущей.
            if let list = activeList, let order = shuffledOrder, let position = order.firstIndex(of: listIndex) {
                let pending = order.dropFirst(position + 1).prefix { list.tracks[$0].requestedNext == true }
                if !pending.isEmpty {
                    var copy = list
                    var sequential: [Int]?
                    for index in pending.reversed() {
                        copy = copy.insertingNext(list.tracks[index], after: listIndex, order: &sequential)
                    }
                    activeList = copy
                }
            }
            clearShuffle()
        }
        savePlayback()
    }

    private func shuffleFromCurrent(in list: TrackList) {
        // Сохраняем текущую песню и всё, что явно поставили следующим.
        let front = searchQueue(list)
        let remaining = list.tracks.indices.filter { !front.contains($0) }.shuffled()
        installShuffle(Array(front) + remaining, for: list, through: front.count - 1)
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

    func playList(_ list: TrackList, from index: Int, restartOrder: Bool = false) {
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
        if shuffleEnabled && (restartOrder || shuffledOrder == nil) {
            shuffleFromCurrent(in: list)
        }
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
        // В волне выбираем из полученных рекомендаций. Ручная очередь и возврат назад имеют приоритет.
        let random = shuffleEnabled && !queue[0].queuedInRadio && queue[0].requestedNext != true
        var next = queue.remove(at: random ? Int.random(in: queue.indices) : 0)
        next.requestedNext = nil
        play(track: next)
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
        meter = nil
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
                let audio = try? await item.asset.loadTracks(withMediaType: .audio).first
                guard itemID == ticket else { return }
                if let audio {
                    let analyzer = TrackMeter(equalizerSettings: equalizer.audioSettings)
                    if analyzer.install(on: item, track: audio) { meter = analyzer }
                }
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
            if let list = activeList { startList(list) } else { startWave() }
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
            if var forward = current {
                forward.requestedNext = true
                queue.insert(forward, at: 0)
            }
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
        let level = min(1, max(0, v))
        guard level != volume else { return }
        if level == 0 { UserDefaults.standard.set(volume, forKey: "unmutedVolume") }
        volume = level
        player.volume = level
        UserDefaults.standard.set(level, forKey: "volume")
    }

    func toggleMute() {
        let previous = UserDefaults.standard.float(forKey: "unmutedVolume")
        setVolume(volume > 0 ? 0 : (previous > 0 ? previous : 0.8))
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
    var showsTime = false
    var onEditingChanged: (Bool) -> Void = { _ in }
    @State private var hoverX: CGFloat?
    @GestureState private var dragX: CGFloat?
    private var hovering: Bool { hoverX != nil || dragX != nil }

    var body: some View {
        GeometryReader { geo in
            let width = max(geo.size.width, 1)
            let frac = total > 0 ? Swift.min(Swift.max(value / total, 0), 1) : 0
            ZStack(alignment: .leading) {
                Capsule().fill(tint.opacity(0.22))
                Capsule().fill(tint.opacity(0.92)).frame(width: geo.size.width * CGFloat(frac))
            }
            .frame(height: hovering ? 6 : 4)
            .frame(maxHeight: .infinity, alignment: .center)
            .contentShape(Rectangle())
            .overlay {
                if showsTime, let pointer = dragX ?? hoverX {
                    let x = min(width, max(0, pointer))
                    Circle().fill(.white).frame(width: 8, height: 8)
                        .position(x: x, y: geo.size.height / 2)
                        .allowsHitTesting(false)
                    Text(fmtTime(Double(x / width) * total))
                        .font(.system(size: 10, weight: .medium).monospacedDigit())
                        .foregroundColor(.white)
                        .padding(.horizontal, 7).padding(.vertical, 3)
                        .background(.black.opacity(0.85), in: Capsule())
                        .fixedSize()
                        .position(x: x, y: -8)
                        .allowsHitTesting(false)
                }
            }
            .onContinuousHover { phase in
                switch phase {
                case .active(let point): hoverX = point.x
                case .ended: hoverX = nil
                }
            }
            .gesture(
                DragGesture(minimumDistance: 0)
                    .updating($dragX) { g, position, _ in position = g.location.x }
                    .onChanged { g in
                        onEditingChanged(true)
                        value = Swift.max(0, Swift.min(total, Double(g.location.x / width) * total))
                    }
                    .onEnded { _ in onEditingChanged(false) }
            )
        }
        .frame(height: 16)
        .animation(.easeOut(duration: 0.15), value: hovering)
    }
}

/// Иконка-кнопка с мягким ховер-скейлом.
struct HoverIcon: View {
    let symbol: String
    var size: CGFloat = 14
    var color: Color = .white
    var idleOpacity: Double = 0.8
    var disabled = false
    var help: String = ""
    let action: () -> Void
    @State private var hovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: size, weight: .semibold))
                .foregroundColor(color.opacity(disabled ? 0.25 : (hovering ? 1.0 : idleOpacity)))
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

private struct CollectionPlayButton: View {
    @ObservedObject var model: PlayerModel
    let source: TrackList.Source
    let title: String

    var body: some View {
        if model.startingList?.matches(source) == true {
            ProgressView().controlSize(.small).frame(width: 24, height: 24)
        } else {
            let label = "Слушать «\(title)»"
            HoverIcon(symbol: "play.fill", size: 12, help: label) { model.playCollection(source) }
                .accessibilityLabel(label)
        }
    }
}

private struct PlaylistLibraryRow: View {
    @ObservedObject var model: PlayerModel
    let source: TrackList.Source
    let title: String
    let imageURL: URL?
    var pinKind: String? = nil
    let open: () -> Void

    private var icon: String {
        switch pinKind {
        case "artist": return "person.fill"
        case "album": return "opticaldisc"
        default: return "music.note.list"
        }
    }

    var body: some View {
        HStack(spacing: 3) {
            Button(action: open) {
                HStack(spacing: 9) {
                    AsyncImage(url: imageURL) { image in
                        image.resizable().scaledToFill()
                    } placeholder: {
                        Color.white.opacity(0.08).overlay(Image(systemName: icon).foregroundStyle(waveGradient))
                    }
                    .frame(width: 32, height: 32).clipShape(RoundedRectangle(cornerRadius: 6))
                    VStack(alignment: .leading, spacing: 2) {
                        Text(title).lineLimit(1)
                        if let pinKind {
                            Text(pinKind == "artist" ? "Исполнитель" : (pinKind == "album" ? "Альбом" : "Плейлист"))
                                .font(.system(size: 10)).foregroundColor(.secondary)
                        }
                    }
                    Spacer(minLength: 4)
                    if case .playlist(let playlist) = source, let count = playlist.trackCount {
                        Text(String(count)).foregroundColor(.secondary).monospacedDigit()
                    }
                }
                .font(.system(size: 12, weight: .medium))
            }
            .buttonStyle(LibraryRowStyle())
            .help("Открыть «\(title)»")
            if pinKind != nil {
                MusicPinButton(model: model, source: source)
            } else if case .playlist(let playlist) = source {
                FavoriteButton(model: model, item: .playlist(playlist))
            }
            CollectionPlayButton(model: model, source: source, title: title)
        }
    }
}

struct LibraryResizeGrip: NSViewRepresentable {
    let model: PlayerModel

    final class Handle: NSView {
        weak var model: PlayerModel?
        private var startY: CGFloat = 0
        private var startHeight: CGFloat = 0

        override var mouseDownCanMoveWindow: Bool { false }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
        override func resetCursorRects() { addCursorRect(bounds, cursor: .resizeUpDown) }

        override func draw(_ dirtyRect: NSRect) {
            NSColor.white.withAlphaComponent(0.32).setFill()
            let rect = NSRect(x: bounds.midX - 17, y: bounds.midY - 1.5, width: 34, height: 3)
            NSBezierPath(roundedRect: rect, xRadius: 1.5, yRadius: 1.5).fill()
        }

        override func mouseDown(with event: NSEvent) {
            startY = NSEvent.mouseLocation.y
            startHeight = model?.libraryHeight ?? 262
        }

        override func mouseDragged(with event: NSEvent) {
            model?.resizeLibrary(to: startHeight + startY - NSEvent.mouseLocation.y)
        }

        override func mouseUp(with event: NSEvent) { model?.saveLibraryHeight() }
    }

    func makeNSView(context: Context) -> Handle {
        let view = Handle(frame: .zero)
        view.toolTip = "Потяните, чтобы изменить высоту списка"
        return view
    }

    func updateNSView(_ view: Handle, context: Context) { view.model = model }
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
    @State private var waveHovered = false
    @State private var playlists: [YMPlaylist]?
    @State private var playlistError: String?
    @State private var selected: TrackList?
    @State private var artistTracks: TrackList?
    @State private var query = ""
    @State private var results: TrackList?
    @FocusState private var searching: Bool

    private var myWaveButton: some View {
        let personal = model.current != nil && model.activeList == nil && !model.isTrackStation
        let resume = personal && !model.isPlaying
        let label = resume ? "Продолжить Мою волну" : (personal ? "Перезапустить Мою волну" : "Запустить Мою волну")
        return Button {
            if resume, case .paused = model.phase { model.togglePlay() }
            else { model.resetToMyWave() }
        } label: {
            VStack(spacing: 3) {
                Image(systemName: "waveform")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(waveGradient)
                    .frame(height: 13)
                Text("Моя волна").font(.system(size: 10, weight: .regular)).lineLimit(1)
                    .foregroundColor(.white.opacity(personal || waveHovered ? 1 : 0.78))
            }
            .padding(.horizontal, 8)
            .frame(height: 38)
            .background(.white.opacity(waveHovered ? 0.1 : 0), in: RoundedRectangle(cornerRadius: 9))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { waveHovered = $0 }
        .help(label)
        .accessibilityLabel(label)
    }

    var body: some View {
        VStack(spacing: 0) {
            Divider().opacity(0.18)
            HStack(spacing: 0) {
                myWaveButton
                ForEach(Tab.allCases, id: \.self) { item in
                    let active = tab == item && model.destinations.isEmpty
                    Spacer(minLength: 0)
                    Button {
                        model.destinations.removeAll()
                        if item == .playlists { selected = nil }
                        section = active ? "" : item.rawValue
                    } label: {
                        VStack(spacing: 3) {
                            Image(systemName: item.symbol).frame(height: 13)
                                .opacity(active || hovered == item ? 1 : 0.8)
                            Text(item.rawValue).font(.system(size: 10, weight: .regular))
                                .lineLimit(1).minimumScaleFactor(0.88)
                        }
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundColor(active ? Color(red: 1, green: 0.69, blue: 0.84) : .white.opacity(hovered == item ? 1 : 0.76))
                        .padding(.horizontal, 8)
                        .frame(height: 38)
                        .background {
                            if active { RoundedRectangle(cornerRadius: 9).fill(waveGradient).opacity(0.2) }
                            else if hovered == item { RoundedRectangle(cornerRadius: 9).fill(.white.opacity(0.1)) }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .onHover { hovered = $0 ? item : nil }
                    .help(active ? "Свернуть" : item.rawValue)
                }
            }
            .padding(8)
            if let destination = model.destinations.last {
                quickPage(destination)
                    .frame(height: model.libraryHeight, alignment: .top)
                    .padding(.horizontal, 10)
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
                .frame(height: model.libraryHeight, alignment: .top)
                .padding(.horizontal, 10)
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
                            playlistRows
                                .onAppear { model.loadFavorites(.playlist, refresh: true) }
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
                .frame(height: model.libraryHeight, alignment: .top)
                .padding(.horizontal, 10)
            }
            if !model.destinations.isEmpty || tab != nil || (section == "queue" && model.activeList != nil) {
                LibraryResizeGrip(model: model).frame(maxWidth: .infinity).frame(height: 14)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
        .onChange(of: model.libraryHeight) { _ in
            DispatchQueue.main.async { model.onTick?() }
        }
        .onChange(of: section) { _ in
            artistTracks = nil
            DispatchQueue.main.async { model.onTick?() }
        }
        .onChange(of: model.destinations.count) { _ in
            DispatchQueue.main.async { model.onTick?() }
        }
        .onChange(of: selected?.id) { _ in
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
        artistTracks = model.collectionList(.artist(artist), client: favorites.client)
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
        ScrollView {
            VStack(spacing: 2) {
                ForEach(model.musicPins ?? []) { pin in
                    PlaylistLibraryRow(model: model, source: pin.source, title: pin.title,
                                       imageURL: pin.imageURL, pinKind: pin.kind) {
                        model.openMusicPin(pin)
                    }
                    .contextMenu {
                        Button("Слушать «\(pin.title)»") { model.playCollection(pin.source) }
                        Button("Открепить") { model.setMusicPin(pin, on: false) }
                            .disabled(model.changingPin != nil || model.loadingPins)
                        Divider()
                        Button("Обновить закрепления") { model.refreshMusicPins() }
                            .disabled(model.changingPin != nil || model.loadingPins)
                    }
                }
                if model.pinsFailed {
                    Button("Не удалось загрузить закрепления. Повторить") { model.refreshMusicPins() }
                        .font(.caption).disabled(model.changingPin != nil || model.loadingPins)
                }
                heading("Мои плейлисты").padding(.top, model.musicPins?.isEmpty == false ? 6 : 0)
                if let own = playlists {
                    let items = combinedPlaylists(own)
                    if model.savedPlaylists == nil {
                        FavoritesLoader(model: model, kind: .playlist)
                    }
                    if items.isEmpty && model.savedPlaylists != nil {
                        message("Плейлистов пока нет")
                    }
                    LazyVStack(spacing: 2) {
                        ForEach(items) { playlist in
                            PlaylistLibraryRow(model: model, source: .playlist(playlist), title: playlist.name,
                                               imageURL: playlist.coverURL) {
                                selected = model.collectionList(.playlist(playlist), client: favorites.client)
                            }
                        }
                    }
                } else if let playlistError {
                    message(playlistError)
                    Button("Повторить") { self.playlistError = nil }
                } else {
                    spinner.padding(8).task {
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

struct ShuffleButton: View {
    @ObservedObject var model: PlayerModel

    var body: some View {
        let on = model.shuffleEnabled
        HoverIcon(
            symbol: "shuffle", size: 15,
            color: on ? Color(red: 1, green: 0.4, blue: 0.67) : .white,
            idleOpacity: on ? 1 : 0.5,
            help: on ? "Выключить перемешивание" : "Включить перемешивание"
        ) { model.toggleShuffle() }
        .accessibilityLabel("Перемешивание")
        .accessibilityValue(on ? "Включено" : "Выключено")
    }
}

struct ListActions: View {
    @ObservedObject var model: PlayerModel
    let list: TrackList

    var body: some View {
        if model.startingList === list {
            ProgressView().controlSize(.small).frame(width: 24, height: 24)
        } else {
            HoverIcon(symbol: "play.fill", size: 12, help: model.shuffleEnabled ? "Слушать вперемешку" : "Слушать с начала") {
                model.startList(list)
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
                ListActions(model: model, list: opened ?? allSongs)
            }
            if let opened {
                TrackRows(model: model, list: opened).id(opened.id)
            } else {
                HStack(spacing: 7) {
                    Text("Альбомы").font(.system(size: 12, weight: .semibold))
                    Text("Сначала новые").font(.system(size: 10)).foregroundColor(.secondary)
                    Spacer()
                    Button("Все треки") { opened = allSongs }
                        .buttonStyle(.plain)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(.white.opacity(0.8))
                        .help("Открыть все треки исполнителя")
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
                        Button { opened = model.collectionList(.album(album), client: allSongs.client) } label: {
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
                        CollectionPlayButton(model: model, source: .album(album), title: album.name)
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
                                .frame(width: 192)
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
            .help("Открыть исполнителя «\(artist.name)»")
            FavoriteButton(model: model, item: .artist(artist))
            CollectionPlayButton(model: model, source: .artist(artist), title: artist.name)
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
    @ObservedObject var model: PlayerModel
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
                            HStack(spacing: 2) {
                                row(album)
                                CollectionPlayButton(model: model, source: .album(album), title: album.name)
                            }
                            .frame(width: 192)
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
                                .frame(width: 192)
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
                let list = model.collectionList(.playlist(playlist), client: client)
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
            CollectionPlayButton(model: model, source: .playlist(playlist), title: playlist.name)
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
                            AlbumPicker(model: model, client: list.client, query: query, select: model.openAlbum)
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
            else { model.playList(list, from: index, restartOrder: !showingQueue) }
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

private struct EqualizerSlider: NSViewRepresentable {
    let frequency: Int
    let gain: Int
    let onChange: (Int) -> Void

    final class Control: NSSlider {
        var onChange: ((Int) -> Void)?
        private var wheelRemainder: CGFloat = 0

        @objc func applyValue() {
            let gain = Int(doubleValue.rounded())
            doubleValue = Double(gain)
            onChange?(gain)
        }

        override func scrollWheel(with event: NSEvent) {
            let dy = event.scrollingDeltaY
            guard event.momentumPhase.isEmpty, abs(dy) > abs(event.scrollingDeltaX) else { return }
            let direction = event.isDirectionInvertedFromDevice ? -dy : dy
            if event.phase.contains(.began) { wheelRemainder = 0 }
            let step: Double
            if event.hasPreciseScrollingDeltas {
                wheelRemainder += direction / 12
                let whole = wheelRemainder.rounded(.towardZero)
                wheelRemainder -= whole
                step = Double(whole)
            } else {
                step = direction > 0 ? 1 : -1
            }
            guard step != 0 else { return }
            doubleValue = min(maxValue, max(minValue, doubleValue + step))
            applyValue()
        }
    }

    func makeNSView(context: Context) -> Control {
        let control = Control(frame: NSRect(x: 0, y: 0, width: 26, height: 66))
        control.controlSize = .small
        control.minValue = Double(EqualizerBand.range.lowerBound)
        control.maxValue = Double(EqualizerBand.range.upperBound)
        control.isContinuous = true
        control.altIncrementValue = 1
        control.trackFillColor = NSColor.systemPink
        control.appearance = NSAppearance(named: .darkAqua)
        control.target = control
        control.action = #selector(Control.applyValue)
        control.setAccessibilityLabel("\(frequency) Гц")
        return control
    }

    func updateNSView(_ control: Control, context: Context) {
        control.doubleValue = Double(gain)
        control.toolTip = "\(frequency) Гц · \(gain) дБ"
        control.onChange = onChange
    }
}

private struct EqualizerView: View {
    @ObservedObject var model: EqualizerModel
    @State private var namingPreset = false
    @State private var presetName = ""
    @FocusState private var editingName: Bool

    private var name: String { presetName.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var existingName: Bool {
        model.savedPresets.contains { $0.name.caseInsensitiveCompare(name) == .orderedSame }
    }

    var body: some View {
        VStack(spacing: 9) {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Эквалайзер").font(.system(size: 12, weight: .semibold))
                    Text(model.outputName)
                        .font(.system(size: 10)).foregroundColor(.secondary)
                        .lineLimit(1).help(model.outputName)
                }
                Spacer()
                Menu("Пресеты") {
                    ForEach(EqualizerModel.presets, id: \.name) { preset in
                        Button(preset.name) { model.choose(preset) }
                    }
                    if !model.savedPresets.isEmpty {
                        Divider()
                        ForEach(model.savedPresets, id: \.name) { preset in
                            Button(preset.name) { model.choose(preset) }
                        }
                    }
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                Toggle("Эквалайзер", isOn: Binding(get: { model.profile.enabled }, set: model.setEnabled))
                    .labelsHidden().toggleStyle(.switch).controlSize(.mini).tint(.pink)
            }

            HStack(spacing: 4) {
                ForEach(EqualizerBand.frequencies.indices, id: \.self) { i in
                    let gain = model.profile.gains[i]
                    VStack(spacing: 3) {
                        Text(gain > 0 ? "+\(gain)" : "\(gain)")
                            .font(.system(size: 10, weight: .medium)).monospacedDigit()
                            .foregroundColor(gain == 0 ? .secondary : .pink)
                            .accessibilityHidden(true)
                        EqualizerSlider(frequency: EqualizerBand.frequencies[i], gain: gain) { model.setGain($0, for: i) }
                            .frame(width: 26, height: 66)
                        Text(EqualizerBand.labels[i])
                            .font(.system(size: 9, weight: .medium))
                            .foregroundColor(.secondary)
                            .accessibilityHidden(true)
                    }
                    .frame(maxWidth: .infinity)
                }
            }

            HStack(spacing: 8) {
                if namingPreset {
                    TextField("Название пресета", text: $presetName)
                        .focused($editingName)
                        .onSubmit(savePreset)
                    Button("Отмена") { namingPreset = false }
                    Button(existingName ? "Обновить" : "Сохранить", action: savePreset)
                        .disabled(name.isEmpty)
                } else {
                    Toggle("Ограничивать пики", isOn: $model.limitsPeaks)
                        .toggleStyle(.checkbox)
                        .font(.system(size: 11))
                        .help("Смягчать пики эквалайзера возле предельного уровня")
                    Spacer(minLength: 4)
                    Button("Сбросить") { model.reset() }
                        .disabled(model.profile.gains == EqualizerBand.flat)
                    Button("Сохранить…") {
                        presetName = ""
                        namingPreset = true
                    }
                }
            }
            .controlSize(.small)
            .onChange(of: namingPreset) { editing in
                if editing { editingName = true }
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 9)
        .background(.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 10))
        .padding(.horizontal, 12).padding(.bottom, 8)
    }

    private func savePreset() {
        guard !name.isEmpty else { return }
        model.savePreset(named: name)
        namingPreset = false
    }
}

struct PlayerView: View {
    static let panelWidth: CGFloat = 368
    @ObservedObject var model: PlayerModel
    @ObservedObject private var equalizer: EqualizerModel
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var playHovering = false
    @State private var coverHovering = false
    @State private var albumHovering = false
    @State private var volumeHovering = false
    @State private var editingVolume = false
    @State private var showsEqualizer = false
    @State private var backdrop: NSImage?
    @AppStorage("librarySection") private var section = ""
    @AppStorage("playlistExpanded") private var playlistExpanded = false

    init(model: PlayerModel) {
        self.model = model
        equalizer = model.equalizer
    }

    var body: some View {
        Group {
            if model.hasToken {
                VStack(spacing: 0) {
                    if let track = model.current { playerBody(track) } else { idleBody }
                    if showsEqualizer { EqualizerView(model: equalizer) }
                    if let favorites = model.favorites {
                        LibraryView(model: model, favorites: favorites, section: $section)
                            .id(ObjectIdentifier(favorites.client))
                            .onAppear { model.refreshMusicPins() }
                    }
                }
            } else {
                TokenView(model: model)
            }
        }
        .frame(width: Self.panelWidth)
        .background(backgroundLayer)
        .overlay(alignment: .topTrailing) {
            if model.hasToken { audioControls.padding(6) }
        }
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .environment(\.colorScheme, .dark)
        .onChange(of: showsEqualizer) { _ in
            DispatchQueue.main.async { model.onTick?() }
        }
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
            if let img = backdrop {
                Image(nsImage: img)
                    .resizable()
                    .scaledToFill()
                    .blur(radius: 50)
                    .saturation(1.35)
                    .opacity(0.56)
                    .id(ObjectIdentifier(img))
                    .transition(.opacity)
                LinearGradient(colors: [.black.opacity(0.32), .black.opacity(0.48)],
                               startPoint: .top, endPoint: .bottom)
            }
        }
        .clipped()
        .task(id: model.artwork.map { ObjectIdentifier($0) }) {
            // Сохраняем предыдущий фон, пока загружается обложка следующей песни.
            if model.artwork == nil && backdrop != nil && model.hasToken {
                try? await Task.sleep(nanoseconds: 650_000_000)
            }
            guard !Task.isCancelled else { return }
            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.45)) { backdrop = model.artwork }
        }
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
        .overlay(alignment: .topLeading) { ShuffleButton(model: model).padding(6) }
    }

    // MARK: играем

    private func playerBody(_ track: Track) -> some View {
        VStack(spacing: 10) {
            HStack(spacing: 16) {
                ZStack(alignment: .topTrailing) {
                    if let album = track.linkedAlbum {
                        Button { model.openAlbum(album) } label: { cover }
                            .buttonStyle(.plain)
                            .help("Открыть альбом «\(album.name)»")
                    } else { cover }
                    HoverIcon(
                        symbol: "arrow.up.right", size: 11,
                        help: "Открыть трек на music.yandex.ru (плеер встанет на паузу)"
                    ) { model.openInBrowser() }
                    .background(.black.opacity(0.65), in: Circle())
                    .padding(4)
                    .opacity(coverHovering ? 1 : 0)
                    .allowsHitTesting(coverHovering)
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: coverHovering)
                }
                .contentShape(Rectangle())
                .onHover { coverHovering = $0 }
                .overlay(alignment: .bottomTrailing) {
                    if let list = model.activeList {
                        queueButton(list)
                            .background(.black.opacity(0.65), in: Capsule())
                            .padding(4)
                    }
                }

                VStack(alignment: .leading, spacing: 5) {
                    ArtistLinks(model: model, track: track)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundColor(.white.opacity(0.84))
                        .padding(.trailing, 40)
                    if !track.album.isEmpty {
                        Button {
                            if let album = track.linkedAlbum { model.openAlbum(album) }
                        } label: {
                            Text(track.album)
                                .font(.system(size: 11))
                                .foregroundColor(.white.opacity(0.62))
                                .lineLimit(1)
                                .underline(albumHovering && track.albumId != nil)
                        }
                        .buttonStyle(.plain)
                        .disabled(track.albumId == nil)
                        .onHover { albumHovering = $0 }
                        .help(track.albumId == nil ? track.album : "Открыть альбом «\(track.album)»")
                    }
                    Text(track.title)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundColor(.white)
                        .lineLimit(2)
                        .help(track.title)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .frame(height: 84)
            }
            .contentShape(Rectangle())
            .contextMenu { TrackMenu(model: model, track: track) }

            Divider().opacity(0.18)
            controlsRow
            progressRow

            if !model.statusLine.isEmpty {
                Text(model.statusLine)
                    .font(.system(size: 9.5))
                    .foregroundColor(.white.opacity(0.5))
                    .lineLimit(2)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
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
                showsTime: true,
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
        let accent = Color(red: 1, green: 0.4, blue: 0.67)
        let stationName = model.seedTitle.map { "Волна по треку «\($0)»" } ?? "Волна по треку"
        return HStack(spacing: 0) {
            HoverIcon(
                symbol: model.currentDisliked ? "hand.thumbsdown.fill" : "hand.thumbsdown", size: 14,
                color: model.currentDisliked ? .orange : .white, idleOpacity: model.currentDisliked ? 1 : 0.6,
                help: "Дизлайк (трек скипнется и больше не появится)"
            ) { model.toggleDislike() }
            .frame(maxWidth: .infinity)

            ShuffleButton(model: model).frame(maxWidth: .infinity)
            HoverIcon(symbol: "backward.fill", size: 15, help: "Назад") { model.prev() }
                .frame(maxWidth: .infinity)
            playButton.frame(maxWidth: .infinity)
            HoverIcon(symbol: "forward.fill", size: 15, disabled: !model.hasToken, help: "Дальше") { model.next() }
                .frame(maxWidth: .infinity)

            HoverIcon(
                symbol: "dot.radiowaves.left.and.right", size: 14,
                color: model.isTrackStation ? accent : .white, idleOpacity: model.isTrackStation ? 1 : 0.6,
                help: model.isTrackStation ? "\(stationName)\nВернуться к Моей волне" : "Запустить волну по этому треку"
            ) {
                if model.isTrackStation { model.resetToMyWave() }
                else { model.startWaveFromCurrent() }
            }
            .frame(maxWidth: .infinity)

            HoverIcon(
                symbol: model.currentLiked ? "heart.fill" : "heart", size: 15,
                color: model.currentLiked ? accent : .white, idleOpacity: model.currentLiked ? 1 : 0.6,
                help: "Лайк"
            ) {
                withAnimation(.spring(response: 0.3, dampingFraction: 0.5)) { model.toggleLike() }
            }
            .frame(maxWidth: .infinity)
        }
    }

    private func queueButton(_ list: TrackList) -> some View {
        let expanded = section == "queue" && model.destinations.isEmpty
        let label = expanded ? "Скрыть очередь «\(list.title)»" : "Показать очередь «\(list.title)»"
        return Button {
            model.destinations.removeAll()
            section = expanded ? "" : "queue"
        } label: {
            HStack(spacing: 3) {
                Image(systemName: "list.bullet").font(.system(size: 11, weight: .semibold))
                Image(systemName: expanded ? "chevron.up" : "chevron.down")
                    .font(.system(size: 8, weight: .bold))
            }
            .foregroundColor(expanded ? Color(red: 1, green: 0.4, blue: 0.67) : .white.opacity(0.9))
            .frame(width: 32, height: 22)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(label)
        .accessibilityLabel(label)
    }

    private var audioControls: some View {
        let active = volumeHovering || editingVolume
        return HStack(spacing: 4) {
            if active {
                BarSlider(
                    value: Binding(
                        get: { Double(model.volume) },
                        set: { model.setVolume(Float($0)) }
                    ),
                    total: 1,
                    onEditingChanged: { editingVolume = $0 }
                )
                .frame(width: 76)
                .padding(.leading, 10)
                .transition(.opacity)
            }
            HoverIcon(symbol: "slider.vertical.3", size: 12,
                      color: equalizer.profile.enabled ? .pink : .white, idleOpacity: showsEqualizer ? 1 : 0.65,
                      help: showsEqualizer ? "Скрыть эквалайзер" : "Показать эквалайзер") {
                showsEqualizer.toggle()
            }
            .background(.white.opacity(showsEqualizer ? 0.12 : 0), in: RoundedRectangle(cornerRadius: 6))
            .accessibilityLabel(showsEqualizer ? "Скрыть эквалайзер" : "Показать эквалайзер")
            .accessibilityValue(equalizer.profile.enabled ? "Включён" : "Выключен")
            Button(action: model.toggleMute) {
                Image(systemName: volumeSymbol)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(.white.opacity(active ? 1 : 0.65))
                    .frame(width: 26, height: 26)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .onHover { if $0 { volumeHovering = true } }
            .help(model.volume == 0 ? "Включить звук" : "Выключить звук")
            .accessibilityLabel("Громкость плеера")
            .accessibilityValue("\(Int((model.volume * 100).rounded()))%")
            .accessibilityAdjustableAction { direction in
                switch direction {
                case .increment: model.setVolume(model.volume + 0.05)
                case .decrement: model.setVolume(model.volume - 0.05)
                @unknown default: break
                }
            }
        }
        .background(.black.opacity(active ? 0.85 : 0), in: Capsule())
        .contentShape(Rectangle())
        .onHover { if !$0 { volumeHovering = false } }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.15), value: active)
    }

    private var playButton: some View {
        Button(action: model.togglePlay) {
            ZStack {
                Circle()
                    .fill(.white)
                    .frame(width: 38, height: 38)
                    .shadow(color: .black.opacity(0.3), radius: 6, y: 2)
                if isLoading {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: model.isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 15, weight: .bold))
                        .foregroundColor(.black.opacity(0.85))
                }
            }
            .scaleEffect(playHovering ? 1.07 : 1.0)
        }
        .buttonStyle(.plain)
        .onHover { playHovering = $0 }
        .animation(.spring(response: 0.25, dampingFraction: 0.6), value: playHovering)
        .help(model.isPlaying ? "Пауза" : "Воспроизвести")
    }

    private var volumeSymbol: String {
        if model.volume == 0 { return "speaker.slash.fill" }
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

// MARK: - Окно плеера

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

private func meterImage(_ heights: SIMD4<Float>?) -> NSImage {
    let image = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { _ in
        NSColor.black.setFill()
        // На паузе оставляем ту же ширину, чтобы обложка и текст не сдвигались.
        guard let heights else {
            let play = NSBezierPath()
            play.move(to: NSPoint(x: 4.5, y: 3))
            play.line(to: NSPoint(x: 15, y: 9))
            play.line(to: NSPoint(x: 4.5, y: 15))
            play.close()
            play.fill()
            play.lineJoinStyle = .round
            NSColor.black.setStroke()
            play.stroke()
            return true
        }
        for i in 0..<4 {
            let height = CGFloat(heights[i])
            let rect = NSRect(x: 1 + 4.5 * CGFloat(i), y: (18 - height) / 2, width: 2.5, height: height)
            NSBezierPath(roundedRect: rect, xRadius: 1.25, yRadius: 1.25).fill()
        }
        return true
    }
    image.isTemplate = true
    return image
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    var statusItem: NSStatusItem!
    let model = PlayerModel()
    var anchored: AnchoredPanel?
    var clickMonitorGlobal: Any?
    var clickMonitorLocal: Any?
    private var trayInputMonitor: Any?
    var pendingRelease: GHRelease?   // найденное обновление (новее APP_VERSION)

    func applicationWillTerminate(_ note: Notification) {
        if let trayInputMonitor { NSEvent.removeMonitor(trayInputMonitor) }
        model.savePlayback()
    }

    func applicationDidFinishLaunching(_ note: Notification) {
        NSApp.setActivationPolicy(.accessory)

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        statusItem.button?.target = self
        statusItem.button?.action = #selector(statusClicked(_:))
        statusItem.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
        installTrayInputMonitor()

        model.onTick = { [weak self] in self?.refreshTitle() }
        model.bootstrap()
        refreshTitle()

        // проверка обновлений: через пару секунд после старта и дальше раз в 6 часов
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            self?.checkForUpdates(interactive: false)
        }
        Timer.scheduledTimer(withTimeInterval: 6 * 3600, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.checkForUpdates(interactive: false) }
        }
    }

    // MARK: title

    private var showTrayCover = UserDefaults.standard.object(forKey: "showTrayCover") as? Bool ?? true
    private var showTrayTitle = UserDefaults.standard.bool(forKey: "showTrayTitle")
    private lazy var playIcon = meterImage(nil)
    private lazy var stillMeter = meterImage(SIMD4(6, 12, 9, 5))
    private var levels = SIMD4<Float>.zero
    private var drawnHeights = SIMD4<Float>.zero
    private var meterTimer: Timer?
    private var coverSource: NSImage?
    private var displayedTitle: String?

    // Меняем только картинку кнопки. Таймер плеера и пересчёт высоты окна остаются независимыми.
    private func animateMeter(_ running: Bool) {
        guard running else {
            meterTimer?.invalidate()
            meterTimer = nil
            levels = .zero
            drawnHeights = .zero
            return
        }
        guard meterTimer == nil else { return }
        let timer = Timer(timeInterval: 1.0 / 24, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.meterTimer != nil else { return }
                self.drawMeter()
            }
        }
        timer.tolerance = 0.005
        meterTimer = timer
        RunLoop.main.add(timer, forMode: .common)
        drawMeter()
    }

    private func drawMeter() {
        let target = model.meterLevels
        var heights = SIMD4<Float>.zero
        for i in 0..<4 {
            let delta = target[i] - levels[i]
            levels[i] += delta * (delta > 0 ? 0.60 : 0.30)
            heights[i] = 2.5 + (25 * levels[i]).rounded() / 2
        }
        guard heights != drawnHeights else { return }
        drawnHeights = heights
        statusItem.button?.image = meterImage(heights)
    }

    private func trayCover(_ art: NSImage) -> NSImage {
        NSImage(size: NSSize(width: 18, height: 18), flipped: false) { rect in
            NSBezierPath(roundedRect: rect, xRadius: 4, yRadius: 4).addClip()
            let size = art.size
            let side = min(size.width, size.height)
            let crop = NSRect(x: (size.width - side) / 2, y: (size.height - side) / 2, width: side, height: side)
            art.draw(in: rect, from: crop, operation: .sourceOver, fraction: 1)
            return true
        }
    }

    // У индикатора своя шаблонная картинка. Цветная обложка и текст не меняются при смене кадра.
    private func updateTrayDetails(_ button: NSStatusBarButton) {
        let art = showTrayCover && model.current != nil ? model.artwork : nil
        var title = showTrayTitle ? (model.current?.title.trimmingCharacters(in: .whitespacesAndNewlines) ?? "") : ""
        if title.count > 30 { title = String(title.prefix(29)) + "…" }
        guard coverSource !== art || displayedTitle != title else { return }
        coverSource = art
        displayedTitle = title
        let font = NSFont.systemFont(ofSize: 12, weight: .medium)
        let details = NSMutableAttributedString(string: "")
        if let art {
            let attachment = NSTextAttachment()
            attachment.image = trayCover(art)
            attachment.bounds = NSRect(x: 0, y: ((font.capHeight - 18) / 2).rounded(), width: 18, height: 18)
            details.append(NSAttributedString(attachment: attachment))
        }
        if !title.isEmpty {
            details.append(NSAttributedString(string: art == nil ? title : "\u{2002}" + title,
                                              attributes: [.font: font, .foregroundColor: NSColor.labelColor]))
        }
        // Между обложкой и текстом 6 пт. Перед индикатором часть отступа уже даёт сама кнопка.
        if details.length > 0 {
            details.append(NSAttributedString(string: "\u{2004}", attributes: [.font: font]))
        }
        button.attributedTitle = details
        button.imagePosition = details.length == 0 ? .imageOnly : .imageRight
    }

    private func playerSize(_ content: NSView, availableHeight: CGFloat?) -> NSSize {
        var size = content.fittingSize
        if let availableHeight, availableHeight > 100, size.height > 10 {
            model.fitLibrary(remaining: availableHeight - size.height)
            size.height = min(size.height, availableHeight)
        }
        return size
    }

    func refreshTitle() {
        guard let btn = statusItem.button else { return }
        animateMeter(model.playbackAdvancing && !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion)
        switch model.phase {
        case .playing:
            if meterTimer == nil { btn.image = stillMeter }
        case .paused, .idle: btn.image = playIcon
        case .loading: btn.image = model.current == nil ? NSImage(systemSymbolName: "music.note", accessibilityDescription: nil) : playIcon
        case .needToken: btn.image = NSImage(systemSymbolName: "music.note", accessibilityDescription: nil)
        case .error: btn.image = NSImage(systemSymbolName: "exclamationmark.triangle", accessibilityDescription: nil)
        }
        updateTrayDetails(btn)
        btn.toolTip = model.current.map { "\($0.title) — \($0.artist)\n\($0.album)\n\(fmtTime(model.elapsed)) / \(fmtTime($0.durationSec))" }
            ?? (model.hasToken ? APP_NAME : "\(APP_NAME) — нужен токен (клик)")
        btn.setAccessibilityLabel(btn.toolTip)

        if let a = anchored, a.isVisible, let cv = a.contentView {
            let fit = playerSize(cv, availableHeight: a.screen.map { a.frame.maxY - $0.visibleFrame.minY - 8 })
            if fit.height > 10, abs(a.frame.height - fit.height) > 0.5 {
                let top = a.frame.maxY  // растём вниз, верх остаётся под иконкой
                a.setContentSize(fit)
                a.setFrameOrigin(NSPoint(x: a.frame.origin.x, y: top - fit.height))
            }
        }
    }

    // MARK: clicks

    private func installTrayInputMonitor() {
        trayInputMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.scrollWheel, .otherMouseDown, .otherMouseUp]
        ) { [weak self] event in
            guard let self, self.model.hasToken, self.statusItem.menu == nil,
                  let button = self.statusItem.button, let window = button.window,
                  window.convertToScreen(button.convert(button.bounds, to: nil)).contains(NSEvent.mouseLocation)
            else { return event }

            if event.type == .scrollWheel {
                // Игнорируем инерцию трекпада и горизонтальные жесты.
                let dy = event.scrollingDeltaY
                guard event.momentumPhase.isEmpty, abs(dy) > abs(event.scrollingDeltaX) else { return event }
                let delta = event.isDirectionInvertedFromDevice ? -dy : dy
                let step: CGFloat = event.hasPreciseScrollingDeltas
                    ? max(-0.05, min(0.05, delta / 300))
                    : (delta > 0 ? 0.05 : -0.05)
                self.model.setVolume(self.model.volume + Float(step))
                return nil
            }
            guard event.buttonNumber == 2 else { return event }
            if event.type == .otherMouseDown { self.model.togglePlay() }
            return nil
        }
    }

    @objc func statusClicked(_ sender: NSStatusBarButton) {
        if NSApp.currentEvent?.type == .rightMouseUp {
            showMenu()
            return
        }
        toggleAnchored()
    }

    func makeHostingView() -> NSView {
        NSHostingView(rootView: PlayerView(model: model))
    }

    // MARK: попап под иконкой (своя панель вместо NSPopover)

    func toggleAnchored() {
        if anchored != nil {
            closeAnchored()
            return
        }
        guard let btn = statusItem.button, let btnWindow = btn.window else { return }

        let hv = makeHostingView()
        let btnRect = btnWindow.convertToScreen(btn.convert(btn.bounds, to: nil))
        var size = playerSize(hv, availableHeight: btnWindow.screen.map { btnRect.minY - $0.visibleFrame.minY - 14 })
        if size.width < 10 { size = NSSize(width: PlayerView.panelWidth, height: 160) }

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
        let archive = rel.assets.first { $0.name == "\(APP_NAME).app.zip" }
            ?? rel.assets.first { $0.name.hasSuffix(".zip") }
        guard appPath.hasSuffix(".app"),
              let asset = archive,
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
        a.messageText = APP_NAME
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
        let cover = menu.addItem(withTitle: "Обложка в строке меню", action: #selector(menuToggleTrayCover), keyEquivalent: "")
        cover.target = self
        cover.state = showTrayCover ? .on : .off
        let title = menu.addItem(withTitle: "Название трека в строке меню", action: #selector(menuToggleTrayTitle), keyEquivalent: "")
        title.target = self
        title.state = showTrayTitle ? .on : .off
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
        let repository = menu.addItem(withTitle: "\(APP_NAME) v\(APP_VERSION) ↗",
                                      action: #selector(menuOpenRepository), keyEquivalent: "")
        repository.target = self
        repository.toolTip = "Открыть репозиторий YaMusicBar на GitHub"
        menu.addItem(withTitle: "Выйти", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")

        statusItem.menu = menu
        statusItem.button?.performClick(nil)
        DispatchQueue.main.async { [weak self] in self?.statusItem.menu = nil }
    }

    @objc func menuWave() { model.startWave(station: model.station, seed: model.seedTitle) }
    @objc func menuToggleAutoplay() { model.autoplaySimilar.toggle() }
    @objc func menuTrackStation() { model.startWaveFromCurrent() }
    @objc func menuOpenInBrowser() { model.openInBrowser() }
    @objc func menuOpenRepository() {
        if let url = URL(string: "https://github.com/\(REPO_SLUG)") { NSWorkspace.shared.open(url) }
    }
    @objc func menuOpenTrackPage(_ sender: NSMenuItem) {
        switch sender.representedObject {
        case let artist as YMArtist: model.openArtist(artist)
        case let album as YMAlbum: model.openAlbum(album)
        default: return
        }
        // Показываем плеер после закрытия системного меню.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            if self.anchored == nil { self.toggleAnchored() }
        }
    }
    @objc func menuResetStation() { model.resetToMyWave() }
    @objc func menuCheckUpdates() { checkForUpdates(interactive: true) }
    @objc func menuInstallUpdate() { if let rel = pendingRelease { offerUpdate(rel) } }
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
    @objc func menuToggleTrayCover() {
        showTrayCover.toggle()
        UserDefaults.standard.set(showTrayCover, forKey: "showTrayCover")
        refreshTitle()
    }
    @objc func menuToggleTrayTitle() {
        showTrayTitle.toggle()
        UserDefaults.standard.set(showTrayTitle, forKey: "showTrayTitle")
        refreshTitle()
    }
    @objc func menuResetToken() {
        model.resetToken()
        if anchored == nil { toggleAnchored() }
    }
}

// MARK: - main

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    withExtendedLifetime(delegate) { app.run() }
}
