import Foundation

/// Recursive-descent expression evaluator, a line-for-line port of
/// `com.omar.calc.MainActivity$Evaluator` (Android, `classes12.dex`,
/// smali `MainActivity$Evaluator.smali`).
///
/// Grammar (from the smali):
///   parse()   := expr() and then the whole input must be consumed, else throw "bad"
///   expr()    := term() (("+" | "-") term())*
///   term()    := unary() (("*" | "/") unary())* ; "/" by 0 throws "div0"
///   unary()   := ("-" | "+") unary() | postfix()
///   postfix() := atom() ("%" atom-percent)* ; each "%" divides the value by 100
///   atom()    := "(" expr() ")" | number (digits and "."; empty throws "num")
///
/// The constructor normalises the *display* operators to the ASCII ones the
/// parser understands, exactly as the Android constructor does:
///   "×" (U+00D7) -> "*", "÷" (U+00F7) -> "/", "−" (U+2212) -> "-", spaces removed.
/// The secret-code check in `CalculatorGate` runs on the *raw* expression
/// before this normalisation, so the "×" variant of the code is preserved.
public enum CalculatorEvaluatorError: Error, Equatable {
    case bad
    case div0
    case num
}

public struct CalculatorEvaluator {
    private let chars: [Character]
    private var index: Int = 0

    public init(_ input: String) {
        let normalized = input
            .replacingOccurrences(of: "×", with: "*")
            .replacingOccurrences(of: "÷", with: "/")
            .replacingOccurrences(of: "−", with: "-")
            .replacingOccurrences(of: " ", with: "")
        self.chars = Array(normalized)
    }

    public mutating func parse() throws -> Double {
        let value = try expr()
        if index < chars.count {
            throw CalculatorEvaluatorError.bad
        }
        return value
    }

    private mutating func expr() throws -> Double {
        var value = try term()
        while index < chars.count {
            let c = chars[index]
            guard c == "+" || c == "-" else { break }
            index += 1
            let rhs = try term()
            if c == "+" {
                value += rhs
            } else {
                value -= rhs
            }
        }
        return value
    }

    private mutating func term() throws -> Double {
        var value = try unary()
        while index < chars.count {
            let c = chars[index]
            guard c == "*" || c == "/" else { break }
            index += 1
            let rhs = try unary()
            if c == "/" {
                if rhs == 0 {
                    throw CalculatorEvaluatorError.div0
                }
                value /= rhs
            } else {
                value *= rhs
            }
        }
        return value
    }

    private mutating func unary() throws -> Double {
        if index < chars.count && chars[index] == "-" {
            index += 1
            return -(try unary())
        }
        if index < chars.count && chars[index] == "+" {
            index += 1
            return try unary()
        }
        return try postfix()
    }

    private mutating func postfix() throws -> Double {
        var value = try atom()
        while index < chars.count && chars[index] == "%" {
            index += 1
            value /= 100.0
        }
        return value
    }

    private mutating func atom() throws -> Double {
        if index < chars.count && chars[index] == "(" {
            index += 1
            let value = try expr()
            if index < chars.count && chars[index] == ")" {
                index += 1
            }
            return value
        }
        let start = index
        while index < chars.count && (chars[index].isNumber || chars[index] == ".") {
            index += 1
        }
        if start == index {
            throw CalculatorEvaluatorError.num
        }
        guard let value = Double(String(chars[start..<index])) else {
            throw CalculatorEvaluatorError.num
        }
        return value
    }

    /// `fmt()` from Android `MainActivity` (smali lines 237-242):
    /// if the value is within 1e-9 of an integer and |value| < 1e15, print the
    /// integer; otherwise `String.format(Locale.US, "%.8f")`, then strip
    /// trailing "0"s (while the text contains ".") and a trailing ".".
    /// Non-finite values never reach `%.8f` in Java either — `String.format`
    /// renders them as "Infinity" / "-Infinity" / "NaN", while Swift's
    /// `String(format:)` renders "inf" / "-inf" / "nan", so map them here.
    public static func format(_ value: Double) -> String {
        if value.isNaN {
            return "NaN"
        }
        if value.isInfinite {
            return value > 0 ? "Infinity" : "-Infinity"
        }
        if abs(value - value.rounded()) < 1e-9 && abs(value) < 1e15 {
            return String(Int64(value.rounded()))
        }
        var text = String(format: "%.8f", locale: Locale(identifier: "en_US"), value)
        while text.contains(".") && text.hasSuffix("0") {
            text.removeLast()
        }
        if text.hasSuffix(".") {
            text.removeLast()
        }
        return text
    }
}
