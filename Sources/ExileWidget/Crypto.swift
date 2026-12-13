import AppKit
import SwiftUI

// MARK: - Model

struct CryptoQuote {
    var price: Double
    var open: Double        // 24 h ago
    var high: Double
    var low: Double
    var quoteVolume: Double
    var change: Double { open > 0 ? (price - open) / open : 0 }
}

enum CryptoRange: String, CaseIterable, Identifiable {
    case h1 = "1h", h24 = "24h", d7 = "7d", d30 = "30d"
    var id: String { rawValue }
    var title: String { self == .d7 ? "7 dana" : self == .d30 ? "30 dana" : rawValue.replacingOccurrences(of: "h", with: " h") }
    /// Binance kline interval and count for the chart.
    var klines: (interval: String, limit: Int) {
        switch self {
        case .h1: return ("1m", 60)
        case .h24: return ("15m", 96)
        case .d7: return ("2h", 84)
        case .d30: return ("8h", 90)
        }
    }
    var refresh: TimeInterval { self == .h1 ? 20 : 60 }
}

/// Prices from Binance: a WebSocket of 24 h mini tickers (about one message a second per pair, no
/// key needed) for the live numbers, and REST klines for the charts. Up to four pairs.
@MainActor
final class CryptoModel: ObservableObject {
    static let maxPairs = 4

    @Published private(set) var quotes: [String: CryptoQuote] = [:]
    @Published private(set) var closes: [String: [Double]] = [:]
    @Published private(set) var connected = false
    private(set) var symbols: [String] = []
    private(set) var range: CryptoRange = .h24

    /// While nobody can see the strip, updates are kept but not published (no redraw).
    var isVisible = true { didSet { if isVisible && !oldValue { flush() } } }
    private var pendingQuotes: [String: CryptoQuote] = [:]
    private var pendingCloses: [String: [Double]] = [:]

    private var socket: URLSessionWebSocketTask?
    private var klineTimer: Timer?
    private var generation = 0
    private let session = URLSession(configuration: .ephemeral)

    func start(symbols: [String], range: CryptoRange) {
        let syms = Array(symbols.map { $0.uppercased() }.filter { !$0.isEmpty }.prefix(Self.maxPairs))
        guard syms != self.symbols || range != self.range || socket == nil else { return }
        stop()
        self.symbols = syms
        self.range = range
        guard !syms.isEmpty else { return }
        generation += 1
        connect(generation)
        loadKlines()
        let t = Timer(timeInterval: range.refresh, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.loadKlines() }
        }
        t.tolerance = 2
        RunLoop.main.add(t, forMode: .common)
        klineTimer = t
    }

    func stop() {
        generation += 1
        socket?.cancel(with: .goingAway, reason: nil)
        socket = nil
        klineTimer?.invalidate(); klineTimer = nil
        connected = false
        quotes = [:]; closes = [:]; pendingQuotes = [:]; pendingCloses = [:]
        symbols = []
    }

    /// The newest price, published or not (the menu bar shows it even while the strip is covered).
    func latest(_ symbol: String) -> CryptoQuote? { pendingQuotes[symbol] ?? quotes[symbol] }

    private func flush() {
        if !pendingQuotes.isEmpty { quotes.merge(pendingQuotes) { $1 }; pendingQuotes = [:] }
        if !pendingCloses.isEmpty { closes.merge(pendingCloses) { $1 }; pendingCloses = [:] }
    }

    // MARK: WebSocket

    private func connect(_ gen: Int) {
        let streams = symbols.map { $0.lowercased() + "@miniTicker" }.joined(separator: "/")
        guard let url = URL(string: "wss://stream.binance.com:9443/stream?streams=\(streams)") else { return }
        let task = session.webSocketTask(with: url)
        socket = task
        task.resume()
        receive(task, gen)
    }

    private func receive(_ task: URLSessionWebSocketTask, _ gen: Int) {
        task.receive { [weak self] result in
            Task { @MainActor in
                guard let self, gen == self.generation else { return }
                switch result {
                case .success(let message):
                    if case .string(let text) = message { self.handle(text) }
                    self.connected = true
                    self.receive(task, gen)
                case .failure:
                    // Dropped (sleep, network change, Binance's 24 h limit): reconnect shortly.
                    self.connected = false
                    DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in
                        guard let self, gen == self.generation else { return }
                        self.connect(gen)
                    }
                }
            }
        }
    }

    private func handle(_ text: String) {
        guard let obj = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
              let d = obj["data"] as? [String: Any], let s = d["s"] as? String,
              let c = Self.num(d["c"]), let o = Self.num(d["o"]) else { return }
        let q = CryptoQuote(price: c, open: o, high: Self.num(d["h"]) ?? c, low: Self.num(d["l"]) ?? c,
                            quoteVolume: Self.num(d["q"]) ?? 0)
        // The newest candle follows the live price between kline refreshes.
        var series = pendingCloses[s] ?? closes[s]
        if var cs = series, !cs.isEmpty { cs[cs.count - 1] = c; series = cs }
        if isVisible {
            quotes[s] = q
            if let series { closes[s] = series }
        } else {
            pendingQuotes[s] = q
            if let series { pendingCloses[s] = series }
        }
    }

    nonisolated private static func num(_ v: Any?) -> Double? {
        if let s = v as? String { return Double(s) }
        return v as? Double
    }

    // MARK: REST

    private func loadKlines() {
        let (interval, limit) = range.klines
        let gen = generation
        for s in symbols {
            guard let url = URL(string: "https://api.binance.com/api/v3/klines?symbol=\(s)&interval=\(interval)&limit=\(limit)")
            else { continue }
            session.dataTask(with: url) { [weak self] data, _, _ in
                guard let data, let rows = try? JSONSerialization.jsonObject(with: data) as? [[Any]] else { return }
                let cs = rows.compactMap { $0.count > 4 ? Self.num($0[4]) : nil }
                Task { @MainActor in
                    guard let self, gen == self.generation, !cs.isEmpty else { return }
                    if self.isVisible { self.closes[s] = cs } else { self.pendingCloses[s] = cs }
                }
            }.resume()
        }
        // First numbers before the socket's first message.
        if quotes.isEmpty, let list = try? JSONSerialization.data(withJSONObject: symbols),
           let enc = String(data: list, encoding: .utf8)?.addingPercentEncoding(withAllowedCharacters: .alphanumerics),
           let url = URL(string: "https://api.binance.com/api/v3/ticker/24hr?symbols=\(enc)") {
            session.dataTask(with: url) { [weak self] data, _, _ in
                guard let data, let rows = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return }
                var out: [String: CryptoQuote] = [:]
                for r in rows {
                    guard let s = r["symbol"] as? String, let c = Self.num(r["lastPrice"]), let o = Self.num(r["openPrice"]) else { continue }
                    out[s] = CryptoQuote(price: c, open: o, high: Self.num(r["highPrice"]) ?? c,
                                         low: Self.num(r["lowPrice"]) ?? c, quoteVolume: Self.num(r["quoteVolume"]) ?? 0)
                }
                Task { @MainActor in
                    guard let self, gen == self.generation else { return }
                    for (k, v) in out where self.quotes[k] == nil { self.quotes[k] = v }
                }
            }.resume()
        }
    }

    /// "btc" → "BTCUSDT"; "eth/btc" → "ETHBTC"; full pairs stay as they are.
    static func normalize(_ input: String) -> String {
        let s = input.uppercased().filter { $0.isLetter || $0.isNumber }
        guard !s.isEmpty else { return "" }
        let quotes = ["USDT", "USDC", "FDUSD", "BUSD", "TUSD", "EUR", "TRY", "BRL", "BTC", "ETH", "BNB"]
        return quotes.contains(where: { s.hasSuffix($0) && s.count > $0.count }) ? s : s + "USDT"
    }

    /// Asks Binance whether the pair exists.
    static func validate(_ symbol: String) async -> Bool {
        guard let url = URL(string: "https://api.binance.com/api/v3/ticker/price?symbol=\(symbol)") else { return false }
        guard let (_, resp) = try? await URLSession.shared.data(from: url) else { return false }
        return (resp as? HTTPURLResponse)?.statusCode == 200
    }

    /// "BTCUSDT" → ("BTC", "USDT").
    static func split(_ symbol: String) -> (String, String) {
        for q in ["USDT", "USDC", "FDUSD", "BUSD", "TUSD", "EUR", "TRY", "BRL", "BTC", "ETH", "BNB"]
        where symbol.hasSuffix(q) && symbol.count > q.count {
            return (String(symbol.dropLast(q.count)), q)
        }
        return (symbol, "")
    }

    static func price(_ v: Double) -> String {
        let f = NumberFormatter()
        f.numberStyle = .decimal
        f.groupingSeparator = " "
        f.decimalSeparator = "."
        let digits = v >= 1000 ? 2 : v >= 1 ? 3 : v >= 0.01 ? 5 : 8
        f.minimumFractionDigits = digits
        f.maximumFractionDigits = digits
        return f.string(from: NSNumber(value: v)) ?? String(v)
    }

    static func volume(_ v: Double) -> String {
        if v >= 1e9 { return String(format: "%.2f B", v / 1e9) }
        if v >= 1e6 { return String(format: "%.0f M", v / 1e6) }
        return String(format: "%.0f K", v / 1e3)
    }
}

// MARK: - View

/// Price line over the selected range, scaled between its own low and high, fading to nothing.
struct PriceChart: View {
    let values: [Double]
    let brightness: Double
    var body: some View {
        Canvas { ctx, size in
            guard values.count > 1, let lo = values.min(), let hi = values.max() else { return }
            let span = max(hi - lo, hi * 0.0005)
            func pt(_ i: Int) -> CGPoint {
                CGPoint(x: size.width * CGFloat(i) / CGFloat(values.count - 1),
                        y: size.height - 2 - CGFloat((values[i] - lo) / span) * (size.height - 4))
            }
            var line = Path()
            line.move(to: pt(0))
            for i in 1..<values.count { line.addLine(to: pt(i)) }
            var fill = line
            fill.addLine(to: CGPoint(x: size.width, y: size.height))
            fill.addLine(to: CGPoint(x: 0, y: size.height))
            fill.closeSubpath()
            ctx.fill(fill, with: .linearGradient(
                Gradient(colors: [.white.opacity(0.10 * brightness), .white.opacity(0)]),
                startPoint: .zero, endPoint: CGPoint(x: 0, y: size.height)))
            ctx.stroke(line, with: .color(.white.opacity(0.5 * brightness)), lineWidth: 1)
            // The latest price: a small soft point at the end of the line.
            let last = pt(values.count - 1)
            ctx.fill(Path(ellipseIn: CGRect(x: last.x - 2, y: last.y - 2, width: 4, height: 4)),
                     with: .color(.white.opacity(0.85 * brightness)))
        }
    }
}

struct CryptoStrip: View {
    @ObservedObject var model: CryptoModel
    @ObservedObject var settings: Settings
    @EnvironmentObject var interaction: Interaction
    let columnWidth: CGFloat

    var body: some View {
        let b = settings.brightness
        let p = Palette(brightness: b)
        HStack(alignment: .top, spacing: CryptoStrip.gap) {
            ForEach(model.symbols, id: \.self) { s in
                column(s, p: p, b: b)
                    .frame(width: columnWidth, alignment: .leading)
                    .optionClick {
                        let (base, quote) = CryptoModel.split(s)
                        if let url = URL(string: "https://www.binance.com/en/trade/\(base)_\(quote)?type=spot") {
                            NSWorkspace.shared.open(url)
                        }
                    }
            }
        }
        .padding(.top, 4)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
    }

    static let gap: CGFloat = 30

    @ViewBuilder
    private func column(_ s: String, p: Palette, b: Double) -> some View {
        let (base, quote) = CryptoModel.split(s)
        let q = model.quotes[s]
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .firstTextBaseline, spacing: 0) {
                Text(base).font(.system(size: 9.5, weight: .semibold)).tracking(2.2).foregroundStyle(p.secondary)
                Text(" / " + quote).font(.system(size: 9.5, weight: .semibold)).tracking(1.6).foregroundStyle(p.label)
                Spacer(minLength: 6)
                if settings.isVisible(.cryptoChange), let q {
                    Text(String(format: "%@%.2f%%", q.change >= 0 ? "+" : "−", abs(q.change * 100)))
                        .font(.system(size: 11).monospacedDigit())
                        .foregroundStyle(changeColor(q.change, p: p))
                }
            }
            Text(q.map { CryptoModel.price($0.price) } ?? "—")
                .font(.system(size: 22, weight: .ultraLight).monospacedDigit())
                .foregroundStyle(p.value)
                .lineLimit(1).minimumScaleFactor(0.6)
            if settings.isVisible(.cryptoChart) {
                PriceChart(values: model.closes[s] ?? [], brightness: b)
                    .frame(height: 34)
            }
            if settings.isVisible(.cryptoHighLow), let q {
                Text("H \(CryptoModel.price(q.high))   L \(CryptoModel.price(q.low))   V \(CryptoModel.volume(q.quoteVolume))")
                    .font(.system(size: 9.5).monospacedDigit()).foregroundStyle(p.label)
                    .lineLimit(1).minimumScaleFactor(0.7)
            }
        }
    }

    private func changeColor(_ c: Double, p: Palette) -> Color {
        guard settings.isVisible(.cryptoColors) else { return c >= 0 ? p.value : p.secondary }
        return c >= 0 ? Color(red: 0.45, green: 0.78, blue: 0.55).opacity(0.9 * p.brightness) : p.crit
    }
}

// MARK: - Settings field

/// One pair: type "btc", "eth", "SOLUSDT"…; Enter checks it on Binance.
struct CryptoPairField: View {
    @Binding var symbol: String
    @State private var text = ""
    @State private var status: Bool?

    var body: some View {
        HStack(spacing: 8) {
            TextField("npr. BTC", text: $text)
                .textFieldStyle(.roundedBorder)
                .frame(width: 130)
                .onSubmit(commit)
            Text(status == nil ? "" : status! ? "✓" : "nepoznat par")
                .font(.system(size: 11))
                .foregroundStyle(status == false ? Color(red: 0.88, green: 0.36, blue: 0.33) : .white.opacity(0.4))
        }
        .onAppear { text = symbol }
    }

    private func commit() {
        let s = CryptoModel.normalize(text)
        text = s
        guard !s.isEmpty else { symbol = ""; status = nil; return }
        Task {
            let ok = await CryptoModel.validate(s)
            status = ok
            if ok { symbol = s }
        }
    }
}
