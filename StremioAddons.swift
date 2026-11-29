import SwiftUI
import Foundation

// Stremio Add-on Protocol client. It consumes public /manifest.json,
// /catalog, /meta and /stream endpoints; media is always played by Stream Lounge.
struct StremioAddon: Codable, Identifiable, Hashable {
    var id: String
    var name: String
    var version: String
    var manifestURL: String
    var baseURL: String
    var catalogs: [StremioCatalog]
}
struct StremioCatalogExtra: Codable, Hashable {
    var name: String
    var isRequired: Bool
    var options: [String]
}
struct StremioCatalog: Codable, Identifiable, Hashable {
    var id: String
    var type: String
    var name: String
    var extra: [StremioCatalogExtra]? = nil
}
struct StremioMeta: Identifiable, Hashable {
    var id: String
    var type: String
    var name: String
    var poster: String?
    var description: String?
    var videos: [StremioVideo]
}
struct StremioVideo: Identifiable, Hashable {
    var id: String
    var title: String
    var released: String?
}
struct StremioStream: Identifiable, Hashable {
    var id: String
    var name: String
    var title: String
    var url: String
    var description: String?
    var userAgent: String?
    var referer: String?
}

enum StremioAddonError: LocalizedError {
    case invalidManifestURL, invalidManifest, unsupportedResource, noCatalogs, noStreams
    case noDirectStreams(Int, [String])
    var errorDescription: String? {
        switch self {
        case .invalidManifestURL: return "Enter a valid HTTP or HTTPS Stremio add-on manifest URL."
        case .invalidManifest: return "The server did not return a valid Stremio add-on manifest."
        case .unsupportedResource: return "This add-on does not expose the required Stremio catalogue or stream resources."
        case .noCatalogs: return "The add-on manifest contains no browseable catalogues."
        case .noStreams: return "The add-on returned no streams for this title."
        case let .noDirectStreams(count, kinds):
            let detail = kinds.isEmpty ? "torrent, external-player or unsupported stream entries" : kinds.joined(separator: ", ")
            return "The add-on returned \(count) stream entr\(count == 1 ? "y" : "ies"), but none contained a direct HTTP(S) media URL. Returned entries appear to be \(detail). Stream Lounge can play direct HTTP(S) URLs; torrent and external-player entries are not supported."
        }
    }
}

enum StremioAddonClient {
    static func discover(_ raw: String) async throws -> StremioAddon {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard var url = httpURL(text) else { throw StremioAddonError.invalidManifestURL }
        if !url.lastPathComponent.lowercased().hasSuffix("manifest.json") {
            url.appendPathComponent("manifest.json")
        }
        let json = try await object(url)
        guard let id = json["id"] as? String, !id.isEmpty,
              let name = json["name"] as? String, !name.isEmpty else {
            throw StremioAddonError.invalidManifest
        }
        let version = json["version"] as? String ?? "unknown"
        let resources = json["resources"] as? [Any] ?? []
        let resourceNames = resources.compactMap { item -> String? in
            if let value = item as? String { return value }
            if let value = item as? [String:Any] { return value["name"] as? String }
            return nil
        }
        // Catalogue browsing and stream resolution are independent resources.
        // Do not hide otherwise valid movie/series catalogues just because an
        // add-on is catalogue-only or does not advertise stream on its manifest.
        guard resourceNames.contains("catalog") else {
            throw StremioAddonError.unsupportedResource
        }
        let catalogObjects = json["catalogs"] as? [[String:Any]] ?? []
        let catalogs = catalogObjects.compactMap { item -> StremioCatalog? in
            guard let catalogID = item["id"] as? String,
                  let type = item["type"] as? String else { return nil }
            let extras = (item["extra"] as? [[String:Any]] ?? []).compactMap { extra -> StremioCatalogExtra? in
                guard let name = extra["name"] as? String, !name.isEmpty else { return nil }
                return StremioCatalogExtra(name:name,
                    isRequired:extra["isRequired"] as? Bool ?? false,
                    options:extra["options"] as? [String] ?? [])
            }
            return StremioCatalog(id: catalogID, type: type,
                                  name: item["name"] as? String ?? catalogID,
                                  extra: extras.isEmpty ? nil : extras)
        }
        guard !catalogs.isEmpty else { throw StremioAddonError.noCatalogs }
        var baseComponents = URLComponents(url:url.deletingLastPathComponent(), resolvingAgainstBaseURL:false)
        // Some add-ons put API tokens/signatures in the manifest query. Keep
        // those query items on every protocol request rather than silently
        // dropping authentication when deriving the add-on base URL.
        baseComponents?.queryItems = URLComponents(url:url, resolvingAgainstBaseURL:false)?.queryItems
        guard let base = baseComponents?.url else { throw StremioAddonError.invalidManifestURL }
        return StremioAddon(id:id, name:name, version:version,
                            manifestURL:url.absoluteString, baseURL:base.absoluteString,
                            catalogs:catalogs)
    }

    static func catalog(_ addon: StremioAddon, _ catalog: StremioCatalog,
                        extraValues: [String:String] = [:]) async throws -> [StremioMeta] {
        var path = ["catalog", catalog.type, catalog.id]
        for extra in catalog.extra ?? [] {
            if let value = extraValues[extra.name], !value.isEmpty {
                path.append("\(extra.name)=\(value)")
            } else if extra.isRequired {
                throw StremioAddonError.invalidManifest
            }
        }
        if let last = path.popLast() { path.append(last + ".json") }
        let url = endpoint(addon, path)
        let json = try await object(url)
        let rows = json["metas"] as? [[String:Any]] ?? []
        return rows.compactMap { meta in
            guard let id = meta["id"] as? String, let name = meta["name"] as? String else { return nil }
            return StremioMeta(id:id, type:meta["type"] as? String ?? catalog.type,
                               name:name, poster:meta["poster"] as? String,
                               description:meta["description"] as? String, videos:[])
        }
    }

    static func metadata(_ addon: StremioAddon, _ item: StremioMeta) async throws -> StremioMeta {
        let url = endpoint(addon, ["meta", item.type, item.id + ".json"])
        let json = try await object(url)
        let meta = json["meta"] as? [String:Any] ?? json
        let videos = (meta["videos"] as? [[String:Any]] ?? []).compactMap { video -> StremioVideo? in
            guard let id = video["id"] as? String else { return nil }
            return StremioVideo(id:id, title:video["title"] as? String ?? id,
                                released:video["released"] as? String)
        }
        return StremioMeta(id:item.id, type:item.type,
                           name:meta["name"] as? String ?? item.name,
                           poster:meta["poster"] as? String ?? item.poster,
                           description:meta["description"] as? String ?? item.description,
                           videos:videos)
    }

    static func streams(_ addon: StremioAddon, type: String, id: String) async throws -> [StremioStream] {
        let url = endpoint(addon, ["stream", type, id + ".json"])
        let json = try await object(url)
        let rows = json["streams"] as? [[String:Any]] ?? []
        let result = rows.enumerated().compactMap { index, row -> StremioStream? in
            guard let raw = row["url"] as? String else { return nil }
            let rawURL = raw.trimmingCharacters(in:.whitespacesAndNewlines)
            guard httpURL(rawURL) != nil else { return nil }
            let hints = row["behaviorHints"] as? [String:Any]
            let proxy = hints?["proxyHeaders"] as? [String:Any]
            let rawHeaders = proxy?["request"] as? [String:Any] ?? [:]
            var headers:[String:String] = [:]
            for (key,value) in rawHeaders {
                if let text = value as? String { headers[key.lowercased()] = text }
            }
            let title = row["title"] as? String ?? row["name"] as? String ?? "Stream \(index + 1)"
            return StremioStream(id:"\(index)-\(rawURL)", name:row["name"] as? String ?? "Source \(index + 1)",
                                 title:title, url:rawURL, description:row["description"] as? String,
                                 userAgent:headers["user-agent"], referer:headers["referer"])
        }
        guard !result.isEmpty else {
            if rows.isEmpty { throw StremioAddonError.noStreams }
            let kinds = Set(rows.compactMap { row -> String? in
                if row["infoHash"] != nil { return "torrent/infoHash" }
                if row["externalUrl"] != nil { return "externalUrl" }
                if row["ytId"] != nil { return "YouTube/deep-link" }
                return nil
            }).sorted()
            throw StremioAddonError.noDirectStreams(rows.count, kinds)
        }
        return result
    }

    private static func endpoint(_ addon: StremioAddon, _ components: [String]) -> URL {
        // Encode each protocol path component independently. In particular,
        // Stremio IDs often contain ':' and other characters; treating them as
        // a raw path string can change the requested resource.
        var parts = URLComponents(string:addon.baseURL)!
        let allowed = CharacterSet.urlPathAllowed.subtracting(CharacterSet(charactersIn:"/?#%"))
        let encoded = components.map { $0.addingPercentEncoding(withAllowedCharacters:allowed) ?? $0 }
        var path = parts.percentEncodedPath
        if path.hasSuffix("/") { path.removeLast() }
        parts.percentEncodedPath = path + "/" + encoded.joined(separator:"/")
        return parts.url!
    }
    private static func object(_ url: URL) async throws -> [String:Any] {
        var request = URLRequest(url:url)
        request.timeoutInterval = 30
        request.setValue("application/json", forHTTPHeaderField:"Accept")
        let (data, response) = try await URLSession.shared.data(for:request)
        guard let http = response as? HTTPURLResponse, (200..<300).contains(http.statusCode),
              let json = try JSONSerialization.jsonObject(with:data) as? [String:Any] else {
            throw StremioAddonError.invalidManifest
        }
        return json
    }
}

struct StremioAddonView: View {
    var onPlay: (Media) -> Void
    @State private var addons:[StremioAddon] = (try? JSONDecoder().decode([StremioAddon].self,
        from:UserDefaults.standard.data(forKey:"stremioAddonsV1") ?? Data())) ?? []
    @State private var manifestURL = ""
    @State private var selectedAddonID:String?
    @State private var selectedCatalog:StremioCatalog?
    @State private var entries:[StremioMeta] = []
    @State private var selectedMeta:StremioMeta?
    @State private var episodes:[StremioVideo] = []
    @State private var streams:[StremioStream] = []
    @State private var selectedExtras:[String:String] = [:]
    @State private var busy = false
    @State private var status = "Add a Stremio-compatible add-on using its manifest URL."
    private var selectedAddon:StremioAddon? { addons.first(where:{$0.id == selectedAddonID}) }

    var body: some View {
        VStack(alignment:.leading,spacing:18) {
            HStack {
                Text("Stremio Add-ons").font(.title2.bold())
                Spacer()
                if busy { ProgressView() }
            }
            HStack(spacing:12) {
                TextField("Add-on manifest URL (…/manifest.json)",text:$manifestURL)
                    .padding(10)
                    .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius:10))
                    .overlay(RoundedRectangle(cornerRadius:10).stroke(Color.white.opacity(0.18), lineWidth:1))
                    .frame(maxWidth:700)
                Button("Add Add-on") { Task { await addAddon() } }.disabled(busy || manifestURL.isEmpty)
            }
            HStack(alignment:.top,spacing:22) {
                VStack(alignment:.leading,spacing:10) {
                    Text("Installed").font(.headline)
                    ScrollView {
                        VStack(alignment:.leading,spacing:8) {
                            ForEach(addons) { addon in
                                Button {
                                    selectedAddonID=addon.id; selectedCatalog=nil; entries=[]; selectedMeta=nil; streams=[]; selectedExtras=[:]
                                    status="Choose a catalogue from \(addon.name)."
                                } label: {
                                    VStack(alignment:.leading,spacing:3) {
                                        Text(addon.name).font(.headline)
                                        Text("v\(addon.version) • \(addon.catalogs.count) catalogues").font(.caption).foregroundStyle(.secondary)
                                    }.frame(maxWidth:.infinity,alignment:.leading).padding(10)
                                        .background(selectedAddonID == addon.id ? Color.cyan.opacity(0.16) : Color.white.opacity(0.05))
                                        .clipShape(RoundedRectangle(cornerRadius:8))
                                }
                                .buttonStyle(.plain)
                                .contextMenu { Button("Remove Add-on",role:.destructive) { remove(addon) } }
                            }
                        }
                    }
                }.frame(width:300)
                VStack(alignment:.leading,spacing:10) {
                    if let addon=selectedAddon {
                        Text(addon.name).font(.headline)
                        ScrollView(.horizontal) {
                            HStack {
                                ForEach(addon.catalogs) { catalog in
                                    Button {
                                        selectedExtras=[:]
                                        for extra in catalog.extra ?? [] where extra.isRequired {
                                            if let first=extra.options.first { selectedExtras[extra.name]=first }
                                        }
                                        Task { await browse(addon,catalog) }
                                    } label: {
                                        VStack(spacing:3) {
                                            Text(catalog.name)
                                            Text(catalog.type.capitalized).font(.caption2).foregroundStyle(.secondary)
                                        }.padding(.horizontal,5)
                                    }
                                    .buttonStyle(.bordered).tint(selectedCatalog?.id == catalog.id ? .cyan : .gray)
                                }
                            }
                        }
                        if let catalog=selectedCatalog, !(catalog.extra ?? []).isEmpty {
                            ForEach(catalog.extra ?? [], id:\.name) { extra in
                                if !extra.options.isEmpty {
                                    HStack {
                                        Text(extra.name.capitalized).font(.caption).foregroundStyle(.secondary)
                                        ScrollView(.horizontal) {
                                            HStack {
                                                ForEach(extra.options, id:\.self) { value in
                                                    Button(value) {
                                                        selectedExtras[extra.name]=value
                                                        Task { await browse(addon,catalog) }
                                                    }
                                                    .buttonStyle(.bordered)
                                                    .tint(selectedExtras[extra.name] == value ? .cyan : .gray)
                                                }
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                    if let meta=selectedMeta {
                        HStack {
                            VStack(alignment:.leading,spacing:5) {
                                Text(meta.name).font(.title3.bold())
                                if let description=meta.description { Text(description).font(.caption).lineLimit(3) }
                            }
                            Spacer()
                            Button("Back to Catalogue") { selectedMeta=nil; episodes=[]; streams=[] }
                        }
                        if !episodes.isEmpty {
                            Text("Episodes").font(.headline)
                            ScrollView(.horizontal) {
                                HStack {
                                    ForEach(episodes) { episode in
                                        Button(episode.title) { Task { await loadStreams(type:"series",id:episode.id) } }
                                            .buttonStyle(.bordered)
                                    }
                                }
                            }
                        }
                        if !streams.isEmpty {
                            Text("Available Sources").font(.headline)
                            ScrollView {
                                VStack(alignment:.leading,spacing:8) {
                                    ForEach(streams) { stream in
                                        Button {
                                            let item=Media(id:"stremio:\(stream.id)",sourceID:UUID(),
                                                name:meta.name,group:"Stremio • \(selectedAddon?.name ?? "Add-on")",
                                                url:stream.url,kind:meta.type == "series" ? .episode : .movie,
                                                remoteID:meta.id,userAgent:stream.userAgent,referer:stream.referer)
                                            onPlay(item)
                                        } label: {
                                            VStack(alignment:.leading,spacing:3) {
                                                Text(stream.name).font(.headline)
                                                Text(stream.title).font(.caption).foregroundStyle(.secondary)
                                                if let detail=stream.description { Text(detail).font(.caption2).lineLimit(2) }
                                            }.frame(maxWidth:.infinity,alignment:.leading).padding(12)
                                                .background(Color.white.opacity(0.06)).clipShape(RoundedRectangle(cornerRadius:8))
                                        }.buttonStyle(.plain)
                                    }
                                }
                            }
                        }
                    } else if selectedCatalog != nil {
                        Text("Catalogue").font(.headline)
                        if entries.isEmpty {
                            Text("This catalogue returned no items. Try another catalogue or one of its available filters.")
                                .foregroundStyle(.secondary)
                        } else {
                        ScrollView {
                            LazyVStack(alignment:.leading,spacing:8) {
                                ForEach(entries) { entry in
                                    Button { Task { await open(entry) } } label: {
                                        HStack(spacing:14) {
                                            AsyncImage(url:entry.poster.flatMap { URL(string:$0) }) { image in image.resizable().scaledToFill() } placeholder: {
                                                RoundedRectangle(cornerRadius:6).fill(Color.white.opacity(0.08)).overlay(Image(systemName:"film").foregroundStyle(.secondary))
                                            }.frame(width:64,height:90).clipShape(RoundedRectangle(cornerRadius:6))
                                            VStack(alignment:.leading,spacing:4) {
                                                Text(entry.name).font(.headline)
                                                if let detail=entry.description { Text(detail).font(.caption).lineLimit(2).foregroundStyle(.secondary) }
                                            }
                                            Spacer()
                                            Image(systemName:"chevron.right").foregroundStyle(.secondary)
                                        }.padding(8).background(Color.white.opacity(0.035)).clipShape(RoundedRectangle(cornerRadius:8))
                                    }.buttonStyle(.plain)
                                }
                            }
                        }
                        }
                    } else {
                        Spacer()
                        Text("Select an add-on, then choose one of its catalogues.").foregroundStyle(.secondary)
                        Spacer()
                    }
                }.frame(maxWidth:.infinity,maxHeight:.infinity,alignment:.topLeading)
            }
            Text(status).font(.caption).foregroundStyle(.secondary).lineLimit(3)
        }.padding(24)
    }

    @MainActor private func addAddon() async {
        busy=true; defer {busy=false}
        do {
            let addon=try await StremioAddonClient.discover(manifestURL)
            guard !addons.contains(where:{$0.id == addon.id}) else { status="This add-on is already installed."; return }
            addons.append(addon); persist(); selectedAddonID=addon.id; manifestURL=""
            status="Added \(addon.name). Choose a catalogue to browse."
        } catch { status=error.localizedDescription }
    }
    @MainActor private func browse(_ addon:StremioAddon,_ catalog:StremioCatalog) async {
        busy=true; defer {busy=false}
        selectedCatalog=catalog; selectedMeta=nil; streams=[]; episodes=[]
        do { entries=try await StremioAddonClient.catalog(addon,catalog,extraValues:selectedExtras); status="Loaded \(entries.count) items from \(catalog.name)." }
        catch { entries=[]; status=error.localizedDescription }
    }
    @MainActor private func open(_ item:StremioMeta) async {
        guard let addon=selectedAddon else{return}
        busy=true; defer {busy=false}
        selectedMeta=item; streams=[]; episodes=[]
        do {
            let meta=try await StremioAddonClient.metadata(addon,item)
            selectedMeta=meta
            if meta.type == "series" { episodes=meta.videos; status="Select an episode to discover streams." }
            else { try await loadStreams(type:meta.type,id:meta.id) }
        } catch { status=error.localizedDescription }
    }
    @MainActor private func loadStreams(type:String,id:String) async {
        guard let addon=selectedAddon else{return}
        busy=true; defer {busy=false}
        do { streams=try await StremioAddonClient.streams(addon,type:type,id:id); status="Found \(streams.count) direct stream sources." }
        catch { streams=[]; status=error.localizedDescription }
    }
    private func remove(_ addon:StremioAddon) {
        addons.removeAll{$0.id == addon.id}; persist()
        if selectedAddonID == addon.id { selectedAddonID=nil; selectedCatalog=nil; entries=[]; selectedMeta=nil; streams=[] }
        status="Removed \(addon.name)."
    }
    private func persist() {
        if let data=try? JSONEncoder().encode(addons) { UserDefaults.standard.set(data,forKey:"stremioAddonsV1") }
    }
}
