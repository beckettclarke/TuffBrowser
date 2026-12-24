import Foundation

/// Instant math expression evaluator and unit converter for the command bar.
///
/// Handles arithmetic (`12*7.5`, `(100 + 25) / 5`, `2^10`, `sqrt(144)`, `15% of 200`, `80 + 15%`)
/// and unit conversions (`5 km in mi`, `72 f to c`, `500 mb in gb`, `2.5 hours in seconds`).
enum CommandBarCalculator {
    struct Result: Equatable {
        /// Human-friendly display string (e.g. `"90"`, `"3.11 mi"`).
        let formatted: String
        /// Value copied to the clipboard when chosen (e.g. `"90"`, `"3.106856"`).
        let copyValue: String
        /// Short summary of what was evaluated (e.g. `"5 km → mi"` or `"Calculator"`).
        let subtitle: String
    }

    /// Evaluates `input` as a unit conversion or math expression; returns `nil` for plain text,
    /// URLs, bare numbers without operators, or invalid expressions.
    static func evaluate(_ input: String) -> Result? {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 160 else { return nil }
        // Ignore URLs, schemes, or paths.
        if trimmed.contains("://") || trimmed.hasPrefix("!") || trimmed.hasPrefix("/") { return nil }

        if let conv = evaluateConversion(trimmed) { return conv }
        if let pct = evaluatePercentOf(trimmed) { return pct }
        return evaluateMath(trimmed)
    }

    // MARK: - Percentage phrases ("15% of 200")

    private static let percentOfRegex = try! NSRegularExpression(
        pattern: #"^\s*([+-]?(?:\d+(?:\.\d+)?|\.\d+))\s*%\s+of\s+(.+?)\s*$"#,
        options: .caseInsensitive
    )

    private static func evaluatePercentOf(_ input: String) -> Result? {
        let range = NSRange(input.startIndex..., in: input)
        guard let m = percentOfRegex.firstMatch(in: input, range: range),
              let pRange = Range(m.range(at: 1), in: input),
              let rhsRange = Range(m.range(at: 2), in: input),
              let pct = Double(input[pRange]),
              let base = parseExpression(String(input[rhsRange]), requireOperator: false) else {
            return nil
        }
        let value = (pct / 100.0) * base
        guard value.isFinite else { return nil }
        let formatted = formatNumber(value)
        return Result(formatted: formatted, copyValue: rawNumber(value), subtitle: "Calculator · Copy result")
    }

    // MARK: - Math expression parser

    private static func evaluateMath(_ input: String) -> Result? {
        let cleaned = input.hasPrefix("=") ? String(input.dropFirst()).trimmingCharacters(in: .whitespaces) : input
        guard !cleaned.isEmpty else { return nil }
        // Strip thousands separators only when comma is between 1-3 digits and 3 digits (e.g. 1,200).
        let normalized = cleaned
            .replacingOccurrences(of: "×", with: "*")
            .replacingOccurrences(of: "÷", with: "/")
            .replacingOccurrences(of: "−", with: "-")
            .replacingOccurrences(of: "**", with: "^")
        guard let value = parseExpression(normalized, requireOperator: !input.hasPrefix("=")), value.isFinite else {
            return nil
        }
        let formatted = formatNumber(value)
        return Result(formatted: formatted, copyValue: rawNumber(value), subtitle: "Calculator · Copy result")
    }

    private enum Token: Equatable {
        case number(Double)
        case op(Character)
        case ident(String)
        case lparen, rparen, percent
    }

    private static func tokenize(_ text: String) -> [Token]? {
        var tokens: [Token] = []
        let chars = Array(text)
        var i = 0
        while i < chars.count {
            let c = chars[i]
            if c.isWhitespace { i += 1; continue }
            if c.isNumber || (c == "." && i + 1 < chars.count && chars[i + 1].isNumber) {
                var s = ""
                var hasDot = false
                while i < chars.count {
                    let ch = chars[i]
                    if ch.isNumber {
                        s.append(ch); i += 1
                    } else if ch == "." && !hasDot {
                        hasDot = true; s.append(ch); i += 1
                    } else if ch == "," && i + 3 < chars.count && chars[i + 1].isNumber && chars[i + 2].isNumber && chars[i + 3].isNumber {
                        i += 1
                    } else {
                        break
                    }
                }
                // Reject IP-like strings (`127.0.0.1`) where another dot immediately follows.
                if i < chars.count && chars[i] == "." { return nil }
                // Scientific notation (`1e6`, `2.5e-3`)
                if i < chars.count && (chars[i] == "e" || chars[i] == "E") {
                    let save = i
                    var exp = String(chars[i])
                    i += 1
                    if i < chars.count && (chars[i] == "+" || chars[i] == "-") {
                        exp.append(chars[i]); i += 1
                    }
                    var digits = 0
                    while i < chars.count && chars[i].isNumber {
                        exp.append(chars[i]); i += 1; digits += 1
                    }
                    if digits > 0 { s += exp } else { i = save }
                }
                guard let v = Double(s) else { return nil }
                tokens.append(.number(v))
                continue
            }
            if c.isLetter {
                var id = ""
                while i < chars.count && chars[i].isLetter {
                    id.append(chars[i]); i += 1
                }
                tokens.append(.ident(id.lowercased()))
                continue
            }
            switch c {
            case "+", "-", "*", "/", "^":
                tokens.append(.op(c)); i += 1
            case "%":
                tokens.append(.percent); i += 1
            case "(":
                tokens.append(.lparen); i += 1
            case ")":
                tokens.append(.rparen); i += 1
            default:
                return nil
            }
        }
        return tokens
    }

    private static func parseExpression(_ text: String, requireOperator: Bool) -> Double? {
        guard let tokens = tokenize(text), !tokens.isEmpty else { return nil }
        var hasOperation = false
        for t in tokens {
            switch t {
            case .op, .ident, .percent: hasOperation = true
            default: break
            }
        }
        if requireOperator && !hasOperation { return nil }
        // Don't trigger on a bare negative number like `-5` or a lone word like `e` / `pi` unless prefixed with `=`.
        if requireOperator {
            if tokens.count == 2, case .op("-") = tokens[0], case .number = tokens[1] { return nil }
            if tokens.count == 1, case .ident = tokens[0] { return nil }
        }
        var parser = Parser(tokens: tokens)
        guard let value = parser.parseAddSub(), parser.isAtEnd else { return nil }
        return value
    }

    private struct Parser {
        let tokens: [Token]
        var pos = 0

        var isAtEnd: Bool { pos >= tokens.count }
        var current: Token? { isAtEnd ? nil : tokens[pos] }

        mutating func parseAddSub() -> Double? {
            guard var lhs = parseMulDiv(allowPostfixPercent: true) else { return nil }
            while let tok = current, case .op(let op) = tok, op == "+" || op == "-" {
                pos += 1
                guard let rhs = parseMulDiv(allowPostfixPercent: false) else { return nil }
                // Support `200 + 15%` -> `200 + (200 * 0.15)`
                if current == .percent {
                    pos += 1
                    let delta = lhs * (rhs / 100.0)
                    lhs = op == "+" ? lhs + delta : lhs - delta
                } else {
                    lhs = op == "+" ? lhs + rhs : lhs - rhs
                }
            }
            return lhs
        }

        mutating func parseMulDiv(allowPostfixPercent: Bool) -> Double? {
            guard var lhs = parsePower() else { return nil }
            while let tok = current {
                if case .op(let op) = tok, op == "*" || op == "/" {
                    pos += 1
                    guard let rhs = parsePower() else { return nil }
                    if op == "/" {
                        guard rhs != 0 else { return nil }
                        lhs /= rhs
                    } else {
                        lhs *= rhs
                    }
                } else if tok == .percent {
                    // `10 % 3` (modulo) vs postfix percent (`50% * 20` -> `0.5 * 20`)
                    if pos + 1 < tokens.count, isPrimaryStart(tokens[pos + 1]) {
                        pos += 1
                        guard let rhs = parsePower(), rhs != 0 else { return nil }
                        lhs = lhs.truncatingRemainder(dividingBy: rhs)
                    } else if allowPostfixPercent {
                        pos += 1
                        lhs /= 100.0
                    } else {
                        break
                    }
                } else if tok == .lparen {
                    // Implicit multiplication: `2(3+4)`
                    guard let rhs = parsePower() else { return nil }
                    lhs *= rhs
                } else {
                    break
                }
            }
            return lhs
        }

        private func isPrimaryStart(_ token: Token) -> Bool {
            switch token {
            case .number, .ident, .lparen: return true
            case .op(let c): return c == "+" || c == "-"
            default: return false
            }
        }

        mutating func parsePower() -> Double? {
            guard let base = parseUnary() else { return nil }
            if current == .op("^") {
                pos += 1
                guard let exp = parsePower() else { return nil }
                return pow(base, exp)
            }
            return base
        }

        mutating func parseUnary() -> Double? {
            if current == .op("-") {
                pos += 1
                return parseUnary().map { -$0 }
            }
            if current == .op("+") {
                pos += 1
                return parseUnary()
            }
            return parsePrimary()
        }

        mutating func parsePrimary() -> Double? {
            guard let tok = current else { return nil }
            switch tok {
            case .number(let n):
                pos += 1
                return n
            case .lparen:
                pos += 1
                guard let v = parseAddSub(), current == .rparen else { return nil }
                pos += 1
                return v
            case .ident(let name):
                pos += 1
                if name == "pi" { return Double.pi }
                if name == "e" { return exp(1) }
                guard current == .lparen else { return nil }
                pos += 1
                guard let arg = parseAddSub(), current == .rparen else { return nil }
                pos += 1
                switch name {
                case "sqrt": return arg >= 0 ? sqrt(arg) : nil
                case "abs": return abs(arg)
                case "sin": return sin(arg)
                case "cos": return cos(arg)
                case "tan": return tan(arg)
                case "log": return arg > 0 ? log10(arg) : nil
                case "ln": return arg > 0 ? log(arg) : nil
                case "round": return arg.rounded()
                case "floor": return floor(arg)
                case "ceil": return ceil(arg)
                default: return nil
                }
            default:
                return nil
            }
        }
    }

    // MARK: - Unit conversion

    private enum Dimension: Equatable {
        case length, mass, temperature, data, volume, time, speed, area
    }

    private struct UnitDef {
        let dimension: Dimension
        let symbol: String
        /// Multiplier to the dimension's base unit (ignored for temperature).
        let toBase: Double
        let aliases: [String]
    }

    private static let units: [UnitDef] = [
        // Length (base: meter)
        UnitDef(dimension: .length, symbol: "mm", toBase: 0.001, aliases: ["mm", "millimeter", "millimeters", "millimetre", "millimetres"]),
        UnitDef(dimension: .length, symbol: "cm", toBase: 0.01, aliases: ["cm", "centimeter", "centimeters", "centimetre", "centimetres"]),
        UnitDef(dimension: .length, symbol: "m", toBase: 1, aliases: ["m", "meter", "meters", "metre", "metres"]),
        UnitDef(dimension: .length, symbol: "km", toBase: 1000, aliases: ["km", "kilometer", "kilometers", "kilometre", "kilometres"]),
        UnitDef(dimension: .length, symbol: "in", toBase: 0.0254, aliases: ["in", "inch", "inches"]),
        UnitDef(dimension: .length, symbol: "ft", toBase: 0.3048, aliases: ["ft", "foot", "feet"]),
        UnitDef(dimension: .length, symbol: "yd", toBase: 0.9144, aliases: ["yd", "yds", "yard", "yards"]),
        UnitDef(dimension: .length, symbol: "mi", toBase: 1609.344, aliases: ["mi", "mile", "miles"]),
        UnitDef(dimension: .length, symbol: "nmi", toBase: 1852, aliases: ["nmi", "nm", "nauticalmile", "nauticalmiles"]),

        // Mass (base: kilogram)
        UnitDef(dimension: .mass, symbol: "mg", toBase: 0.000001, aliases: ["mg", "milligram", "milligrams"]),
        UnitDef(dimension: .mass, symbol: "g", toBase: 0.001, aliases: ["g", "gram", "grams"]),
        UnitDef(dimension: .mass, symbol: "kg", toBase: 1, aliases: ["kg", "kgs", "kilogram", "kilograms", "kilo", "kilos"]),
        UnitDef(dimension: .mass, symbol: "oz", toBase: 0.028349523125, aliases: ["oz", "ounce", "ounces"]),
        UnitDef(dimension: .mass, symbol: "lb", toBase: 0.45359237, aliases: ["lb", "lbs", "pound", "pounds"]),
        UnitDef(dimension: .mass, symbol: "st", toBase: 6.35029318, aliases: ["st", "stone", "stones"]),
        UnitDef(dimension: .mass, symbol: "t", toBase: 1000, aliases: ["t", "tonne", "tonnes", "metricton"]),

        // Temperature
        UnitDef(dimension: .temperature, symbol: "°C", toBase: 1, aliases: ["c", "°c", "celsius", "centigrade"]),
        UnitDef(dimension: .temperature, symbol: "°F", toBase: 1, aliases: ["f", "°f", "fahrenheit"]),
        UnitDef(dimension: .temperature, symbol: "K", toBase: 1, aliases: ["k", "kelvin"]),

        // Data (base: byte; SI decimal + IEC binary)
        UnitDef(dimension: .data, symbol: "B", toBase: 1, aliases: ["b", "byte", "bytes"]),
        UnitDef(dimension: .data, symbol: "KB", toBase: 1_000, aliases: ["kb", "kilobyte", "kilobytes"]),
        UnitDef(dimension: .data, symbol: "MB", toBase: 1_000_000, aliases: ["mb", "megabyte", "megabytes"]),
        UnitDef(dimension: .data, symbol: "GB", toBase: 1_000_000_000, aliases: ["gb", "gigabyte", "gigabytes"]),
        UnitDef(dimension: .data, symbol: "TB", toBase: 1_000_000_000_000, aliases: ["tb", "terabyte", "terabytes"]),
        UnitDef(dimension: .data, symbol: "PB", toBase: 1_000_000_000_000_000, aliases: ["pb", "petabyte", "petabytes"]),
        UnitDef(dimension: .data, symbol: "KiB", toBase: 1_024, aliases: ["kib", "kibibyte", "kibibytes"]),
        UnitDef(dimension: .data, symbol: "MiB", toBase: 1_048_576, aliases: ["mib", "mebibyte", "mebibytes"]),
        UnitDef(dimension: .data, symbol: "GiB", toBase: 1_073_741_824, aliases: ["gib", "gibibyte", "gibibytes"]),
        UnitDef(dimension: .data, symbol: "TiB", toBase: 1_099_511_627_776, aliases: ["tib", "tebibyte", "tebibytes"]),

        // Volume (base: liter)
        UnitDef(dimension: .volume, symbol: "mL", toBase: 0.001, aliases: ["ml", "milliliter", "milliliters", "millilitre", "millilitres"]),
        UnitDef(dimension: .volume, symbol: "L", toBase: 1, aliases: ["l", "liter", "liters", "litre", "litres"]),
        UnitDef(dimension: .volume, symbol: "tsp", toBase: 0.00492892159375, aliases: ["tsp", "teaspoon", "teaspoons"]),
        UnitDef(dimension: .volume, symbol: "tbsp", toBase: 0.01478676478125, aliases: ["tbsp", "tablespoon", "tablespoons"]),
        UnitDef(dimension: .volume, symbol: "fl oz", toBase: 0.0295735295625, aliases: ["floz", "fluidounce", "fluidounces"]),
        UnitDef(dimension: .volume, symbol: "cup", toBase: 0.2365882365, aliases: ["cup", "cups"]),
        UnitDef(dimension: .volume, symbol: "pt", toBase: 0.473176473, aliases: ["pt", "pint", "pints"]),
        UnitDef(dimension: .volume, symbol: "qt", toBase: 0.946352946, aliases: ["qt", "quart", "quarts"]),
        UnitDef(dimension: .volume, symbol: "gal", toBase: 3.785411784, aliases: ["gal", "gallon", "gallons"]),

        // Time (base: second)
        UnitDef(dimension: .time, symbol: "ms", toBase: 0.001, aliases: ["ms", "millisecond", "milliseconds"]),
        UnitDef(dimension: .time, symbol: "s", toBase: 1, aliases: ["s", "sec", "secs", "second", "seconds"]),
        UnitDef(dimension: .time, symbol: "min", toBase: 60, aliases: ["min", "mins", "minute", "minutes"]),
        UnitDef(dimension: .time, symbol: "hr", toBase: 3600, aliases: ["h", "hr", "hrs", "hour", "hours"]),
        UnitDef(dimension: .time, symbol: "day", toBase: 86400, aliases: ["d", "day", "days"]),
        UnitDef(dimension: .time, symbol: "wk", toBase: 604800, aliases: ["wk", "wks", "week", "weeks"]),
        UnitDef(dimension: .time, symbol: "yr", toBase: 31_557_600, aliases: ["yr", "yrs", "year", "years"]),

        // Speed (base: m/s)
        UnitDef(dimension: .speed, symbol: "m/s", toBase: 1, aliases: ["m/s", "mps"]),
        UnitDef(dimension: .speed, symbol: "km/h", toBase: 1000.0 / 3600.0, aliases: ["km/h", "kmh", "kph"]),
        UnitDef(dimension: .speed, symbol: "mph", toBase: 1609.344 / 3600.0, aliases: ["mph"]),
        UnitDef(dimension: .speed, symbol: "kn", toBase: 1852.0 / 3600.0, aliases: ["kn", "kt", "knot", "knots"]),

        // Area (base: m²)
        UnitDef(dimension: .area, symbol: "m²", toBase: 1, aliases: ["m2", "sqm", "m²"]),
        UnitDef(dimension: .area, symbol: "km²", toBase: 1_000_000, aliases: ["km2", "sqkm", "km²"]),
        UnitDef(dimension: .area, symbol: "ft²", toBase: 0.09290304, aliases: ["ft2", "sqft", "ft²"]),
        UnitDef(dimension: .area, symbol: "mi²", toBase: 2_589_988.110336, aliases: ["mi2", "sqmi", "mi²"]),
        UnitDef(dimension: .area, symbol: "acre", toBase: 4046.8564224, aliases: ["acre", "acres"]),
        UnitDef(dimension: .area, symbol: "ha", toBase: 10_000, aliases: ["ha", "hectare", "hectares"]),
    ]

    private static let unitLookup: [String: UnitDef] = {
        var map: [String: UnitDef] = [:]
        for unit in units {
            for alias in unit.aliases { map[alias] = unit }
        }
        return map
    }()

    private static let conversionRegex = try! NSRegularExpression(
        pattern: #"^\s*([+-]?(?:\d+(?:,\d{3})*(?:\.\d+)?|\.\d+))\s*([a-zA-Z°/²]+(?:\s+oz)?)\s+(?:in|to|as|->)\s+([a-zA-Z°/²]+(?:\s+oz)?)\s*$"#,
        options: .caseInsensitive
    )

    private static func evaluateConversion(_ input: String) -> Result? {
        let range = NSRange(input.startIndex..., in: input)
        guard let m = conversionRegex.firstMatch(in: input, range: range),
              let nRange = Range(m.range(at: 1), in: input),
              let fromRange = Range(m.range(at: 2), in: input),
              let toRange = Range(m.range(at: 3), in: input) else {
            return nil
        }
        let numText = input[nRange].replacingOccurrences(of: ",", with: "")
        let fromKey = input[fromRange].lowercased().replacingOccurrences(of: " ", with: "")
        let toKey = input[toRange].lowercased().replacingOccurrences(of: " ", with: "")
        guard let amount = Double(numText),
              let from = unitLookup[fromKey],
              let to = unitLookup[toKey],
              from.dimension == to.dimension else {
            return nil
        }

        let converted: Double
        if from.dimension == .temperature {
            let celsius: Double
            switch from.symbol {
            case "°C": celsius = amount
            case "°F": celsius = (amount - 32.0) * 5.0 / 9.0
            default: celsius = amount - 273.15
            }
            switch to.symbol {
            case "°C": converted = celsius
            case "°F": converted = celsius * 9.0 / 5.0 + 32.0
            default: converted = celsius + 273.15
            }
        } else {
            converted = amount * from.toBase / to.toBase
        }
        guard converted.isFinite else { return nil }
        let formattedValue = formatNumber(converted)
        let formatted = "\(formattedValue) \(to.symbol)"
        return Result(
            formatted: formatted,
            copyValue: formatted,
            subtitle: "\(formatNumber(amount)) \(from.symbol) → \(to.symbol) · Copy result"
        )
    }

    // MARK: - Formatting

    private static func formatNumber(_ value: Double) -> String {
        let cleaned = abs(value) < 1e-12 ? 0 : value
        if abs(cleaned) >= 1e12 || (cleaned != 0 && abs(cleaned) < 1e-6) {
            return String(format: "%.6g", cleaned)
        }
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        formatter.maximumFractionDigits = 6
        formatter.minimumFractionDigits = 0
        formatter.usesGroupingSeparator = abs(cleaned) >= 10_000
        return formatter.string(from: NSNumber(value: cleaned)) ?? String(cleaned)
    }

    private static func rawNumber(_ value: Double) -> String {
        let cleaned = abs(value) < 1e-12 ? 0 : value
        if cleaned == cleaned.rounded(), abs(cleaned) < 1e15 {
            return String(Int64(cleaned))
        }
        return String(format: "%.10g", cleaned)
    }
}
