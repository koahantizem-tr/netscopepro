import SwiftUI
import Foundation
import Network
import UniformTypeIdentifiers

private let mint = Color(red: 0.21, green: 0.87, blue: 0.72)
private let panel = Color(red: 0.09, green: 0.14, blue: 0.20)

struct Record: Identifiable, Codable {
    var id = UUID()
    var date = Date()
    var method: String
    var host: String
    var status: Int
    var elapsed: Double
    var received: Int
    var sent: Int
    var transport: String
    var error: String? = nil
    var headers: [String: String] = [:]
    var preview: String = ""
    var truncated = false
    var path: String = ""
    var summary: String { status == 0 ? "Bağlantı hatası" : "HTTP \(status)" }
}

final class Metrics: NSObject, URLSessionTaskDelegate {
    private let lock = NSLock()
    private var value = "—"
    var transport: String { lock.lock(); defer { lock.unlock() }; return value }
    func urlSession(_ session: URLSession, task: URLSessionTask, didFinishCollecting metrics: URLSessionTaskMetrics) {
        lock.lock(); defer { lock.unlock() }
        value = metrics.transactionMetrics.last?.networkProtocolName ?? "—"
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

@MainActor final class Lab: ObservableObject {
    @Published var history: [Record] = []
    @Published var latest: Record?
    @Published var busy = false
    @Published var issue = ""
    @Published var connection = "Kontrol ediliyor"
    @Published var interface = "—"
    @Published var costly = false
    @Published var limited = false
    private let monitor = NWPathMonitor()
    private var work: Task<Void, Never>?
    init() {
        monitor.pathUpdateHandler = { [weak self] path in
            let status = path.status == .satisfied ? "Bağlı" : "Bağlantı yok"
            let type = path.usesInterfaceType(.wifi) ? "Wi-Fi" : path.usesInterfaceType(.cellular) ? "Mobil veri" : path.usesInterfaceType(.wiredEthernet) ? "Ethernet" : "Diğer"
            let exp = path.isExpensive
            let con = path.isConstrained
            Task { @MainActor in
                self?.connection = status; self?.interface = type
                self?.costly = exp; self?.limited = con
            }
        }
        monitor.start(queue: DispatchQueue(label: "NetScope.Path"))
    }
    deinit { monitor.cancel() }
    func run(address: String, method: String, body: String, allowed: Bool) {
        guard !busy, allowed else { issue = "Yalnızca izinli uç noktaları test edin."; return }
        guard let url = URL(string: address.trimmingCharacters(in: .whitespacesAndNewlines)),
              url.scheme?.lowercased() == "https", let host = url.host, !host.isEmpty,
              url.user == nil, url.password == nil else { issue = "Geçerli bir HTTPS adresi girin."; return }
        let payload = Data(body.utf8)
        guard payload.count <= 64 * 1024 else { issue = "İstek gövdesi 64 KB ile sınırlı."; return }
        busy = true; issue = ""; latest = nil
        work = Task {
            let start = Date()
            let cfg = URLSessionConfiguration.ephemeral
            cfg.httpShouldSetCookies = false
            cfg.httpCookieStorage = nil
            cfg.urlCache = nil
            cfg.timeoutIntervalForRequest = 20
            cfg.timeoutIntervalForResource = 35
            let session = URLSession(configuration: cfg)
            defer { session.invalidateAndCancel(); busy = false }
            var req = URLRequest(url: url)
            req.httpMethod = method
            req.setValue("application/json, text/plain, */*", forHTTPHeaderField: "Accept")
            if ["POST", "PUT", "PATCH"].contains(method) {
                req.httpBody = payload
                req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            }
            let delegate = Metrics()
            var result = Record(method: method, host: host, status: 0, elapsed: 0, received: 0, sent: req.httpBody?.count ?? 0, transport: "—")
            do {
                let (bytes, response) = try await session.bytes(for: req, delegate: delegate)
                var data = Data()
                for try await byte in bytes {
                    if data.count == 262144 { result.truncated = true; break }
                    data.append(byte)
                }
                if let http = response as? HTTPURLResponse {
                    result.status = http.statusCode
                    for (k, v) in http.allHeaderFields {
                        let name = String(describing: k)
                        let safe = ["content-type", "content-length", "cache-control", "date", "server", "vary", "expires", "content-encoding"]
                        if safe.contains(name.lowercased()) { result.headers[name] = String(describing: v) }
                    }
                }
                result.received = data.count
                if let object = try? JSONSerialization.jsonObject(with: data), JSONSerialization.isValidJSONObject(object),
                   let pretty = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys]) {
                    result.preview = String(decoding: pretty, as: UTF8.self)
                } else {
                    result.preview = String(data: data, encoding: .utf8) ?? "[İkili veri]"
                }
                result.transport = delegate.transport
            } catch {
                if !Task.isCancelled {
                    let ns = error as NSError
                    result.error = "Bağlantı tamamlanamadı (\(ns.domain): \(ns.code)). TLS güven doğrulaması korunur."
                } else { result.error = "İptal edildi." }
            }
            result.elapsed = Date().timeIntervalSince(start) * 1000
            latest = result
            // Store only metadata; response and headers are available in the current session view.
            var safe = result; safe.preview = ""; safe.headers = [:]
            history.insert(safe, at: 0)
            if history.count > 300 { history.removeLast(history.count - 300) }
        }
    }
    func cancel() { work?.cancel() }
    func export() -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        return (try? encoder.encode(history)).flatMap { String(data: $0, encoding: .utf8) } ?? "[]"
    }
}

@main struct NetScopeApp: App {
    @StateObject private var lab = Lab()
    var body: some Scene {
        WindowGroup { RootView(lab: lab).preferredColorScheme(.dark).tint(mint) }
    }
}

struct RootView: View {
    @ObservedObject var lab: Lab
    var body: some View {
        TabView {
            NavigationStack { Dashboard(lab: lab) }.tabItem { Label("Özet", systemImage: "waveform.path.ecg") }
            NavigationStack { RequestView(lab: lab) }.tabItem { Label("API Lab", systemImage: "terminal") }
            NavigationStack { HistoryView(lab: lab) }.tabItem { Label("Kayıtlar", systemImage: "clock.arrow.circlepath") }
            NavigationStack { Diagnostics(lab: lab) }.tabItem { Label("Ağ", systemImage: "antenna.radiowaves.left.and.right") }
        }
    }
}

struct Tile: View {
    let label: String; let value: String; let symbol: String
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Image(systemName: symbol).foregroundStyle(mint)
            Text(value).font(.title2.bold()).monospacedDigit()
            Text(label).font(.caption).foregroundStyle(.secondary)
        }.frame(maxWidth: .infinity, alignment: .leading).padding(16)
            .background(panel, in: RoundedRectangle(cornerRadius: 18))
    }
}

struct Dashboard: View {
    @ObservedObject var lab: Lab
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                HStack(spacing: 12) {
                    Image(systemName: "waveform.path.ecg.rectangle").font(.system(size: 38)).foregroundStyle(mint)
                    VStack(alignment: .leading) {
                        Text("NetScope Pro").font(.largeTitle.bold())
                        Text("Network diagnostics").font(.caption).foregroundStyle(.secondary)
                    }
                }
                HStack {
                    Circle().fill(lab.connection == "Bağlı" ? mint : .orange).frame(width: 9, height: 9)
                    Text(lab.connection).font(.subheadline.bold())
                    Spacer(); Text(lab.interface).foregroundStyle(.secondary)
                }.padding().background(panel, in: RoundedRectangle(cornerRadius: 16))
                LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], spacing: 12) {
                    Tile(label: "Test isteği", value: "\(lab.history.count)", symbol: "arrow.up.arrow.down")
                    Tile(label: "Başarılı (2xx)", value: "\(lab.history.filter { (200..<300).contains($0.status) }.count)", symbol: "checkmark.circle")
                    Tile(label: "Alınan gövde", value: ByteCountFormatter.string(fromByteCount: Int64(lab.history.reduce(0) { $0 + $1.received }), countStyle: .file), symbol: "arrow.down.circle")
                    Tile(label: "Gönderilen gövde", value: ByteCountFormatter.string(fromByteCount: Int64(lab.history.reduce(0) { $0 + $1.sent }), countStyle: .file), symbol: "arrow.up.circle")
                }
                Text("Son testler").font(.headline)
                if lab.history.isEmpty { Text("API Lab üzerinden ilk HTTPS testini başlat.").foregroundStyle(.secondary).padding(.vertical) }
                ForEach(lab.history.prefix(5)) { record in RecordRow(record: record) }
                Label("Yalnızca bu uygulamanın başlattığı testler gösterilir.", systemImage: "lock.shield").font(.footnote).foregroundStyle(.secondary)
            }.padding(20)
        }.navigationTitle("Özet").navigationBarTitleDisplayMode(.inline)
    }
}

struct RequestView: View {
    @ObservedObject var lab: Lab
    @State private var address = "https://example.com"
    @State private var method = "GET"
    @State private var bodyText = "{}"
    @State private var allowed = false
    var body: some View {
        Form {
            Section("HTTPS isteği") {
                Picker("Metot", selection: $method) {
                    ForEach(["GET", "HEAD", "POST", "PUT", "PATCH", "DELETE"], id: \.self) { Text($0) }
                }
                TextField("https://", text: $address).keyboardType(.URL).textContentType(.URL).textInputAutocapitalization(.never).autocorrectionDisabled()
                if ["POST", "PUT", "PATCH"].contains(method) {
                    TextEditor(text: $bodyText).font(.system(.body, design: .monospaced)).frame(minHeight: 100)
                }
                Toggle("Bu uç noktayı test etme iznim var", isOn: $allowed)
                if lab.busy {
                    HStack { ProgressView(); Text("İstek sürüyor"); Spacer(); Button("İptal", role: .cancel) { lab.cancel() } }
                } else {
                    Button { lab.run(address: address, method: method, body: bodyText, allowed: allowed) } label: {
                        Label("İstek gönder", systemImage: "paperplane.fill").frame(maxWidth: .infinity)
                    }.disabled(!allowed)
                }
                if !lab.issue.isEmpty { Text(lab.issue).foregroundStyle(.orange) }
            }
            if let record = lab.latest {
                Section("Sonuç") {
                    RecordRow(record: record)
                    LabeledContent("Protokol", value: record.transport)
                    LabeledContent("Alınan", value: "\(record.received) bayt")
                    LabeledContent("Gönderilen gövde", value: "\(record.sent) bayt")
                    if let error = record.error { Text(error).foregroundStyle(.orange) }
                    if record.truncated { Text("Önizleme 256 KiB ile sınırlı.").foregroundStyle(.orange) }
                }
                if !record.headers.isEmpty {
                    Section("Yanıt başlıkları") {
                        ForEach(record.headers.keys.sorted(), id: \.self) { key in
                            VStack(alignment: .leading) { Text(key).font(.caption).foregroundStyle(.secondary); Text(record.headers[key] ?? "").textSelection(.enabled) }
                        }
                    }
                }
                Section("Yanıt önizlemesi") {
                    Text(record.preview.isEmpty ? "Gövde yok." : record.preview).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                    Button("Yanıtı ekrandan kaldır") { lab.latest = nil }
                }
            }
        }.navigationTitle("API Lab")
    }
}

struct RecordRow: View {
    let record: Record
    var body: some View {
        HStack(spacing: 10) {
            Text(record.method).font(.caption.bold()).foregroundStyle(mint).frame(width: 46)
            VStack(alignment: .leading, spacing: 4) {
                Text(record.host).font(.subheadline.bold()).lineLimit(1)
                Text("\(Int(record.elapsed)) ms · \(record.received) B").font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Text(record.summary).font(.caption.bold()).foregroundStyle((200..<300).contains(record.status) ? mint : .orange)
        }.padding(.vertical, 8)
    }
}

struct HistoryView: View {
    @ObservedObject var lab: Lab
    @State private var query = ""
    @State private var confirm = false
    var body: some View {
        List {
            if lab.history.isEmpty { Text("Henüz kayıt yok.") }
            ForEach(lab.history.filter { query.isEmpty || $0.host.localizedCaseInsensitiveContains(query) || $0.method.localizedCaseInsensitiveContains(query) }) { record in
                VStack(alignment: .leading) {
                    RecordRow(record: record)
                    Text(record.date.formatted(date: .abbreviated, time: .standard)).font(.caption2).foregroundStyle(.secondary)
                }
            }
        }.searchable(text: $query, prompt: "Host veya metot")
            .navigationTitle("Kayıtlar")
            .toolbar {
                ToolbarItemGroup(placement: .navigationBarTrailing) {
                    ShareLink(item: lab.export()) { Image(systemName: "square.and.arrow.up") }.disabled(lab.history.isEmpty)
                    Button(role: .destructive) { confirm = true } label: { Image(systemName: "trash") }.disabled(lab.history.isEmpty)
                }
            }.confirmationDialog("Oturum kayıtları silinsin mi?", isPresented: $confirm, titleVisibility: .visible) {
                Button("Tümünü sil", role: .destructive) { lab.history = []; lab.latest = nil }
            }
    }
}

struct Diagnostics: View {
    @ObservedObject var lab: Lab
    var body: some View {
        List {
            Section("Bağlantı") {
                LabeledContent("Durum", value: lab.connection)
                LabeledContent("Arayüz", value: lab.interface)
                LabeledContent("Masraflı ağ", value: lab.costly ? "Evet" : "Hayır")
                LabeledContent("Kısıtlı veri modu", value: lab.limited ? "Evet" : "Hayır")
            }
            Section("Güvenlik") {
                Label("Sistem TLS doğrulaması etkin", systemImage: "checkmark.shield").foregroundStyle(mint)
                Label("Sertifika değiştirilmez", systemImage: "lock.fill")
                Label("Otomatik yönlendirme kapalı", systemImage: "arrow.turn.up.right")
            }
            Section("Kapsam") {
                Text("Bu sürüm diğer uygulamaların trafiğini yakalamaz. VPN profili veya kök sertifika yüklemez. İstekler yalnızca API Lab ekranından kullanıcı tarafından başlatılır.")
                Text("Kayıtlar bellekte tutulur. JSON paylaşımında gövde, URL sorgusu ve hassas başlıklar bulunmaz.")
            }
            Section("Uygulama") { LabeledContent("Sürüm", value: "1.0 · iOS 16+") }
        }.navigationTitle("Ağ teşhisi")
    }
}
