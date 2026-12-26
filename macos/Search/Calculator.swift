import SwiftUI

struct Calculation {
    let title: String
    let source: String
    var from = "表达式"
    var to = "结果"
    var output: String?
    var error: String?
    var rateTime: String?
    var isCached = false
    var customCopyText: String? = nil
    var detail: String? = nil

    var copyText: String? { customCopyText ?? output?.replacingOccurrences(of: ",", with: "") }

    static func format(_ value: Double, money: Bool = false) -> String {
        if value == 0 { return "0" }
        if abs(value) < 1e-9 || abs(value) >= 1e16 { return String(format: "%.15g", value) }
        let format = FloatingPointFormatStyle<Double>.number.locale(Locale(identifier: "en_US"))
        if money && abs(value) >= 1 { return value.formatted(format.precision(.fractionLength(2))) }
        if value.rounded() == value { return Int64(value).formatted(.number.locale(Locale(identifier: "en_US"))) }
        return value.formatted(format.precision(.significantDigits(1...(money ? 6 : 15))))
    }
}

@MainActor @Observable final class Calculator {
    private enum Input: Decodable {
        case arithmetic(value: Double)
        case unit(amount: Double, from: String, value: Double, unit: String)
        case currency(amount: Double, from: String, to: String)
        case failure(message: String)
    }

    private let rates: ExchangeRates
    private let board: NSPasteboard
    private(set) var lookup: Task<Void, Never>?
    private var query = ""
    private(set) var result: Calculation?
    private(set) var copied = false

    init(store: Store, board: NSPasteboard) {
        rates = ExchangeRates(store: store)
        self.board = board
    }

    func copy() {
        guard let value = result?.copyText else { return }
        board.clearContents()
        copied = board.setString(value, forType: .string)
        if !copied { NSSound.beep() }
    }

    func update(_ text: String) {
        guard query != text else { return }
        query = text
        lookup?.cancel()
        lookup = nil
        copied = false
        result = nil
        guard !text.isEmpty, text.utf8.count <= 512, !text.utf8.contains(0) else { return }
        if let dateResult = DateCalculator.evaluate(text) {
            result = dateResult
            return
        }
        if let smartResult = SmartCalculator.evaluate(text) {
            result = smartResult
            return
        }
        guard let raw = lumen_calculate(text) else { return }
        defer { lumen_free(raw) }
        guard let input = try? JSONDecoder().decode(Input.self, from: Data(bytes: raw, count: strlen(raw))) else { return }
        switch input {
        case .arithmetic(let value):
            let expression = text.replacingOccurrences(of: "*", with: "×").replacingOccurrences(of: "/", with: "÷")
                .replacingOccurrences(of: #"(?<=[0-9.)%])\s*([+\-×÷])\s*"#, with: " $1 ", options: .regularExpression)
            result = Calculation(title: "计算器", source: expression, output: Calculation.format(value))
        case .failure(let message):
            result = Calculation(title: "计算器", source: text, error: message)
        case .unit(let amount, let from, let value, let unit):
            result = Calculation(title: "单位换算", source: Calculation.format(amount), from: from, to: unit,
                                 output: Calculation.format(value))
        case .currency(let amount, let from, let to):
            result = Calculation(title: "货币换算", source: Calculation.format(amount), from: from, to: to)
            if from == to { result?.output = Calculation.format(amount); return }
            lookup = Task { [weak self, rates] in
                do {
                    let quote = try await rates.quote(amount: amount, from: from, to: to)
                    guard !Task.isCancelled else { return }
                    let time = Date.FormatStyle().month(.twoDigits).day(.twoDigits).hour().minute()
                        .locale(Locale(identifier: "zh_CN"))
                    var stamp = "欧洲央行 · 汇率日期 " + quote.date
                    if let modified = quote.modifiedAt { stamp += "   ·   文件更新 " + modified.formatted(time) }
                    stamp += "   ·   本机获取 " + quote.fetchedAt.formatted(time)
                    self?.result?.rateTime = stamp
                    self?.result?.isCached = quote.cached
                    self?.result?.output = Calculation.format(quote.value, money: true)
                } catch {
                    if !Task.isCancelled { self?.result?.error = error.localizedDescription }
                }
            }
        }
    }
}

struct CalculationRow: View {
    let result: Calculation
    let selected: Bool

    var body: some View {
        VStack(spacing: 14) {
            HStack(spacing: 8) {
                column(result.source, unit: result.from, isResult: false)
                Image(systemName: result.from == "表达式" ? "equal" : "arrow.right")
                    .font(.system(size: 20, weight: .medium))
                    .foregroundStyle(LumenStyle.secondary).padding(.bottom, 24)
                if let output = result.output {
                    column(output, unit: result.to, isResult: true)
                } else if let error = result.error {
                    Label(error, systemImage: "exclamationmark.circle")
                        .foregroundStyle(.orange).frame(maxWidth: .infinity)
                } else {
                    HStack {
                        ProgressView().controlSize(.small)
                        Text("正在获取汇率…")
                    }.frame(maxWidth: .infinity)
                }
            }
            if let detail = result.detail, !detail.isEmpty {
                Divider()
                Text(verbatim: detail)
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(LumenStyle.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(detail)
            } else if let stamp = result.rateTime {
                Divider()
                HStack(spacing: 6) {
                    if result.isCached { Text("离线缓存").foregroundStyle(.orange) }
                    Text(stamp).monospacedDigit()
                }
                .font(.system(size: 12)).foregroundStyle(LumenStyle.secondary)
                .help("欧洲央行每日参考汇率。文件更新时间和获取时间使用本机时区。")
            }
        }
        .padding(.horizontal, 18).padding(.vertical, 24)
        .background(selected ? LumenStyle.selection : Color.primary.opacity(0.03),
                    in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func column(_ text: String, unit: String, isResult: Bool) -> some View {
        VStack(spacing: 7) {
            Text(verbatim: text)
                .font(.system(size: 31, weight: isResult ? .semibold : .medium, design: .rounded))
                .monospacedDigit().lineLimit(1).minimumScaleFactor(0.52).truncationMode(.middle)
                .frame(height: 39).help(text)
            Text(verbatim: unit).font(.system(size: 13, weight: .medium))
                .foregroundStyle(LumenStyle.secondary)
        }
        .frame(maxWidth: .infinity)
        .foregroundStyle(isResult ? LumenStyle.ink : LumenStyle.ink.opacity(0.82))
    }
}
